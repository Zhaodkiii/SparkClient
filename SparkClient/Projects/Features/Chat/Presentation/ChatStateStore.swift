import SwiftUI
import Combine

/// 聊天会话全局状态管理仓库
/// 遵循 MainActor 保证UI线程执行，ObservableObject 对外发布状态变更驱动UI刷新
@MainActor
final class ChatStateStore: ObservableObject {
    let timeline = ChatTimelineStore()
    // Keep only identifiers for the last follow-up per conversation in this session.
    var recheckLinks: [UUID: (message: UUID, member: Int, plan: Int)] = [:]

    // MARK: - 会话列表 状态
    /// 所有聊天会话列表数据（对外只读）
    @Published private(set) var threadItems: [ChatThreadListItem] = []
    /// 当前选中的会话ID
    @Published private(set) var selectedThreadID: UUID?
    /// 全局加载状态（会话/消息列表加载）
    @Published private(set) var isLoading = false
    @Published private(set) var runs: [UUID: ChatGeneration] = [:]
    private(set) var sessionEpoch = UUID()
    var isSending: Bool { selectedThreadID.flatMap { runs[$0] } != nil }
    func isGenerating(in threadID: UUID) -> Bool { runs[threadID] != nil }
    private var optimistic: [UUID: ChatMessage] = [:]
    private var liveBlocks: [UUID: [UUID: ChatMessageBlock]] = [:]
    var onSessionReset: (() -> Void)?


    // MARK: - 输入框草稿 & 附件 状态
    /// 按会话ID存储输入框草稿内容（文本、附件、配置等）
    @Published private var composerDrafts: [UUID: ChatComposerDraft] = [:]
    /// 新会话草稿的默认启动偏好。
    private var composerStartupPreferences: ChatComposerStartupPreferences = .default
    /// 待发送附件上传进度（由发送业务逻辑实时回写更新）
    @Published private(set) var composerAttachmentUploadProgress: [UUID: Double] = [:]
    /// 选图后预处理/ OCR 附件状态（按附件ID维度管理）
    @Published private(set) var composerPreparedAttachmentStates: [UUID: ChatComposerPreparedAttachmentState] = [:]

    // MARK: - 计算属性
    /// 当前选中的会话实体
    var selectedThread: ChatThread? {
        threadItems.first(where: { $0.id == selectedThreadID })?.thread
    }

    func persistedMessages(for threadID: UUID) -> [ChatMessage] {
        timeline[threadID].rows
    }

    // MARK: - 会话列表 操作
    /// 全量更新会话列表，并自动修正选中态
    func setThreads(_ items: [ChatThreadListItem]) {
        let retained = Set(items.map(\.id))
        for old in threadItems where !retained.contains(old.id) { evict(old.id) }
        if threadItems != items { threadItems = items }
        // 如果当前选中会话已不在列表中，自动切换为列表第一个
        if let selectedThreadID, items.contains(where: { $0.id == selectedThreadID }) == false {
            self.selectedThreadID = items.first?.id
        }
        // 无选中会话时，默认选中第一条
        if self.selectedThreadID == nil {
            self.selectedThreadID = items.first?.id
        }
    }

    /// 新增/更新单条会话，并按最新消息时间倒序重排（数据库通知局部刷新使用）
    func upsertThreadListItem(_ item: ChatThreadListItem) {
        var next = threadItems
        if let old = next.firstIndex(where: { $0.id == item.id }) {
            guard next[old] != item else { return }
            next.remove(at: old)
        }
        let index = next.firstIndex { other in
            if item.thread.isPinned != other.thread.isPinned { return item.thread.isPinned }
            if item.thread.isPinned, item.thread.pinnedAt != other.thread.pinnedAt {
                return (item.thread.pinnedAt ?? .distantPast) > (other.thread.pinnedAt ?? .distantPast)
            }
            return item.latestMessageAt > other.latestMessageAt
        }
        next.insert(item, at: index ?? next.endIndex)
        threadItems = next
        // 无选中会话时默认选中第一条
        if selectedThreadID == nil {
            selectedThreadID = threadItems.first?.id
        }
    }

