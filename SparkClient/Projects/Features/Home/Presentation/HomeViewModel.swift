import Combine
import Foundation
/// 首页视图模型
/// @MainActor 强制所有UI状态、业务逻辑运行在主线程
/// 核心职责：统一管理首页大盘数据、成员切换、医疗摘要、待处理家属邀请、模块配置、数据加载与刷新
@MainActor
final class HomeViewModel: ObservableObject {

    // MARK: - 对外发布UI状态
    /// 首页大盘汇总数据（含各成员医疗快照、用药提醒摘要）
    @Published private(set) var dashboard: HomeDashboard?
    /// 首页大盘全局加载标记
    @Published private(set) var isLoading = false
    /// 医疗摘要单独加载标记
    @Published private(set) var isLoadingMedical = false
    /// 全局错误提示文案
    @Published private(set) var errorMessage: String?
    /// 当前选中查看的家庭成员ID
    @Published var selectedMemberID: Int?
    /// 当前弹出的首页浮窗路由
    @Published var activeSheet: HomeSheet?
    /// 待打开的成员详情全屏页（由外层家庭档案入口触发）。
    @Published var pendingMemberDetailMemberID: Int?
    /// 待处理家属邀请数量
    @Published private(set) var pendingInviteCount: Int = 0
    /// 需要高亮提示的邀请ID，用于红点/弹窗引导
    @Published var highlightInviteID: Int?
    /// 全部待处理家属邀请列表
    @Published private(set) var pendingInvites: [SparkMedicalMemberAPI.PendingInviteItem] = []
    /// 当前选中成员已保存的健康功能模块配置
    @Published private(set) var currentMemberModuleSettings: [SparkMedicalSyncAPI.RemoteMemberModuleSetting] = []

    // MARK: - 业务依赖注入
    /// 成员分享业务用例
    let shareMemberUseCase: ShareMemberUseCase
    /// 家属邀请业务用例
    let memberInviteUseCase: MemberInviteUseCase
    /// 成员绑定/解绑管理用例
    let manageMemberBindingUseCase: ManageMemberBindingUseCase

    /// 登录会话持久化仓库
    private let sessionStore: AppSessionStore
    /// 加载首页医疗概览大盘数据用例
    private let loadHomeMedicalOverviewUseCase: LoadHomeMedicalOverviewUseCase
    /// 仅拉取家庭成员列表用例
    private let loadMembersUseCase: LoadMembersUseCase
    /// 家庭成员本地数据仓库
    private let memberContextStore: MemberContextStore
    /// 系统通知推送客户端
    private let notificationClient: any NotificationClient
    /// 日志打印工具
    private let logger: Logger
    /// 成员健康模块配置读写用例
    private let memberModuleSetupUseCase: MemberModuleSetupUseCase

    // MARK: - 私有内部状态
    /// 日志分类标识，统一归属首页模块日志
    private let logModule = LogModule.home
    /// 标记首页首次初始化加载是否正在执行，防止并发重复请求
    private var isInitialLoadInFlight = false
    var onInitialMembersLoaded: (() async -> Void)?
    private var medicalLoadedAt: ContinuousClock.Instant?
    // A → B → A 快速切换也不能让第一轮 A 的慢响应覆盖最新数据。
    private var loadRevision: UInt64 = 0
    private var memberLoadTask: Task<Void, Never>?
    private var membersRevision: UInt64 = 0

    /// 仅供启动时的聊天引导复用刚加载的同一份档案。手动刷新仍通过 load 请求。
    func recentMedicalData(memberID: Int) -> SparkMedicalSyncAPI.RemoteMemberCompleteData? {
        guard let medicalLoadedAt, medicalLoadedAt.duration(to: .now) < .seconds(10),
              !isLoadingMedical, case .signedIn(let session) = sessionStore.state,
              let dashboard, dashboard.session.accountID == session.accountID,
              selectedMemberID == memberID, dashboard.selectedMemberID == memberID,
              let data = dashboard.medical.completeData, data.memberId == memberID else { return nil }
        return data
    }

