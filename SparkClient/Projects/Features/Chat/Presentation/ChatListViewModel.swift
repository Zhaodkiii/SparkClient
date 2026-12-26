import Combine
import Foundation

@MainActor
final class ChatListViewModel: ObservableObject {
    private let stateStore: ChatStateStore
    private let sessionStore: AppSessionStore
    private let memberContextStore: MemberContextStore
    private let loadMembersUseCase: LoadMembersUseCase
    private let selectMemberUseCase: SelectMemberUseCase
    private let selectedMemberIDPersistence: any SelectedMemberIDPersisting
    private let chatRepository: any ChatThreadStoring
    private let createThreadUseCase: CreateThreadUseCase
    private let deleteThreadUseCase: DeleteThreadUseCase
    private let updateThreadMetadataUseCase: UpdateChatThreadMetadataUseCase
    private let aiSettingsRepository: any AISettingsRepository
    private let chatSyncSupervisor: ChatSyncSupervisor
    private let notificationClient: any NotificationClient
    private let logger: Logger
    private let listUpdates = ChatLoadCoordinator()
    private let listScope = UUID()
    private var hasLoadedForList = false
    private var didAttemptEmptyListRemoteRefresh = false
    private var subscription: Task<Void, Never>?
    deinit { subscription?.cancel() }

    /// 公共“获取可复用 Thread，必要时创建”编排器（CHAT-000041）。
    /// - Note: 单飞门在 account 级共享实例上保持，账号切换由 `resetForSessionSwitch()` 清空。
    private lazy var threadAcquisitionCoordinator: ChatThreadAcquisitionCoordinator = {
        ChatThreadAcquisitionCoordinator(
            stateStore: stateStore,
            createThread: { [weak self] memberID in
                guard let self else { return nil }
                if let memberID {
                    return await self.createThread(
                        memberID: memberID,
                        title: L10n.text("chat.default_thread_title")
                    )
                }
                return await self.createThread()
            },
            reloadThreads: { [weak self] in
                await self?.reloadThreads()
            },
            isAccountActive: { [weak self] accountID in
                guard let self else { return false }
                guard case .signedIn(let session) = self.sessionStore.state else { return false }
                return session.accountID == accountID
            },
            logger: logger
        )
    }()

    @Published private(set) var hasFinishedInitialLocalLoad = false
    @Published private(set) var isRefreshingEmptyListFallback = false
    @Published private(set) var isCreatingQuickStartThread = false

    init(
        stateStore: ChatStateStore,
        sessionStore: AppSessionStore,
        memberContextStore: MemberContextStore,
        loadMembersUseCase: LoadMembersUseCase,
        selectMemberUseCase: SelectMemberUseCase,
        selectedMemberIDPersistence: any SelectedMemberIDPersisting,
        chatRepository: any ChatThreadStoring,
        commits: ChatCommitFeed,
        createThreadUseCase: CreateThreadUseCase,
        deleteThreadUseCase: DeleteThreadUseCase,
        updateThreadMetadataUseCase: UpdateChatThreadMetadataUseCase,
        aiSettingsRepository: any AISettingsRepository,
        chatSyncSupervisor: ChatSyncSupervisor,
        notificationClient: any NotificationClient,
        logger: Logger = ConsoleLogger()
    ) {
        self.stateStore = stateStore
        self.sessionStore = sessionStore
        self.memberContextStore = memberContextStore
        self.loadMembersUseCase = loadMembersUseCase
        self.selectMemberUseCase = selectMemberUseCase
        self.selectedMemberIDPersistence = selectedMemberIDPersistence
        self.chatRepository = chatRepository
        self.createThreadUseCase = createThreadUseCase
        self.deleteThreadUseCase = deleteThreadUseCase
        self.updateThreadMetadataUseCase = updateThreadMetadataUseCase
        self.aiSettingsRepository = aiSettingsRepository
        self.chatSyncSupervisor = chatSyncSupervisor
        self.notificationClient = notificationClient
        self.logger = logger

        let stream = commits.subscribe()
        subscription = Task { [weak self] in
            for await event in stream where event.affectsThreadList {
                guard let self else { return }
                let ids = event.threadID.map { [$0] } ?? []
                self.listUpdates.schedule(threadID: self.listScope, ids: ids) { [weak self] changes in
                    guard let self, case .signedIn = self.sessionStore.state else { return }
                    if let changes {
                        for id in changes where !Task.isCancelled { await self.patchThread(id) }
                    } else {
                        await self.reloadThreads()
                    }
                }
            }
        }
    }