    /// 移除指定会话（软删除场景），并同步修正选中态
    func removeThreadListItem(id: UUID) {
        evict(id)
        threadItems.removeAll { $0.id == id }
        // 删除的是当前选中会话，则自动选中列表第一条
        if selectedThreadID == id {
            selectedThreadID = threadItems.first?.id
        }
    }

    private func evict(_ id: UUID) {
        discardRun(for: id)
        timeline.remove(id)
        recheckLinks[id] = nil
        newlyCreatedThreadMarkers[id] = nil
        for attachment in composerDrafts[id]?.attachments ?? [] {
            composerAttachmentUploadProgress[attachment.id] = nil
            composerPreparedAttachmentStates[attachment.id] = nil
        }
        composerDrafts[id] = nil
    }

    /// 手动设置当前选中的会话ID
    func setSelectedThreadID(_ threadID: UUID?) {
        if selectedThreadID != threadID { selectedThreadID = threadID }
    }

    // MARK: - 新建对话触发标记（CHAT-000028 3.3）
    /// 进程内「本次新建对话」标记（threadID -> 创建时间）：
    /// 用于区分新建对话首次初始化（可触发科普问题生成）与重新进入旧对话（只允许修复）。
    /// 标记仅进程内有效，App 重启后自然失效（重启进入视为重新进入）。
    private var newlyCreatedThreadMarkers: [UUID: Date] = [:]
    /// 标记有效期：超时后进入不再视为新建链路
    private static let newlyCreatedMarkerLifetime: TimeInterval = 120

    /// 标记 thread 为本次新建对话（由创建对话编排层调用）。
    func markThreadAsNewlyCreated(_ threadID: UUID) {
        newlyCreatedThreadMarkers[threadID] = Date()
    }

    /// 是否仍带有未消费（且未过期）的新建标记。
    func isThreadMarkedAsNewlyCreated(_ threadID: UUID) -> Bool {
        newlyCreatedThreadCreatedAt(threadID) != nil
    }

    /// 清除新建标记（新建链路 ensure + 生成注册完成后调用；
    /// 保持期间可阻止并发消息加载中的 reenter repair 误修复新插入的 generating 卡片）。
    func clearThreadWasJustCreatedMarker(_ threadID: UUID) {
        newlyCreatedThreadMarkers[threadID] = nil
    }

    private func newlyCreatedThreadCreatedAt(_ threadID: UUID) -> Date? {
        guard let createdAt = newlyCreatedThreadMarkers[threadID] else { return nil }
        guard Date().timeIntervalSince(createdAt) <= Self.newlyCreatedMarkerLifetime else {
            newlyCreatedThreadMarkers[threadID] = nil
            return nil
        }
        return createdAt
    }

    func removeMessage(_ id: UUID, from threadID: UUID) {
        timeline.mutate(threadID) { $0.remove(id) }
    }

    /// A persisted block may lag the live text checkpoint. Overlay only
    /// newer revisions and keep local tool continuations on the same row.
    private func project(_ rows: [ChatMessage], in id: UUID) -> [ChatMessage] {
        let previous = Dictionary(timeline[id].rows.map { ($0.clientMessageID, $0) }, uniquingKeysWith: { _, last in last })
        return rows.compactMap { message in
            guard message.threadID == id, !message.isTombstone else { return nil }
            let merged = previous[message.clientMessageID].map { message.mergingLocalInlineToolInteractionBlocks(from: $0) }
            let row = applyingLiveBlocks(merged ?? message)
            if let run = runs[id], run.id == row.clientMessageID, run.live.message != row {
                run.live.message = row
            }
            return row
        }
    }

