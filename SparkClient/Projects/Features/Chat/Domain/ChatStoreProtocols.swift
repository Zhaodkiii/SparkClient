import Foundation

nonisolated struct ChatPendingMessageBlock: Sendable {
    let threadID: UUID
    let clientMessageID: UUID
    let block: ChatMessageBlock
}

/// A non-nil value replaces the local history boundary, including the end of history.
nonisolated struct ChatHistoryBoundary: Sendable {
    let before: String?
    let expectedBefore: String?
    let reloadWindow: Bool

    init(before: String?, expectedBefore: String? = nil, reloadWindow: Bool = false) {
        self.before = before
        self.expectedBefore = expectedBefore
        self.reloadWindow = reloadWindow
    }
}

nonisolated struct ChatHistoryAnchor: Sendable {
    let id: UUID
    let date: Date
}

nonisolated protocol ChatThreadStoring: Sendable {
    func loadActiveThread() async -> ChatThread?
    func loadThread(id: UUID) async -> ChatThread?
    func loadThreadListItems() async -> [ChatThreadListItem]
    /// 单线程列表投影（用于 DB 通知后局部刷新一行）。
    func loadThreadListItem(threadID: UUID) async -> ChatThreadListItem?
    func createThread(memberID: Int?, title: String, imageDeliveryModeRaw: String?, rolePrompt: String) async throws -> ChatThread
    func updateThreadMemberBinding(threadID: UUID, memberID: Int?) async
    func updateThreadImageDeliveryMode(threadID: UUID, imageDeliveryModeRaw: String?) async
    func updateThreadTitle(threadID: UUID, title: String) async
    func updateThreadGenerationConfig(
        threadID: UUID,
        currentModelName: String?,
        temperature: Double?,
        topP: Double,
        maxTokens: Int?,
        maxMessages: Int,
        rolePrompt: String
    ) async
    func updateThreadAppearance(
        threadID: UUID,
        title: String,
        iconName: String?,
        iconColorName: String?
    ) async
    func updateThreadPinState(
        threadID: UUID,
        isPinned: Bool,
        pinnedAt: Date?
    ) async
    func softDeleteThread(id: UUID) async
}

nonisolated protocol ChatMessageStoring: Sendable {
    func loadMessages(threadID: UUID, limit: Int, before: Date?, beforeClientMessageID: UUID?) async -> [ChatMessage]
    func loadMessages(threadID: UUID, limit: Int, after: Date, afterClientMessageID: UUID) async -> [ChatMessage]
    func loadMessages(clientMessageIDs: [UUID]) async -> [ChatMessage]
    func appendMessage(_ message: ChatMessage) async throws -> ChatMessage
    func upsertLocalMessage(_ message: ChatMessage) async throws -> ChatMessage
    func softDeleteMessage(clientMessageID: UUID) async throws
    func updateMessageDeliveryState(clientMessageID: UUID, state: ChatDeliveryState, notifyUI: Bool) async
    func updateMessageBlocks(clientMessageID: UUID, blocks: [ChatMessageBlock], markPendingForSync: Bool) async
    @discardableResult
    func upsertMessageBlock(clientMessageID: UUID, block: ChatMessageBlock, markPendingForSync: Bool) async -> Bool
    func appendUsageEvent(_ event: ChatMessageUsageEvent) async
    func upsertUsageSummary(_ summary: ChatMessageUsageSummary) async
}

extension ChatMessageStoring {
    func loadMessages(threadID: UUID, limit: Int, before: Date? = nil) async -> [ChatMessage] {
        await loadMessages(threadID: threadID, limit: limit, before: before, beforeClientMessageID: nil)
    }

    func updateMessageDeliveryState(clientMessageID: UUID, state: ChatDeliveryState) async {
        await updateMessageDeliveryState(clientMessageID: clientMessageID, state: state, notifyUI: true)
    }
}

nonisolated protocol ChatAttachmentDownloadStoring: Sendable {
    func loadPendingAttachmentDownloadJobs(limit: Int) async -> [ChatAttachmentDownloadJobRecord]
    func updateAttachmentDownloadJob(
        id: UUID,
        state: ChatAttachmentDownloadJobRecord.State,
        localFileURLString: String?
    ) async
}

nonisolated protocol ChatRepository: ChatThreadStoring, ChatMessageStoring, ChatAttachmentDownloadStoring {}

/// Only sync workers may advance a cursor or acknowledge a specific upload.
nonisolated protocol ChatReplicaStore: ChatRepository {
    func loadThreadSyncCursor() async -> ChatSyncCursor?
    func loadMessageSyncCursor(for threadID: UUID) async -> ChatSyncCursor?
    func historyAnchor(threadID: UUID, through: Date, excluding: [UUID]) async -> ChatHistoryAnchor?
    func loadChatHistoryBefore(threadID: UUID) async -> String?
    func loadPendingThreadDeletionIDs(limit: Int) async -> [UUID]
    func removePendingThreadDeletionIDs(_ ids: [UUID], accountID: Int64) async throws
    func loadOutboxMessages(limit: Int) async -> [ChatMessage]
    func loadPendingMessageBlocks(limit: Int) async -> [ChatPendingMessageBlock]
    func acknowledgeThreadUpload(_ sent: ChatThread, remote: ChatThread, accountID: Int64) async throws
    func loadDirtyChatThreads() async -> [ChatThread]
    func applyRemoteHistoryClear(threadID: UUID, through: Date, accountID: Int64) async throws
    func currentChatAccountID() async -> Int64?
    /// A pull page and its opaque download cursor are one durable unit.
    func commitRemoteMessages(_ messages: [ChatMessage], threadID: UUID, cursor: ChatSyncCursor?, accountID: Int64, history: ChatHistoryBoundary?) async throws
    func commitRemoteThreads(_ threads: [ChatThread], cursor: ChatSyncCursor?, accountID: Int64) async throws
    func recoverInterruptedChatOperations(accountID: Int64) async throws
    func acknowledgeUploads(messages: [ChatMessage], blocks: [ChatPendingMessageBlock], ack: ChatPushAckResponse, accountID: Int64) async throws
}

enum ChatStorageError: Error {
    case staleAccount
    case mismatchedThread
    case duplicateMessage
    case invalidReceipt
}

extension ChatReplicaStore {
    func commitRemoteMessages(
        _ messages: [ChatMessage], threadID: UUID, cursor: ChatSyncCursor?, accountID: Int64
    ) async throws {
        try await commitRemoteMessages(messages, threadID: threadID, cursor: cursor, accountID: accountID, history: nil)
    }
}
