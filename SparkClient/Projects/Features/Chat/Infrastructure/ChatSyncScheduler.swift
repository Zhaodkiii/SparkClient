import Foundation

/// Uploads, list refreshes and per-conversation pulls must never satisfy one another.
nonisolated enum ChatSyncRoute: Hashable, Sendable {
    case outbox
    case threadList
    case messages(UUID)
    case metadata(UUID)
    case history(UUID)
    case clear(UUID)
}

/// At most one in-flight operation per route. Another request while it is running
/// guarantees a trailing pass, including when it arrives during the last page.
actor ChatSyncScheduler {
    private var tasks: [ChatSyncRoute: Task<Void, Error>] = [:]
    private var dirty: Set<ChatSyncRoute> = []
    private var generation: UInt64 = 0

    func cancel(_ routes: [ChatSyncRoute]) async {
        let prior = routes.compactMap { tasks[$0] }
        for task in prior { task.cancel() }
        for task in prior { _ = await task.result }
    }

    func cancelAll() {
        generation &+= 1
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
        dirty.removeAll()
    }

    func run(_ route: ChatSyncRoute, operation: @escaping @Sendable () async throws -> Void) async throws {
        try Task.checkCancellation()
        if let existing = tasks[route] {
            // Several requests for the same scroll boundary consume just one page.
            switch route {
            case .history, .clear: break
            default: dirty.insert(route)
            }
            try await existing.value
            return
        }
        let epoch = generation
        let task = Task<Void, Error> {
            defer {
                if epoch == generation {
                    tasks[route] = nil
                    dirty.remove(route)
                }
            }
            repeat {
                try Task.checkCancellation()
                try await operation()
            } while dirty.remove(route) != nil
        }
        tasks[route] = task
        try await task.value
    }
}

/// Notifications describe *what* is stale. Their timestamps are not read cursors.
nonisolated enum ChatSyncHint: Equatable, Sendable {
    case ready
    case changed(threads: Set<UUID>, messages: Bool)

    init?(json: [String: Any]) {
        switch json["type"] as? String {
        case "chat.sync.connected":
            self = .ready
        case "chat.sync.updated":
            var ids = Set((json["thread_ids"] as? [String] ?? []).compactMap(UUID.init(uuidString:)))
            if let value = json["thread_id"] as? String, let id = UUID(uuidString: value) {
                ids.insert(id)
            }
            let kind = json["change"] as? String
            self = .changed(threads: ids, messages: kind != "threads" && kind != "deleted")
        default:
            return nil
        }
    }
}