    func setMessages(_ messages: [ChatMessage], for id: UUID, hasMore: Bool? = nil, hasLater: Bool = false) {
        var visible = project(messages, in: id)
        if let echo = optimistic[id], !visible.contains(where: { $0.clientMessageID == echo.clientMessageID }) {
            visible.append(echo)
        }
        timeline.mutate(id) { $0.replace(visible, earlier: hasMore ?? $0.hasEarlier, later: hasLater) }
    }

    func mergePage(_ messages: [ChatMessage], for id: UUID, direction: ChatMessageWindow.Direction, more: Bool) {
        let page = project(messages, in: id)
        timeline.mutate(id) { $0.apply(page, direction: direction, hasMore: more) }
    }

    func integrate(_ batch: [ChatMessage], threadID: UUID, removed: Set<UUID> = []) {
        let changes = project(batch, in: threadID)
        let preserve = timeline.isReviewing(threadID)
        timeline.mutate(threadID) { $0.apply(changes, removed: removed, retainViewport: preserve) }
    }

    func updateMessages(_ messages: [ChatMessage], for threadID: UUID) {
        let visible = Set(timeline[threadID].rows.map(\.clientMessageID))
        let updates = messages.filter { visible.contains($0.clientMessageID) }
        if !updates.isEmpty { integrate(updates, threadID: threadID) }
    }

    func requestScrollToBottom(for id: UUID) {
        timeline.setReviewing(id, false)
        timeline.mutate(id) { $0.scrollRequest &+= 1 }
    }

    // MARK: - 输入框草稿 文本管理
    /// 设置指定会话输入框草稿文本
    func setConsultationMode(_ mode: ChatConsultationMode?, for threadID: UUID) {
        updateComposerDraft(for: threadID) { $0.consultationMode = mode }
    }

    func setDraft(_ text: String, for threadID: UUID?) {
        updateComposerDraft(for: threadID) { draft in
            draft.text = text
        }
    }

    /// 获取指定会话输入框草稿文本
    func draft(for threadID: UUID?) -> String {
        composerDraft(for: threadID).text
    }

    /// 获取指定会话完整草稿对象（无则返回空草稿）
    func composerDraft(for threadID: UUID?) -> ChatComposerDraft {
        guard let threadID else { return ChatComposerDraft() }
        return composerDrafts[threadID] ?? makeDefaultComposerDraft()
    }

    /// 清空输入框全部内容（文本、附件、健康资料引用等）
    func clearDraft(for threadID: UUID?) {
        clearComposerSurface(for: threadID, includingHealthResourceRefs: true)
    }

    /// 发送消息后：仅清空文本和附件，保留AI检索的健康资料引用
    func clearComposerTextAndAttachments(for threadID: UUID?) {
        clearComposerSurface(for: threadID, includingHealthResourceRefs: false)
    }

    /// 内部统一清空输入面板逻辑
    /// - Parameters:
    ///   - threadID: 会话ID
    ///   - includingHealthResourceRefs: 是否同时清空健康资料引用
    private func clearComposerSurface(for threadID: UUID?, includingHealthResourceRefs: Bool) {
        // 收集当前草稿内所有附件ID，用于后续清理上传状态
        let attachmentIDsToClear: [UUID]? = threadID.flatMap { id in
            composerDrafts[id]?.attachments.map(\.id)
        }

        // 重置草稿基础内容与弹窗状态
        updateComposerDraft(for: threadID) { draft in
            draft.consultationMode = nil
            draft.text = ""
            draft.attachments = []
            // 按需清空健康资料引用
            if includingHealthResourceRefs {
                draft.pendingHealthResourceRefs = []
            }
            draft.isShowingAttachmentMenu = false
            draft.isShowingPhotoPicker = false
            draft.isShowingCamera = false
            draft.previewSelection = nil
        }

        // 清理附件上传进度、预处理状态
        if let attachmentIDsToClear {
            for aid in attachmentIDsToClear {
                composerAttachmentUploadProgress.removeValue(forKey: aid)
                composerPreparedAttachmentStates.removeValue(forKey: aid)
            }
        } else {
            composerAttachmentUploadProgress = [:]
            composerPreparedAttachmentStates = [:]
        }
    }