    func loadForListIfNeeded() async {
        guard hasLoadedForList == false else { return }
        hasLoadedForList = true
        await loadIfNeeded()
        hasFinishedInitialLocalLoad = true
        await refreshThreadsIfLocalEmpty(isSearching: false)
    }

    /// 本地列表首次加载完成且仍为空时，触发一次远端线程列表刷新（每页面生命周期最多一次）。
    func refreshThreadsIfLocalEmpty(isSearching: Bool) async {
        guard hasFinishedInitialLocalLoad else { return }
        guard isSearching == false else { return }
        guard didAttemptEmptyListRemoteRefresh == false else { return }
        guard isRefreshingEmptyListFallback == false else { return }
        guard stateStore.threadItems.isEmpty else { return }

        didAttemptEmptyListRemoteRefresh = true
        isRefreshingEmptyListFallback = true
        defer { isRefreshingEmptyListFallback = false }

        logger.info("会话列表本地为空，触发空结果兜底 refreshThreads", module: .general)
        await refreshThreads()
    }

    func loadIfNeeded() async {
        guard case .signedIn = sessionStore.state else { return }
        stateStore.setLoading(true)
        defer { stateStore.setLoading(false) }

        async let members: Void = ensureMemberContextLoaded()
        await reloadThreads()
        await members
    }

    func refreshThreads() async {
        do {
            try await chatSyncSupervisor.refreshThreadListIncremental()
        } catch {
            notificationClient.error(
                error.localizedDescription,
                title: L10n.text("common.error"),
                source: "chat.list.refresh"
            )
        }
        await reloadThreads()
    }

    /// CHAT-000029 3.1：默认绑定成员前置解析。
    /// 偏好读取失败或无选中成员时按未绑定创建，不阻塞新建。
    private func resolveInitialMemberIDForNewThread() async -> Int? {
        let snapshot = await aiSettingsRepository.loadSnapshot()
        guard snapshot.chatComposerStartupPreferences.memberProfileEnabled else { return nil }
        return memberContextStore.context.selectedMemberID
    }

    /// CHAT-000030：返回新 threadID 供详情页内部切换使用；列表页入口可忽略返回值。
    @discardableResult
    func createThread() async -> UUID? {
        let title = L10n.text("chat.default_thread_title")
        let initialMemberID = await resolveInitialMemberIDForNewThread()
        return await createThread(memberID: initialMemberID, title: title)
    }

    /// 从医疗详情等外部上下文新建会话时使用显式成员，避免沿用首页当前成员。
    /// 新会话元数据由 ChatSyncSupervisor 后台同步，不阻塞进入会话。
    @discardableResult
    func createThread(memberID: Int?, title: String, select: Bool = true) async -> UUID? {
        let epoch = stateStore.sessionEpoch
        let thread: ChatThread
        do {
            thread = try await createThreadUseCase.execute(memberID: memberID, title: title)
        } catch {
            notificationClient.error(error.localizedDescription, title: L10n.text("common.error"), source: "chat.create")
            return nil
        }
        guard epoch == stateStore.sessionEpoch else { return nil }
        await patchThread(thread.id)
        guard epoch == stateStore.sessionEpoch, !Task.isCancelled else { return nil }
        stateStore.markThreadAsNewlyCreated(thread.id)
        if select { stateStore.setSelectedThreadID(thread.id) }
        return thread.id
    }

