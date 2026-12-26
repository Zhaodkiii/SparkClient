// Compile the actual scheduler, inbound pagination and engine against deterministic in-memory boundaries.
import Foundation

nonisolated struct ChatThread: Sendable {
    let id: UUID
    var title = ""
    var isDeleted = false
    var deletedAt: Date?
    var serverUpdatedAt: Date?
    var syncSequence: Int64? = 1
    var clearedThrough: Date?
    var threadID: UUID { id }
}
nonisolated struct ChatMessage: Sendable {
    let threadID: UUID
    var syncSequence: Int64? = 1
    var clientMessageID = UUID()
    var createdAt = Date(timeIntervalSince1970: 100)
    var serverUpdatedAt: Date? = Date()
}
nonisolated struct ChatSyncCursor: Sendable { let value: String }
nonisolated struct ChatRemotePullResult: Sendable {
    let cursor: String?
    let messages: [ChatMessage]
    var hasMore = false
    var historySupported = false
    var before: String?
}
nonisolated struct ChatRemoteThreadPullResult: Sendable {
    let cursor: String?
    var threads: [ChatThread] = []
    var hasMore = false
}
nonisolated struct Backend: Sendable { let code: Int; let msg: String }
nonisolated enum SparkNetworkError: Error { case invalidResponse, httpError(Int, Backend?, String), deleted(UUID) }
nonisolated enum ChatSyncEngineDTOMapper {
    static func toDomain(_ message: ChatMessage) -> ChatMessage? { message }
    static func toDomainThread(_ thread: ChatThread) -> ChatThread? { thread }
}
nonisolated struct ChatConversationChangeEvent: Sendable {
    enum Kind { case messagesAppended, messagesUpdated, messagesMerged, threadsChanged }
    let kind: Kind
    let threadID: UUID?
    var affectsThreadList = true
}
nonisolated enum Module { case general }
nonisolated struct Logger: Sendable { func warning(_ message: String, module: Module) {} }
typealias ConsoleLogger = Logger