    // MARK: - 附件上传 & 预处理状态
    /// 更新单条附件的上传进度
    func setComposerAttachmentUploadProgress(id: UUID, progress: Double) {
        composerAttachmentUploadProgress[id] = progress
    }

    /// 清空所有附件上传进度
    func clearComposerAttachmentUploadProgress() {
        composerAttachmentUploadProgress = [:]
    }

    /// 设置指定附件的预处理状态（选图/OCR/解析）
    func setComposerPreparedAttachmentState(id: UUID, _ state: ChatComposerPreparedAttachmentState) {
        composerPreparedAttachmentStates[id] = state
    }

    /// 查询指定附件的预处理状态
    func composerPreparedAttachmentState(id: UUID) -> ChatComposerPreparedAttachmentState? {
        composerPreparedAttachmentStates[id]
    }

    /// 移除指定附件的预处理状态记录
    func removeComposerPreparedAttachmentState(id: UUID) {
        composerPreparedAttachmentStates.removeValue(forKey: id)
    }

    /// 获取指定会话所有已完成预处理的附件
    func preparedAttachments(for threadID: UUID?) -> [ChatPreparedAttachment] {
        let draft = composerDraft(for: threadID)
        return draft.attachments.compactMap { attachment in
            composerPreparedAttachmentStates[attachment.id]?.prepared
        }
    }

    /// 判断当前是否有附件正在预处理/上传（阻塞发送操作）
    func hasBlockingPreparedAttachmentWork(for threadID: UUID?) -> Bool {
        let draft = composerDraft(for: threadID)
        guard draft.attachments.isEmpty == false else { return false }
        // 存在非成功状态的附件，判定为阻塞
        for attachment in draft.attachments {
            guard let state = composerPreparedAttachmentStates[attachment.id] else { continue }
            if state.phase == .success { continue }
            return true
        }
        return false
    }

    /// 彻底重置指定会话的整个输入草稿
    func clearComposer(for threadID: UUID?) {
        guard let threadID else { return }
        composerDrafts[threadID] = makeDefaultComposerDraft()
    }

    // MARK: - 输入框运行时配置 & 弹窗状态
    /// 批量更新输入框运行时标识
    func updateRuntimeFlags(
        for threadID: UUID?,
        update: (inout ChatComposerRuntimeFlags) -> Void
    ) {
        updateComposerDraft(for: threadID) { draft in
            update(&draft.runtimeFlags)
        }
    }

    /// 设置当前会话选中的AI模型名称
    func setSelectedChatModelName(_ name: String?, for threadID: UUID?) {
        updateComposerDraft(for: threadID) { draft in
            draft.runtimeFlags.selectedChatModelName = name
        }
    }

    /// 更新新会话草稿的默认启动偏好。
    func setComposerStartupPreferences(_ preferences: ChatComposerStartupPreferences) {
        composerStartupPreferences = preferences
    }

    /// 控制附件菜单弹窗显示/隐藏
    func setAttachmentMenuPresented(_ isPresented: Bool, for threadID: UUID?) {
        updateComposerDraft(for: threadID) { draft in
            draft.isShowingAttachmentMenu = isPresented
        }
    }

    /// 控制相册选择器弹窗显示/隐藏
    func setPhotoPickerPresented(_ isPresented: Bool, for threadID: UUID?) {
        updateComposerDraft(for: threadID) { draft in
            draft.isShowingPhotoPicker = isPresented
        }
    }

    /// 控制相机弹窗显示/隐藏
    func setCameraPresented(_ isPresented: Bool, for threadID: UUID?) {
        updateComposerDraft(for: threadID) { draft in
            draft.isShowingCamera = isPresented
        }
    }