    /// 获取可复用 Thread（近期活跃或最近未开始会话），必要时创建（CHAT-000041）。
    /// - Parameters:
    ///   - memberID: nil 为全局范围（对话 Tab），非 nil 为严格同成员（医疗资料入口）。
    ///   - hasAvailableChatModel: 可用模型校验；仅在必须新建时调用。
    func acquireReusableThreadOrCreate(
        memberID: Int? = nil,
        hasAvailableChatModel: @escaping @MainActor () async -> Bool
    ) async -> ChatThreadAcquisitionResult {
        guard case .signedIn(let session) = sessionStore.state else {
            return .requiresAISettings
        }
        return await threadAcquisitionCoordinator.acquire(
            accountID: session.accountID,
            memberID: memberID,
            hasAvailableChatModel: hasAvailableChatModel
        )
    }

    @discardableResult
    func createQuickStartThread(
        mode: ChatQuickStartMode,
        source: String
    ) async -> UUID? {
        logger.info(
            "Chat 快捷建会话开始 mode=\(mode.rawValue) source=\(source)",
            module: .general
        )
        isCreatingQuickStartThread = true
        defer { isCreatingQuickStartThread = false }

        let initialMemberID = await resolveInitialMemberIDForNewThread()
        guard let id = await createThread(memberID: initialMemberID, title: mode.title) else { return nil }
        stateStore.setDraft(mode.initialDraft, for: id)
        return id
    }

    func selectThread(_ threadID: UUID) {
        stateStore.setSelectedThreadID(threadID)
    }

    func search(text: String) -> [ChatThreadListItem] {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard query.isEmpty == false else { return stateStore.threadItems }
        return stateStore.threadItems.filter { item in
            item.thread.listDisplayTitle.lowercased().contains(query)
            || item.latestMessagePreview.lowercased().contains(query)
        }
    }

    func deleteThread(_ threadID: UUID) async {
        stateStore.discardRun(for: threadID)
        await deleteThreadUseCase.execute(threadID: threadID)
        await patchThread(threadID)
    }

    func updateThreadAppearance(
        threadID: UUID,
        title: String,
        iconName: String?,
        iconColorName: String?
    ) async {
        await updateThreadMetadataUseCase.updateAppearance(
            threadID: threadID,
            title: title,
            iconName: iconName,
            iconColorName: iconColorName
        )
        await patchThread(threadID)
    }

    func toggleThreadPinned(_ threadID: UUID) async {
        guard let item = stateStore.threadItems.first(where: { $0.id == threadID }) else { return }
        let now = Date()
        let isPinned = !item.thread.isPinned
        let pinnedAt: Date? = isPinned ? now : nil
        await updateThreadMetadataUseCase.updatePinState(
            threadID: threadID,
            isPinned: isPinned,
            pinnedAt: pinnedAt
        )
        await patchThread(threadID)
    }

    func resetForSessionSwitch() {
        listUpdates.cancel()
        hasLoadedForList = false
        hasFinishedInitialLocalLoad = false
        didAttemptEmptyListRemoteRefresh = false
        isRefreshingEmptyListFallback = false
        isCreatingQuickStartThread = false
        threadAcquisitionCoordinator.reset()
    }

    private func reloadThreads() async {
        let epoch = stateStore.sessionEpoch
        let threads = await chatRepository.loadThreadListItems()
        guard epoch == stateStore.sessionEpoch else { return }
        stateStore.setThreads(threads)

    }

    /// 已知 `threadID` 的变更：只刷新投影行，避免整表 `loadThreadListItems`。
    private func patchThread(_ threadID: UUID) async {
        let epoch = stateStore.sessionEpoch
        let updated = await chatRepository.loadThreadListItem(threadID: threadID)
        guard epoch == stateStore.sessionEpoch, !Task.isCancelled else { return }
        if let item = updated {
            stateStore.upsertThreadListItem(item)
        } else {
            stateStore.removeThreadListItem(id: threadID)
        }
    }

    private func ensureMemberContextLoaded() async {
        if memberContextStore.context.members.isEmpty == false { return }
        guard case .signedIn(let session) = sessionStore.state else { return }
        let members = await loadMembersUseCase.execute()
        let persisted = selectedMemberIDPersistence.load(for: session.accountID)
        let preferred = memberContextStore.context.selectedMemberID ?? persisted
        let selectedID = selectMemberUseCase.execute(
            members: members,
            selectedID: preferred
        )
        memberContextStore.update(members: members, selectedMemberID: selectedID)
    }
}