nonisolated struct ChatHistoryAnchor: Sendable { let id: UUID; let date: Date }
nonisolated struct ChatHistoryBoundary: Sendable {
    let before: String?
    var expectedBefore: String? = nil
    var reloadWindow = false
}
protocol ChatReplicaStore: Sendable {
    func currentChatAccountID() async -> Int64?
    func recoverInterruptedChatOperations(accountID: Int64) async throws
    func loadActiveThread() async -> ChatThread?
    func loadDirtyChatThreads() async -> [ChatThread]
    func historyAnchor(threadID: UUID, through: Date, excluding: [UUID]) async -> ChatHistoryAnchor?
    func applyRemoteHistoryClear(threadID: UUID, through: Date, accountID: Int64) async throws
    func loadThread(id: UUID) async -> ChatThread?
    func loadMessageSyncCursor(for id: UUID) async -> ChatSyncCursor?
    func loadThreadSyncCursor() async -> ChatSyncCursor?
    func loadChatHistoryBefore(threadID: UUID) async -> String?
    func commitRemoteMessages(_ rows: [ChatMessage], threadID: UUID, cursor: ChatSyncCursor?, accountID: Int64, history: ChatHistoryBoundary?) async throws
    func commitRemoteThreads(_ rows: [ChatThread], cursor: ChatSyncCursor?, accountID: Int64) async throws
}
actor Memory: ChatReplicaStore {
    let active = UUID()
    var owner: Int64 = 1
    var deleted = Set<UUID>()
    var cursor: ChatSyncCursor?
    var before: String?
    func seedCursor(_ value: String) { cursor = .init(value: value) }
    func removeCheckpoints() { cursor = nil; before = nil }
    var received = 0
    var cleared = false
    var reloads = 0
    var anchor: ChatMessage?
    func seed(_ row: ChatMessage) { anchor = row }
    func historyAnchor(threadID: UUID, through: Date, excluding: [UUID]) -> ChatHistoryAnchor? {
        guard let anchor, anchor.createdAt <= through, !excluding.contains(anchor.clientMessageID) else { return nil }
        return .init(id: anchor.clientMessageID, date: anchor.createdAt)
    }
    func applyRemoteHistoryClear(threadID: UUID, through: Date, accountID: Int64) {
        precondition(owner == accountID)
        before = nil
        cleared = true
    }
    var recovered: [Int64] = []
    func switchUser() { owner = 2; before = nil; cursor = nil }
    func currentChatAccountID() -> Int64? { owner }
    func recoverInterruptedChatOperations(accountID: Int64) { recovered.append(accountID) }
    func loadActiveThread() -> ChatThread? { owner == 1 ? loadThread(id: active) : nil }
    func loadDirtyChatThreads() -> [ChatThread] { [] }
    func loadThread(id: UUID) -> ChatThread? { ChatThread(id: id, isDeleted: deleted.contains(id)) }
    func loadMessageSyncCursor(for id: UUID) -> ChatSyncCursor? { cursor }
    func loadThreadSyncCursor() -> ChatSyncCursor? { nil }
    func loadChatHistoryBefore(threadID: UUID) -> String? { before }
    func commitRemoteMessages(_ rows: [ChatMessage], threadID: UUID, cursor: ChatSyncCursor?, accountID: Int64, history: ChatHistoryBoundary?) {
        precondition(owner == accountID)
        if let history {
            if let expected = history.expectedBefore, before != expected { return }
            if history.reloadWindow { reloads += 1 }
            before = history.before
        }
        received += rows.count
        if let cursor { self.cursor = cursor }
    }
    func commitRemoteThreads(_ rows: [ChatThread], cursor: ChatSyncCursor?, accountID: Int64) {
        precondition(owner == accountID)
        for row in rows {
            if row.isDeleted { deleted.insert(row.id) }
            if let date = row.clearedThrough { applyRemoteHistoryClear(threadID: row.id, through: date, accountID: accountID) }
        }
    }
}
actor ChatRealtimeSyncClient {
    var callback: (@Sendable (ChatSyncHint) async -> Void)?
    var reconnects = 0
    func start(_ handler: @escaping @Sendable (ChatSyncHint) async -> Void) { callback = handler }
    func stop() { callback = nil }
    func reconnect() { reconnects += 1 }
}
actor SparkChatRemoteAPI {
    var list = 0
    var requests: [UUID] = []
    var malformed = false
    var legacy = false
    func serveLegacy(_ active: Bool) { legacy = active }
    var uploads = UploadProbe()
    var anchor: ChatMessage?
    var clearFailed = true
    func allowClear() { clearFailed = false }
    func clearHistory(threadID: UUID, through: Date) throws -> Date {
        guard !clearFailed else { throw SparkNetworkError.invalidResponse }
        return through
    }
    func seed(_ row: ChatMessage) { anchor = row }
    func corrupt() { malformed = true }
    func pullThreads(cursor: String?) throws -> ChatRemoteThreadPullResult {
        list += 1
        return ChatRemoteThreadPullResult(cursor: "v3:threads")
    }
    func pull(threadID: UUID, window: ChatPullWindow) throws -> ChatRemotePullResult {
        requests.append(threadID)
        if legacy {
            switch window {
            case .latest: return .init(cursor: "v2:one", messages: [ChatMessage(threadID: threadID, syncSequence: nil)], hasMore: true)
            case .incremental("v2:one"): return .init(cursor: "v2:two", messages: [ChatMessage(threadID: threadID, syncSequence: nil)])
            case .incremental("v2:two"): return .init(cursor: "v2:two", messages: [])
            default: fatalError("unexpected compatibility read")
            }
        }
        if window == .incremental("v3:corrupt") || window == .incremental("v2:two") {
            throw SparkNetworkError.httpError(400, Backend(code: 40034, msg: "invalid_sync_cursor"), "")
        }
        let row = ChatMessage(threadID: threadID)
        if malformed {
            return ChatRemotePullResult(cursor: "v2:timestamp", messages: [row], historySupported: true)
        }
        if window == .latest {
            precondition(window.limit == 40 && window.parameter.name == "latest")
            return ChatRemotePullResult(cursor: "v3:high", messages: [row], hasMore: true, historySupported: true, before: "old")
        }
        if case .history(let before) = window {
            if let anchor {
                switch before {
                case "old":
                    return ChatRemotePullResult(cursor: nil, messages: [row], hasMore: true, historySupported: true, before: "gap")
                case "gap":
                    return ChatRemotePullResult(cursor: nil, messages: [anchor], hasMore: true, historySupported: true, before: "manual")
                default:
                    fatalError("Loading beyond the cache gap must be manual")
                }
            }
            precondition(window.limit == 40 && window.parameter.name == "before" && before == "old")
            return ChatRemotePullResult(cursor: nil, messages: [row], historySupported: true)
        }
        precondition(window == .incremental("v3:high") && window.limit == 200)
        return ChatRemotePullResult(cursor: "v3:high", messages: [])
    }
}
actor UploadProbe {
    var attempts = 0
    var waiting: CheckedContinuation<Void, Never>?
    var deleted: UUID?
    func reject(_ id: UUID) { deleted = id }
    func release() { waiting?.resume(); waiting = nil }
    func drain() async throws {
        attempts += 1
        if attempts == 1 { await withCheckedContinuation { waiting = $0 } }
        if let id = deleted { deleted = nil; throw SparkNetworkError.deleted(id) }
    }
}
nonisolated struct ChatOutboxPipeline: Sendable {
    let repository: any ChatReplicaStore
    let remoteAPI: SparkChatRemoteAPI
    func drain(accountID: Int64) async throws { try await remoteAPI.uploads.drain() }
    func pushThread(threadID: UUID, accountID: Int64) async throws {}
    static func detailID(_ error: Error, message: String, field: String) -> UUID? {
        if case SparkNetworkError.deleted(let id) = error { return id }
        return nil
    }
}