    // MARK: - 附件增删 & 预览选中
    /// 批量追加附件到输入框
    func appendComposerAttachments(_ attachments: [ChatComposerAttachmentPreview], for threadID: UUID?) {
        guard attachments.isEmpty == false else { return }
        updateComposerDraft(for: threadID) { draft in
            draft.attachments.append(contentsOf: attachments)
            // 默认选中最后一个新增附件作为预览项
            draft.previewSelection = attachments.last?.id
        }
        // 初始化附件状态：待处理 + 进度0
        for item in attachments {
            composerPreparedAttachmentStates[item.id] = .pending
            composerAttachmentUploadProgress[item.id] = 0
        }
    }

    /// 移除指定附件
    func removeComposerAttachment(id: UUID, for threadID: UUID?) {
        updateComposerDraft(for: threadID) { draft in
            draft.attachments.removeAll { $0.id == id }
            // 如果删除的是当前预览项，自动切换为最后一个附件
            if draft.previewSelection == id {
                draft.previewSelection = draft.attachments.last?.id
            }
        }
        // 同步清理该附件的进度、状态记录
        composerAttachmentUploadProgress.removeValue(forKey: id)
        composerPreparedAttachmentStates.removeValue(forKey: id)
    }

    /// 设置当前附件预览选中项
    func setPreviewSelection(_ attachmentID: UUID?, for threadID: UUID?) {
        updateComposerDraft(for: threadID) { draft in
            draft.previewSelection = attachmentID
        }
    }

    // MARK: - 健康资料引用（AI工具检索资料）
    /// 批量追加健康资料引用（限制最大数量、去重）
    func appendHealthResourceRefs(_ refs: [HealthResourceRef], for threadID: UUID?) {
        guard refs.isEmpty == false else { return }
        updateComposerDraft(for: threadID) { draft in
            for ref in refs {
                // 超出最大数量则终止添加
                guard draft.pendingHealthResourceRefs.count < HealthResourceSendValidator.maxRefs else { break }
                // 已存在则跳过（去重）
                guard draft.pendingHealthResourceRefs.contains(where: { $0.id == ref.id }) == false else { continue }
                draft.pendingHealthResourceRefs.append(ref)
            }
        }
    }

    /// 移除单条健康资料引用
    func removeHealthResourceRef(_ ref: HealthResourceRef, for threadID: UUID?) {
        updateComposerDraft(for: threadID) { draft in
            draft.pendingHealthResourceRefs.removeAll { $0.id == ref.id }
        }
    }

    /// 清空所有健康资料引用
    func clearHealthResourceRefs(for threadID: UUID?) {
        updateComposerDraft(for: threadID) { draft in
            draft.pendingHealthResourceRefs = []
        }
    }

    /// 根据用户ID过滤/清空健康资料引用（切换用户场景）
    func pruneHealthResourceRefs(matchingMemberID memberID: Int?, for threadID: UUID?) {
        guard let memberID, memberID > 0 else {
            clearHealthResourceRefs(for: threadID)
            return
        }
        // 只保留对应当前用户的资料引用
        updateComposerDraft(for: threadID) { draft in
            draft.pendingHealthResourceRefs.removeAll { $0.memberID != memberID }
        }
    }

    // MARK: - 全局加载/发送/错误状态
    /// 设置全局加载状态
    func setLoading(_ value: Bool) {
        isLoading = value
    }

    /// 设置消息发送中状态
    func consumeDraft(for thread: UUID) {
        updateComposerDraft(for: thread) {
            $0.consultationMode = nil
            $0.text = ""
            $0.attachments = []
            $0.pendingHealthResourceRefs = []
            $0.previewSelection = nil
        }
    }

    func releasePreparedAttachments(_ draft: ChatComposerDraft) {
        for item in draft.attachments {
            composerPreparedAttachmentStates[item.id] = nil
            composerAttachmentUploadProgress[item.id] = nil
        }
    }