    /// Combine订阅信号存储集合，用于生命周期销毁时释放监听
    private var cancellables: Set<AnyCancellable> = []

    // MARK: - 对外只读暴露仓库（供外部绑定使用）
    var memberContextStoreForBinding: MemberContextStore {
        memberContextStore
    }

    // MARK: - 初始化
    /// 注入全量业务依赖，注册数据变更监听信号
    init(
        sessionStore: AppSessionStore,
        loadHomeMedicalOverviewUseCase: LoadHomeMedicalOverviewUseCase,
        loadMembersUseCase: LoadMembersUseCase,
        memberContextStore: MemberContextStore,
        memberModuleSetupUseCase: MemberModuleSetupUseCase,
        shareMemberUseCase: ShareMemberUseCase,
        memberInviteUseCase: MemberInviteUseCase,
        manageMemberBindingUseCase: ManageMemberBindingUseCase,
        notificationClient: any NotificationClient,
        logger: Logger
    ) {
        self.sessionStore = sessionStore
        self.loadHomeMedicalOverviewUseCase = loadHomeMedicalOverviewUseCase
        self.loadMembersUseCase = loadMembersUseCase
        self.memberContextStore = memberContextStore
        self.memberModuleSetupUseCase = memberModuleSetupUseCase
        self.shareMemberUseCase = shareMemberUseCase
        self.memberInviteUseCase = memberInviteUseCase
        self.manageMemberBindingUseCase = manageMemberBindingUseCase
        self.notificationClient = notificationClient
        self.logger = logger

        // 监听本地家庭成员数据变更，仅刷新成员列表，避免重复拉取医疗摘要等首页数据
        memberContextStore.membersDidChange
            .sink { [weak self] in
                guard let self else { return }
                Task {
                    await self.reloadMembers()
                }
            }
            .store(in: &cancellables)

        // 监听「邀请列表需要刷新」全局通知，重新加载待处理邀请
        NotificationCenter.default.publisher(for: .memberInvitePendingRefresh)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                Task { await self?.fetchPendingInvitesIfNeeded() }
            }
            .store(in: &cancellables)
    }

    // MARK: - Loading

    /// 首屏加载防重入：用于 Coordinator 预加载与页面 `task` 并发场景。
    func loadInitialIfNeeded(syncRemote: Bool = true) async {
        guard dashboard == nil else { return }
        guard isInitialLoadInFlight == false else { return }

        isInitialLoadInFlight = true
        defer { isInitialLoadInFlight = false }
        guard case .signedIn(let initial) = sessionStore.state else { return }
        await load(syncRemote: syncRemote)
        // 成功路径已在 load 内刷新邀请。首页失败时，邀请仍可独立使用。
        if dashboard == nil, case .signedIn(let current) = sessionStore.state,
           current.accountID == initial.accountID, !Task.isCancelled {
            await fetchPendingInvitesIfNeeded()
        }
    }

    /// 强制刷新首页大盘，并临时占用首屏加载锁，避免 `HealthHomeView` 首次出现时重复拉取。
    func forceReload(syncRemote: Bool = true) async {
        guard case .signedIn = sessionStore.state else { return }
        guard isInitialLoadInFlight == false else { return }

        isInitialLoadInFlight = true
        defer { isInitialLoadInFlight = false }
        await load(syncRemote: syncRemote)
    }

    /// 加载首页大盘完整数据
    /// - Parameter syncRemote: 是否强制从服务端拉取最新快照，false 优先使用本地缓存
    func load(syncRemote: Bool = true) async {
        // 未登录状态直接终止加载
        guard case .signedIn(let session) = sessionStore.state else { return }

        loadRevision &+= 1
        let revision = loadRevision
        let requestedMember = selectedMemberID
        isLoading = true
        defer {
            if revision == loadRevision {
                isLoading = false
                isLoadingMedical = false
            }
        }

        let startedAt = Date()
        logger.info(
            "首页加载开始 syncRemote=\(syncRemote) selectedMemberID=\(selectedMemberID.map(String.init) ?? "nil")",
            module: logModule
        )

        // 标记医疗摘要分片加载中
        medicalLoadedAt = nil
        isLoadingMedical = true
        let medicalResult: HomeMedicalLoadResult
        do {
            // 执行医疗概览查询，控制是否刷新远端快照
            medicalResult = try await loadHomeMedicalOverviewUseCase.execute(
                session: session,
                selectedMemberID: selectedMemberID,
                refreshRemoteSnapshot: syncRemote
            )
        } catch {
            guard revision == loadRevision, requestedMember == selectedMemberID, !Task.isCancelled,
                  case .signedIn(let current) = sessionStore.state, current.accountID == session.accountID else { return }
            errorMessage = error.localizedDescription
            notificationClient.error(error.localizedDescription, title: L10n.text("common.error"), source: "home.dashboard")
            logger.warning("首页医疗摘要失败: \(error.localizedDescription)", module: logModule)
            return
        }
        guard revision == loadRevision, requestedMember == selectedMemberID, !Task.isCancelled else { return }
        isLoadingMedical = false

        var medical = medicalResult.medical
        // 兼容逻辑：服务端完整快照接口不会返回家庭药箱列表，保留上一次内存缓存的药箱数据避免页面空白
        if var completeData = medical.completeData,
           dashboard?.session.accountID == session.accountID,
           let previousComplete = dashboard?.medical.completeData,
           previousComplete.memberId == completeData.memberId,
           let familyBoxes = previousComplete.familyMedicineBoxes {
            completeData.familyMedicineBoxes = familyBoxes
            medical.completeData = completeData
        }

        // 组装首页大盘根模型并更新UI状态
        let loaded = HomeDashboard(
            session: session,
            members: medicalResult.members,
            selectedMemberID: medicalResult.selectedMemberID,
            medical: medical
        )
        guard case .signedIn(let current) = sessionStore.state,
              current.accountID == session.accountID else { return }
        medicalLoadedAt = medical.completeData == nil ? nil : .now
        dashboard = loaded
        // 同步更新当前选中成员ID
        selectedMemberID = loaded.selectedMember?.id
        // 同步更新全局成员上下文仓库
        memberContextStore.update(members: loaded.members, selectedMemberID: loaded.selectedMemberID)
        errorMessage = nil
        if let onInitialMembersLoaded {
            self.onInitialMembersLoaded = nil
            await onInitialMembersLoaded()
        }
        guard revision == loadRevision else { return }
        if let settings = medical.completeData?.memberModuleSettings {
            currentMemberModuleSettings = settings.filter { $0.member == selectedMemberID }
                .sorted { $0.displayOrder < $1.displayOrder }
        } else {
            await loadCurrentMemberModuleSettings()
        }

        // 统计首页加载总耗时并打印日志
        let cost = Date().timeIntervalSince(startedAt)
        logger.info(
            "首页加载完成 cost=\(String(format: "%.3f", cost))s syncRemote=\(syncRemote)",
            module: logModule
        )
        // 刷新待处理家属邀请列表
        await fetchPendingInvitesIfNeeded()
    }
    func refresh() async {
        await load(syncRemote: true)
    }

    /// 仅刷新家庭成员列表，同步更新 dashboard 与成员上下文，不触发医疗摘要加载。
    func reloadMembers() async {
        guard case .signedIn(let session) = sessionStore.state else { return }

        let startedAt = Date()
        membersRevision &+= 1
        let revision = membersRevision
        let members = await loadMembersUseCase.execute()
        guard revision == membersRevision, !Task.isCancelled,
              case .signedIn(let current) = sessionStore.state, current.accountID == session.accountID else { return }
        let resolvedSelectedID = resolveSelectedMemberID(in: members)
        let selectionChanged = resolvedSelectedID != selectedMemberID ||
            dashboard?.session.accountID != session.accountID

        selectedMemberID = resolvedSelectedID
        memberContextStore.update(members: members, selectedMemberID: resolvedSelectedID)

        if let dashboard {
            self.dashboard = HomeDashboard(
                session: session,
                members: members,
                selectedMemberID: resolvedSelectedID,
                medical: selectionChanged ? HomeMedicalOverview(cards: [], completeData: nil) : dashboard.medical
            )
        }
        if selectionChanged {
            await load(syncRemote: true)
        }

        let cost = Date().timeIntervalSince(startedAt)
        logger.info(
            "成员列表刷新完成 count=\(members.count) selectedMemberID=\(resolvedSelectedID.map(String.init) ?? "nil") cost=\(String(format: "%.3f", cost))s",
            module: logModule
        )
    }

    private func resolveSelectedMemberID(in members: [Member]) -> Int? {
        guard members.isEmpty == false else { return nil }
        if let selectedMemberID, members.contains(where: { $0.id == selectedMemberID }) {
            return selectedMemberID
        }
        return members.first?.id
    }

    func fetchPendingInvitesIfNeeded() async {
        guard case .signedIn = sessionStore.state else {
            pendingInviteCount = 0
            pendingInvites = []
            return
        }
        do {
            let items = try await memberInviteUseCase.fetchPending()
            pendingInvites = items
            pendingInviteCount = items.count
        } catch {
            pendingInviteCount = 0
            pendingInvites = []
        }
    }

    func openInviteAccept(_ item: SparkMedicalMemberAPI.PendingInviteItem) {
        activeSheet = .addMember(.acceptInvite(inviteID: item.inviteId, preview: item))
    }

    func rejectPendingInvite(_ item: SparkMedicalMemberAPI.PendingInviteItem) async {
        do {
            try await memberInviteUseCase.reject(inviteID: item.inviteId)
            await fetchPendingInvitesIfNeeded()
        } catch {
            notificationClient.error(L10n.text("common.error"), title: L10n.text("common.error"), source: "home.invite.reject")
        }
    }

    func consumePendingShareTicketIfNeeded() {
        guard activeSheet == nil else { return }
        guard case .signedIn(let session) = sessionStore.state else { return }
        guard let ticket = PendingMemberShareTicketStore.consume(forAccountID: session.accountID) else { return }
        openAddMemberForShareBinding(ticket: ticket)
    }

    func consumePendingInviteIfNeeded() {
        guard case .signedIn(let session) = sessionStore.state else { return }
        guard let inviteID = PendingMemberInviteStore.consume(forAccountID: session.accountID) else { return }
        Task {
            await fetchPendingInvitesIfNeeded()
            highlightInviteID = inviteID
            activeSheet = .pendingInvites
        }
    }

    func openPendingInvitesFromPush(inviteID: Int) async {
        logger.info("PendingInvites.openFromPush inviteID=\(inviteID)", module: logModule)
        await fetchPendingInvitesIfNeeded()
        let found = pendingInvites.contains { $0.inviteId == inviteID }
        logger.info("PendingInvites.highlight inviteID=\(inviteID) found=\(found)", module: logModule)
        highlightInviteID = inviteID
        activeSheet = .pendingInvites
    }

    func openInviteByID(_ inviteID: Int) async {
        // Fast path: item already in pending list cache.
        if let item = pendingInvites.first(where: { $0.inviteId == inviteID }) {
            openInviteAccept(item)
            return
        }
        // Slow path: fetch detail from API.
        do {
            let item = try await memberInviteUseCase.fetchDetail(inviteID: inviteID)
            openInviteAccept(item)
        } catch {
            logger.warning("openInviteByID fetch failed inviteID=\(inviteID): \(error)", module: logModule)
        }
    }

    func openShareTicket(_ raw: String) {
        guard let ticket = Self.parseShareTicket(from: raw) else { return }
        openAddMemberForShareBinding(ticket: ticket)
    }

    /// 附近设备 / 深链收到票据后，打开新增成员页并由页内解析、进入绑定模式。
    func openAddMemberForShareBinding(ticket: String) {
        activeSheet = .addMember(.create(pendingShareTicket: ticket))
    }

    private static func parseShareTicket(from raw: String) -> String? {
        MemberShareDeepLinkParser.ticket(fromRaw: raw)
    }

    // MARK: - Member selection

    private func beginSelection(_ memberID: Int?) {
        memberLoadTask?.cancel()
        if selectedMemberID != memberID {
            currentMemberModuleSettings = []
            errorMessage = nil
            medicalLoadedAt = nil
            if let previous = dashboard {
                dashboard = HomeDashboard(
                    session: previous.session, members: previous.members, selectedMemberID: memberID,
                    medical: HomeMedicalOverview(cards: [], completeData: nil)
                )
            }
        }
        selectedMemberID = memberID
        memberContextStore.select(memberID: memberID)
    }

    func selectMember(_ memberID: Int?) {
        beginSelection(memberID)
        memberLoadTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            await self?.load(syncRemote: false)
        }
    }

    func switchMemberAndLoad(_ memberID: Int) async {
        beginSelection(memberID)
        await load(syncRemote: true)
    }

    /// Bind a save to the member and account visible at the time the editor opened.
    func saveArchiveMetrics(_ values: [String: Double], memberID: Int, accountID: Int64) async throws {
        guard case .signedIn(let session) = sessionStore.state, session.accountID == accountID,
              selectedMemberID == memberID, dashboard?.session.accountID == accountID,
              let member = dashboard?.members.first(where: { $0.id == memberID }),
              member.effectiveBinding.canEdit, member.relationship != "demo",
              dashboard?.medical.completeData?.memberId == memberID else { throw CancellationError() }
        let profile = try await memberModuleSetupUseCase.medicalQueryAPI.updateMemberMetrics(
            memberID: memberID, values: values
        )
        guard profile.member == memberID else { throw URLError(.cannotParseResponse) }
        guard selectedMemberID == memberID,
              case .signedIn(let current) = sessionStore.state, current.accountID == accountID,
              dashboard?.session.accountID == accountID else { return }
        updateMedicalCompleteData { data in
            guard data.memberId == memberID else { return }
            var updated = profile
            // PATCH can omit the aggregate projections supplied by complete-data.
            if let previous = data.memberMedicalProfile, previous.id == profile.id {
                updated.guidanceSections = profile.guidanceSections ?? previous.guidanceSections
                updated.riskAssessmentSummary = profile.riskAssessmentSummary ?? previous.riskAssessmentSummary
                updated.examPlanSummary = profile.examPlanSummary ?? previous.examPlanSummary
                updated.guidanceUpdatedAt = profile.guidanceUpdatedAt ?? previous.guidanceUpdatedAt
            }
            data.memberMedicalProfile = updated
        }
    }

    func memberLookupResult(for memberID: Int) -> MedicationReminderMemberLookupResult {
        let members = dashboard?.members ?? memberContextStore.context.members
        if members.contains(where: { $0.id == memberID }) {
            return .available
        }
        if isLoadingMedical || dashboard == nil {
            return .loading
        }
        return .unavailable
    }

    func waitForMemberAvailability(_ memberID: Int, timeoutSeconds: TimeInterval = 12) async -> MedicationReminderMemberLookupResult {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            switch memberLookupResult(for: memberID) {
            case .available, .unavailable:
                return memberLookupResult(for: memberID)
            case .loading:
                if dashboard == nil {
                    await loadInitialIfNeeded(syncRemote: true)
                } else if isLoadingMedical == false {
                    await load(syncRemote: true)
                }
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }
        return memberLookupResult(for: memberID)
    }

    func memberExists(_ memberID: Int) -> Bool {
        memberLookupResult(for: memberID) == .available
    }

    func notifyMedicationReminderUnavailable(_ message: String) {
        notificationClient.warning(
            message,
            title: L10n.text("medication_reminder.title"),
            source: "medication_reminder"
        )
    }

    func notifyHealthResourceChangedRouteMissing() {
        notificationClient.info(
            L10n.text("notification.health_resource_changed.route_missing.toast"),
            title: L10n.text("notification.health_resource_changed.medication_plan.title"),
            source: "push"
        )
    }

    /// 记录首页医疗卡片跳转行为，便于后续分析用户使用路径。
    func logMedicalListNavigation(kind: HomeDashboard.MedicalCard.Kind) {
        logger.info(
            "首页医疗卡片跳转 kind=\(kind) selectedMemberID=\(selectedMemberID.map(String.init) ?? "nil")",
            module: logModule
        )
    }

    /// 打开家庭档案入口：有成员则进入成员详情，无成员则进入创建流程。
    func openFamilyArchiveEntry() {
        if let memberID = selectedMemberID {
            pendingMemberDetailMemberID = memberID
        } else {
            activeSheet = .addMember(.create())
        }
    }

    /// 列表页按需懒加载明细后，回写首页持有的 `completeData`，避免再次进入列表重复请求。
    func updateMedicalCompleteData(
        _ transform: (inout SparkMedicalSyncAPI.RemoteMemberCompleteData) -> Void
    ) {
        guard var dashboard else { return }
        guard var completeData = dashboard.medical.completeData else { return }

        transform(&completeData)
        dashboard.medical.completeData = completeData
        self.dashboard = dashboard
    }

    func deleteMember(_ member: Member) async {
        let didDelete = await memberContextStore.deleteMember(member)
        guard didDelete else {
            notificationClient.error(
                L10n.text("common.error"),
                title: L10n.text("common.error"),
                source: "home.member.delete"
            )
            return
        }
        if selectedMemberID == member.id {
            selectedMemberID = nil
            memberContextStore.select(memberID: nil)
        }
        await load(syncRemote: true)
    }

    /// 是否展示医疗模块分区
    var shouldShowMedicalSection: Bool {
        isModuleEnabled(.medical)
    }

    /// 是否展示饮食健康模块分区
    var shouldShowNutritionSection: Bool {
        isModuleEnabled(.nutrition)
    }

    /// 当前成员未开通任何首页可见模块时，展示模块维护入口。
    var shouldShowModuleMaintenanceSection: Bool {
        selectedMemberID != nil && !shouldShowMedicalSection && !shouldShowNutritionSection
    }

    /// 判断指定健康模块是否启用展示。
    /// 默认不开通：只有成员对应模块存在启用配置时，首页才展示对应分区。
    /// - Parameter module: 待判断的功能模块枚举
    /// - Returns: true 页面渲染该模块分区，false 隐藏
    private func isModuleEnabled(_ module: MemberSetupModule) -> Bool {
        // 过滤出当前成员对应模块的全部配置
        let visibleSettings = currentMemberModuleSettings.filter { $0.moduleCode == module.rawValue }
        // 存在配置，只要有一条标记为启用就展示
        return visibleSettings.contains(where: \.isEnabled)
    }

    /// 加载当前选中成员的全部健康模块配置并排序更新UI状态
    private func loadCurrentMemberModuleSettings() async {
        // 未选中任何成员，清空模块配置列表直接返回
        guard let memberID = selectedMemberID else {
            currentMemberModuleSettings = []
            return
        }
        do {
            let settings = try await memberModuleSetupUseCase.loadModuleSettings(memberID: memberID)
            guard memberID == selectedMemberID, !Task.isCancelled else { return }
            // 按展示序号升序排序后更新发布状态
            currentMemberModuleSettings = settings.sorted { $0.displayOrder < $1.displayOrder }
            logger.info(
                "首页成员模块配置已刷新 memberID=\(memberID) count=\(currentMemberModuleSettings.count)",
                module: logModule
            )
        } catch {
            guard memberID == selectedMemberID, !Task.isCancelled else { return }
            currentMemberModuleSettings = []
            logger.warning(
                "首页成员模块配置加载失败 memberID=\(memberID) error=\(error.localizedDescription)",
                module: logModule
            )
        }
    }

#if DEBUG

    func injectPreviewDashboard(_ dashboard: HomeDashboard) {
        self.dashboard = dashboard
        self.errorMessage = nil
        self.isLoading = false
        self.isLoadingMedical = false
        self.selectedMemberID = dashboard.selectedMember?.id
    }
#endif
}