@main struct ChatSyncTests {
    static func eventually(_ check: () async -> Bool) async throws {
        for _ in 0..<500 {
            if await check() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        fatalError("Timed out waiting for sync")
    }
    static func main() async throws {
        let repo = Memory(), api = SparkChatRemoteAPI(), ws = ChatRealtimeSyncClient()
        let out = await api.uploads
        let id = repo.active, other = UUID()
        let engine = ChatSyncEngine(repository: repo, remoteAPI: api, realtimeClient: ws)
        await engine.startRealtimeSync(accountID: 1)
        try await eventually { await out.waiting != nil }
        try await eventually { await repo.received == 1 }
        try await eventually { await ws.callback != nil }
        let hint = await ws.callback!
        let first = await api.requests
        precondition(first == [id]) // No account-wide fetch even with an upload suspended.
        let older = try await engine.pullOlderMessages(threadID: id)
        let end = try await engine.pullOlderMessages(threadID: id)
        let saved = await repo.cursor
        precondition(older && !end && saved?.value == "v3:high")
        await engine.localChange(.init(kind: .messagesAppended, threadID: id))
        await hint(ChatSyncHint(json: ["type": "chat.sync.updated", "thread_ids": [other.uuidString]])!)
        await hint(ChatSyncHint(json: ["type": "chat.sync.updated", "thread_id": id.uuidString, "change": "deleted"])!)
        try await eventually { await api.list >= 2 }
        let afterMetadata = await api.requests
        precondition(afterMetadata == [id, id])
        await out.release()
        try await eventually { await out.attempts == 2 }
        await hint(ChatSyncHint(json: ["type": "chat.sync.updated", "cursor": "untrusted"])!)
        try await eventually { await api.requests.count == 3 }
        await engine.foreground()
        try await eventually { await ws.reconnects == 1 }
        try await eventually { await api.requests.count == 4 }
        await out.reject(id)
        try await engine.syncNow()
        try await eventually { await repo.deleted.contains(id) }
        try await engine.pullThreadMessagesIncrementalOnOpen(threadID: id)
        await engine.stopRealtimeSync()
        await repo.switchUser()
        await engine.startRealtimeSync(accountID: 2)
        try await eventually { await repo.recovered == [1, 2] }
        await hint(.ready) // Previous connection cannot schedule pulls on the replacement account.
        try await Task.sleep(for: .milliseconds(200))
        let final = await api.requests
        precondition(final == [id, id, id, id])
        await engine.stopRealtimeSync()
        let merge = ChatMergeEngine()
        let newer = ChatMessage(threadID: id, syncSequence: 4)
        precondition(merge.shouldSkipApplyingRemote(local: newer, remote: ChatMessage(threadID: id, syncSequence: 3)))
        precondition(merge.shouldSkipApplyingRemote(local: newer, remote: ChatMessage(threadID: id, syncSequence: nil)))
        precondition(!merge.shouldSkipApplyingRemote(local: newer, remote: newer))
        let damaged = Memory(), repair = SparkChatRemoteAPI()
        await damaged.seedCursor("v3:corrupt")
        try await ChatInboundPipeline(repository: damaged, remoteAPI: repair).pullMessages(threadID: damaged.active, accountID: 1)
        let attempts = await repair.requests.count, repaired = await damaged.cursor
        precondition(attempts == 2 && repaired?.value == "v3:high")
        let legacy = Memory(), upgrade = SparkChatRemoteAPI()
        await upgrade.serveLegacy(true)
        let upgradePipeline = ChatInboundPipeline(repository: legacy, remoteAPI: upgrade)
        try await upgradePipeline.pullMessages(threadID: legacy.active, accountID: 1)
        try await upgradePipeline.pullMessages(threadID: legacy.active, accountID: 1)
        let firstCheckpoint = await legacy.cursor, legacyCount = await legacy.received
        precondition(firstCheckpoint?.value == "compat:v2:two" && legacyCount == 2)
        await upgrade.serveLegacy(false)
        try await upgradePipeline.pullMessages(threadID: legacy.active, accountID: 1)
        let afterUpgrade = await legacy.cursor
        precondition(afterUpgrade?.value == "v3:high")
        print("PASS legacy pages, resume, automatic v3 upgrade")
        let old = Memory(), remote = SparkChatRemoteAPI()
        await old.seedCursor("v2:timestamp")
        try await ChatInboundPipeline(repository: old, remoteAPI: remote).pullMessages(threadID: old.active, accountID: 1)
        let migrated = await old.cursor
        precondition(migrated?.value == "v3:high")
        await remote.corrupt()
        do {
            try await ChatInboundPipeline(repository: old, remoteAPI: remote).pullMessages(threadID: old.active, accountID: 1)
            fatalError("A timestamp page cannot overwrite a sequence position")
        } catch SparkNetworkError.invalidResponse {}
        let stillValid = await old.cursor
        precondition(stillValid?.value == migrated?.value)
        let local = Memory(), history = SparkChatRemoteAPI()
        let anchor = ChatMessage(threadID: local.active, createdAt: Date(timeIntervalSince1970: 100))
        await local.seed(anchor)
        await history.seed(anchor)
        // Same timestamp, distinct message IDs, and a process restart halfway through the gap.
        let initial = ChatInboundPipeline(repository: local, remoteAPI: history)
        try await initial.pullMessages(threadID: local.active, accountID: 1)
        try await initial.pullOlderMessages(threadID: local.active, accountID: 1)
        let checkpoint = await local.before, reloads = await local.reloads
        precondition(reloads == 1 && ChatHistoryGap.decode(checkpoint!)?.token == "gap")
        let bridge = ChatSyncEngine(repository: local, remoteAPI: history)
        await bridge.startRealtimeSync(accountID: 1)
        try await eventually { await local.before == "manual" }
        let gapPending = await bridge.hasPendingHistoryGap(threadID: local.active)
        precondition(!gapPending)
        let rows = await local.received
        precondition(rows == 3)
        do {
            try await bridge.clearHistory(threadID: local.active)
            fatalError("Failed clear must surface")
        } catch SparkNetworkError.invalidResponse {}
        let retained = await bridge.hasOlderMessages(threadID: local.active)
        precondition(retained)
        await history.allowClear()
        try await bridge.clearHistory(threadID: local.active)
        let cleared = await local.cleared
        let more = await bridge.hasOlderMessages(threadID: local.active)
        precondition(cleared && !more)
        await history.uploads.release()
        await bridge.stopRealtimeSync()
        let firstUpload = Memory(), cloud = SparkChatRemoteAPI()
        let fresh = ChatSyncEngine(repository: firstUpload, remoteAPI: cloud)
        await fresh.startRealtimeSync(accountID: 1)
        try await eventually { await cloud.uploads.waiting != nil }
        try await eventually { await firstUpload.received == 1 }
        await firstUpload.removeCheckpoints()
        let unsynced = UUID()
        do {
            try await fresh.clearHistory(threadID: unsynced)
            fatalError("Clearing a thread without an ACK still requires a server cutoff")
        } catch SparkNetworkError.invalidResponse {}
        let prematurelyCleared = await firstUpload.cleared
        precondition(!prematurelyCleared)
        await cloud.allowClear()
        try await fresh.clearHistory(threadID: unsynced)
        let clearedUnsynced = await firstUpload.cleared
        precondition(clearedUnsynced)
        await cloud.uploads.release()
        await fresh.stopRealtimeSync()
        print("PASS  independent pulls, trailing upload, latest/history, targeted hints, foreground, deletion, account switch, out-of-order replay, cursor repair + migration + invalid response, same-time gap + restart, clear failure + success + first upload")
    }
}