    func restoreUnsent(_ original: ChatComposerDraft, for thread: UUID) {
        updateComposerDraft(for: thread) { next in
            if next.consultationMode == nil { next.consultationMode = original.consultationMode }
            next.text = [original.text, next.text].filter { !$0.isEmpty }.joined(separator: "\n")
            next.attachments = original.attachments + next.attachments
            next.pendingHealthResourceRefs = original.pendingHealthResourceRefs + next.pendingHealthResourceRefs
        }
    }

    func begin(_ run: ChatGeneration) {
        runs[run.threadID] = run
    }

    func finish(_ run: ChatGeneration) {
        guard runs[run.threadID] === run else { return }
        liveBlocks[run.id] = nil
        optimistic[run.threadID] = nil
        runs[run.threadID] = nil
    }

    func discardRun(for thread: UUID) {
        if let run = runs[thread] {
            run.cancel()
            finish(run)
        }
    }

    func showPending(_ message: ChatMessage) {
        optimistic[message.threadID] = message
        integrate([message], threadID: message.threadID)
    }

    func reconcilePending(threadID: UUID, saved: Bool) {
        guard let echo = optimistic.removeValue(forKey: threadID) else { return }
        if !saved {
            removeMessage(echo.clientMessageID, from: threadID)
        }
    }

    func renderLive(_ blocks: [ChatMessageBlock], for run: ChatGeneration) {
        guard runs[run.threadID] === run else { return }
        for block in blocks {
            if let old = liveBlocks[run.id]?[block.id], old.revision >= block.revision { continue }
            liveBlocks[run.id, default: [:]][block.id] = block
        }
        guard let previous = timeline[run.threadID].rows.last(where: { $0.clientMessageID == run.id }) else { return }
        let next = applyingLiveBlocks(previous)
        if next != run.live.message { run.live.message = next }
    }

    func liveRow(for message: ChatMessage) -> ChatLiveRow {
        guard message.deliveryState == .sending, let run = runs[message.threadID],
              run.id == message.clientMessageID else { return .idle }
        return run.live
    }

    private func applyingLiveBlocks(_ message: ChatMessage) -> ChatMessage {
        guard message.deliveryState == .sending, let overlay = liveBlocks[message.clientMessageID] else { return message }
        var blocks = message.blocks
        for block in overlay.values {
            if let index = blocks.firstIndex(where: { $0.id == block.id }) {
                if blocks[index].revision < block.revision { blocks[index] = block }
            } else {
                blocks.append(block)
            }
        }
        return message.replacingBlocks(blocks.sorted { ($0.orderKey ?? 0) < ($1.orderKey ?? 0) })
    }

    // MARK: - 账号切换 全量重置
    /// 切换登录账号时，清空所有内存状态，防止数据串号
    func resetForSessionSwitch() {
        threadItems = []
        timeline.reset()
        recheckLinks.removeAll()
        selectedThreadID = nil
        isLoading = false
        sessionEpoch = UUID()
        for run in runs.values { run.cancel() }
        runs.removeAll()
        optimistic.removeAll()
        liveBlocks.removeAll()
        onSessionReset?()
        composerDrafts = [:]
        composerStartupPreferences = .default
        composerAttachmentUploadProgress = [:]
        composerPreparedAttachmentStates = [:]
    }

    // MARK: - 内部工具方法
    /// 通用草稿更新工具：获取/创建草稿 -> 执行修改 -> 回写
    private func updateComposerDraft(
        for threadID: UUID?,
        update: (inout ChatComposerDraft) -> Void
    ) {
        guard let threadID else { return }
        // 无草稿则新建带默认启动偏好的草稿
        var draft = composerDrafts[threadID] ?? makeDefaultComposerDraft()
        update(&draft)
        composerDrafts[threadID] = draft
    }

    private func makeDefaultComposerDraft() -> ChatComposerDraft {
        var draft = ChatComposerDraft()
        draft.runtimeFlags = ChatComposerRuntimeFlags(startupPreferences: composerStartupPreferences)
        return draft
    }
}
