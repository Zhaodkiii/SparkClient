import Foundation

/// One engine per signed-in runtime. A socket hints at changes; HTTP and
/// account-scoped, transactional storage remain the source of truth.
actor ChatSyncEngine {
    private let repository: any ChatReplicaStore
    private let realtimeClient: ChatRealtimeSyncClient?
    private let inbound: ChatInboundPipeline
    private let outbound: ChatOutboxPipeline
    private let logger: Logger
    private var scheduler = ChatSyncScheduler()
    private var account: Int64?
    private var generation: UInt64 = 0
    private var recoveredAccounts = Set<Int64>()
    private var openThread: UUID?
    private var clearing = Set<UUID>()
    private var startup: Task<Void, Never>?
    private var queued: [ChatSyncRoute: Task<Void, Never>] = [:]
    private var failures: [ChatSyncRoute: Int] = [:]

    init(
        repository: any ChatReplicaStore,
        remoteAPI: SparkChatRemoteAPI,
        realtimeClient: ChatRealtimeSyncClient? = nil,
        logger: Logger = ConsoleLogger()
    ) {
        self.repository = repository
        self.realtimeClient = realtimeClient
        self.inbound = ChatInboundPipeline(repository: repository, remoteAPI: remoteAPI)
        self.outbound = ChatOutboxPipeline(repository: repository, remoteAPI: remoteAPI)
        self.logger = logger
    }

    func startRealtimeSync(accountID: Int64? = nil) async {
        let epoch = generation
        guard let current = await repository.currentChatAccountID(),
              accountID == nil || accountID == current, epoch == generation else { return }
        guard account == nil else { return }
        account = current
        startup = Task { [weak self] in
            await self?.bootstrap(current, epoch: epoch)
        }
    }

    private func bootstrap(_ current: Int64, epoch: UInt64) async {
        guard epoch == generation else { return }
        if !recoveredAccounts.contains(current) {
            do {
                try await repository.recoverInterruptedChatOperations(accountID: current)
                recoveredAccounts.insert(current)
            } catch {
                logger.warning("聊天未完成任务恢复失败", module: .general)
            }
        }
        let active = await repository.loadActiveThread()?.id
        guard epoch == generation else { return }
        if openThread == nil { openThread = active }
        await catchUp()
        guard epoch == generation else { return }
        await realtimeClient?.start { [weak self] hint in
            await self?.handle(hint, epoch: epoch)
        }
    }

    func stopRealtimeSync() async {
        generation &+= 1
        account = nil
        openThread = nil
        clearing.removeAll()
        startup?.cancel()
        startup = nil
        queued.values.forEach { $0.cancel() }
        queued.removeAll()
        failures.removeAll()
        let prior = scheduler
        scheduler = ChatSyncScheduler()
        await prior.cancelAll()
        await realtimeClient?.stop()
    }

    func foreground() async {
        guard account != nil else { return }
        await catchUp()
        await realtimeClient?.reconnect()
    }

    func syncNow() async throws { try await run(.outbox) }

    func refreshThreadListIncremental() async throws { try await run(.threadList) }

    func pullThreadMessagesIncrementalOnOpen(threadID: UUID) async throws {
        try Task.checkCancellation()
        guard account != nil else { throw CancellationError() }
        if let prior = openThread, prior != threadID {
            for route in [ChatSyncRoute.messages(prior), .history(prior)] {
                queued.removeValue(forKey: route)?.cancel()
                failures[route] = nil
            }
        }
        openThread = threadID
        try await run(.messages(threadID))
    }

    func hasOlderMessages(threadID: UUID) async -> Bool {
        await historyBoundary(threadID) != nil
    }

    func hasPendingHistoryGap(threadID: UUID) async -> Bool {
        guard let value = await historyBoundary(threadID) else { return false }
        return ChatHistoryGap.decode(value) != nil
    }

    private func historyBoundary(_ id: UUID) async -> String? {
        let epoch = generation
        guard account != nil, !clearing.contains(id) else { return nil }
        let value = await repository.loadChatHistoryBefore(threadID: id)
        guard generation == epoch, !clearing.contains(id) else { return nil }
        return value
    }

    func clearHistory(threadID: UUID) async throws {
        let epoch = generation
        guard let current = account, clearing.insert(threadID).inserted else { throw CancellationError() }
        defer {
            if generation == epoch {
                clearing.remove(threadID)
                // Reconcile hints that arrived while the clear was in flight.
                if openThread == threadID { schedule(.messages(threadID), delay: 100) }
            }
        }
        let cutoff = Date()
        let routes: [ChatSyncRoute] = [.messages(threadID), .history(threadID)]
        for route in routes {
            queued.removeValue(forKey: route)?.cancel()
            failures[route] = nil
        }
        await scheduler.cancel(routes)
        guard generation == epoch else { throw CancellationError() }
        // Even an apparently local thread can have its first upload in flight.
        // The server records the cutoff before acknowledging, including for a
        // thread that has not been created there yet.
        try await scheduler.run(.clear(threadID)) { [inbound] in
            try await inbound.clearHistory(threadID: threadID, accountID: current, cutoff: cutoff)
        }
        guard generation == epoch else { throw CancellationError() }
    }

    func pullOlderMessages(threadID: UUID) async throws -> Bool {
        let epoch = generation
        guard let before = await historyBoundary(threadID) else { return false }
        guard epoch == generation else { throw CancellationError() }
        queued.removeValue(forKey: .history(threadID))?.cancel()
        try await run(.history(threadID))
        let next = await repository.loadChatHistoryBefore(threadID: threadID)
        guard epoch == generation else { throw CancellationError() }
        return before != next
    }

    func localChange(_ event: ChatConversationChangeEvent) {
        guard account != nil else { return }
        switch event.kind {
        case .threadsChanged:
            guard let id = event.threadID else { return }
            schedule(.metadata(id), delay: 180)
            schedule(.outbox, delay: 80)
        case .messagesAppended:
            schedule(.outbox, delay: 40)
        case .messagesUpdated:
            if event.affectsThreadList { schedule(.outbox, delay: 100) }
        case .messagesMerged:
            break
        }
    }

    private func handle(_ hint: ChatSyncHint, epoch: UInt64) async {
        guard epoch == generation else { return }
        switch hint {
        case .ready:
            await catchUp()
        case .changed(let threads, let messages):
            schedule(.threadList, delay: 120)
            guard messages else { return }
            // A newly connected device can have years of history. Only touch
            // the visible conversation here. Others catch up on opening.
            if let openThread, threads.isEmpty || threads.contains(openThread) {
                schedule(.messages(openThread), delay: 65)
            }
        }
    }

    private func catchUp() async {
        for route in Array(failures.keys) { schedule(route, delay: 0, replace: true) }
        schedule(.threadList, delay: 0, replace: true)
        schedule(.outbox, delay: 0, replace: true)
        if let openThread { schedule(.messages(openThread), delay: 0, replace: true) }
        let epoch = generation
        let dirty = await repository.loadDirtyChatThreads()
        guard epoch == generation else { return }
        for thread in dirty { schedule(.metadata(thread.id), delay: 180) }
    }

    /// Throttle bursts without postponing a queued send on every token.
    private func schedule(_ route: ChatSyncRoute, delay: Int, replace: Bool = false) {
        if !replace, queued[route] != nil { return }
        queued[route]?.cancel()
        let epoch = generation
        queued[route] = Task {
            if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
            guard !Task.isCancelled, epoch == generation else { return }
            queued[route] = nil
            if case .history(let id) = route {
                // A manual scroll may already have closed the gap. A stale
                // timer must never fetch an extra page past that boundary.
                guard await hasPendingHistoryGap(threadID: id),
                      epoch == generation, openThread == id else { return }
            }
            // Detached UI observers do not own retries. run registers them.
            try? await run(route)
        }
    }

    private func run(_ route: ChatSyncRoute) async throws {
        guard let current = account else { throw CancellationError() }
        switch route {
        case .messages(let id), .history(let id):
            guard !clearing.contains(id) else { throw CancellationError() }
        default: break
        }
        let epoch = generation
        do {
            try await scheduler.run(route) { [inbound, outbound] in
                switch route {
                case .clear:
                    // Clears carry an explicit user-requested cutoff and are never retried by this loop.
                    throw CancellationError()
                case .outbox:
                    try await outbound.drain(accountID: current)
                case .metadata(let id):
                    try await outbound.pushThread(threadID: id, accountID: current)
                case .threadList:
                    try await inbound.pullThreads(accountID: current)
                case .history(let id):
                    try await inbound.pullOlderMessages(threadID: id, accountID: current)
                case .messages(let id):
                    try await inbound.pullMessages(threadID: id, accountID: current)
                }
            }
            guard generation == epoch else { throw CancellationError() }
            failures[route] = nil
            switch route {
            case .messages(let id), .history(let id):
                if let before = await repository.loadChatHistoryBefore(threadID: id),
                   ChatHistoryGap.decode(before) != nil,
                   await repository.loadThread(id: id)?.isDeleted == false,
                   epoch == generation, openThread == id, !clearing.contains(id) {
                    schedule(.history(id), delay: 60)
                }
            default: break
            }
        } catch {
            guard generation == epoch, !(error is CancellationError) else { throw CancellationError() }
            if let deletedID = ChatOutboxPipeline.detailID(error, message: "thread_deleted", field: "thread_id") {
                let deleted = ChatThread(id: deletedID, title: "", isDeleted: true, deletedAt: Date())
                try? await repository.commitRemoteThreads([deleted], cursor: nil, accountID: current)
                guard generation == epoch else { throw CancellationError() }
                schedule(.threadList, delay: 0, replace: true)
                schedule(.outbox, delay: 150)
                failures[route] = nil
                return
            }
            if case .messages(let id) = route, openThread != id || clearing.contains(id) {
                throw error
            }
            if case .history(let id) = route {
                let before = await repository.loadChatHistoryBefore(threadID: id)
                guard epoch == generation, openThread == id, let before, ChatHistoryGap.decode(before) != nil else {
                    throw error // Explicit scrolls only retry on demand.
                }
            }
            if queued[route] == nil {
                let count = min(6, (failures[route] ?? 0) + 1)
                failures[route] = count
                let delay = min(30_000, (1 << (count - 1)) * 1000) + Int.random(in: 0...500)
                schedule(route, delay: delay)
                let kind: String
                switch route {
                case .outbox: kind = "outbox"
                case .threadList: kind = "threads"
                case .messages: kind = "messages"
                case .metadata: kind = "metadata"
                case .history: kind = "history"
                case .clear: kind = "clear"
                }
                let cause: String
                switch error {
                case SparkNetworkError.httpError(let status, let backend, _):
                    cause = "HTTP \(status) code=\(backend?.code ?? 0)"
                case SparkNetworkError.invalidResponse: cause = "invalid response"
                case is DecodingError: cause = "decoding"
                default: cause = String(describing: type(of: error))
                }
                logger.warning("聊天同步暂未完成，已安排重试 route=\(kind) cause=\(cause)", module: .general)
            }
            throw error
        }
    }
}
