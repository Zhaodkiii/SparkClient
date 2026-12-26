import Foundation

/// Only the server's delta cursor can advance a replica. Older history
/// and a new replica's first page use mutually exclusive query types.
nonisolated enum ChatPullWindow: Equatable, Sendable {
    case latest
    case incremental(String)
    case history(String)

    var parameter: URLQueryItem {
        switch self {
        case .latest: .init(name: "latest", value: "1")
        case .incremental(let cursor): .init(name: "cursor", value: cursor)
        case .history(let before): .init(name: "before", value: before)
        }
    }

    var limit: Int {
        switch self {
        case .incremental: 200
        case .latest, .history: 40
        }
    }

    static func resume(_ saved: ChatSyncCursor?) -> String? {
        guard let token = saved?.value else { return nil }
        // Only resume a legacy checkpoint obtained from a validated page.
        // Historical timestamp cursors left by older apps are not trusted.
        if token.hasPrefix("compat:v2:"), token.count > 10 { return String(token.dropFirst(7)) }
        guard token.hasPrefix("v3:"), token.count > 3 else { return nil }
        return token
    }
}

/// The server owns the cursor. Never derive it from a push ACK, the local clock
/// or the newest row. Each page and its opaque cursor commit together.
struct ChatInboundPipeline: Sendable {
    let repository: any ChatReplicaStore
    let remoteAPI: SparkChatRemoteAPI

    func pullThreads(accountID: Int64) async throws {
        var cursor = ChatPullWindow.resume(await repository.loadThreadSyncCursor())
        let allowLegacy = cursor?.hasPrefix("v3:") != true
        var canRebuild = cursor != nil
        while true {
            try await checkAccount(accountID)
            let page: ChatRemoteThreadPullResult
            do {
                page = try await remoteAPI.pullThreads(cursor: cursor)
            } catch SparkNetworkError.httpError(400, let backend, _) where canRebuild && backend?.code == 40034 {
                // The server rejected a stored checkpoint. Keep it on disk until
                // the replacement page commits and permit only one rebuild.
                cursor = nil
                canRebuild = false
                continue
            }
            try Task.checkCancellation()
            let threads = page.threads.compactMap(ChatSyncEngineDTOMapper.toDomainThread)
            let legacy = allowLegacy && page.cursor?.hasPrefix("v2:") == true
            if allowLegacy, page.cursor == nil, page.threads.isEmpty, !page.hasMore { return }
            guard threads.count == page.threads.count,
                  threads.allSatisfy({ ($0.syncSequence == nil) == legacy }) else {
                throw SparkNetworkError.invalidResponse
            }
            let progress = try Self.next(previous: cursor, value: page.cursor, mustAdvance: page.hasMore || !page.threads.isEmpty, legacy: legacy)
            if !threads.isEmpty || progress != nil {
                try await repository.commitRemoteThreads(threads, cursor: progress, accountID: accountID)
            }
            guard page.hasMore else { return }
            cursor = page.cursor
            await Task.yield()
        }
    }

    func pullMessages(threadID: UUID, accountID: Int64) async throws {
        if await repository.loadThread(id: threadID)?.isDeleted == true { return }
        var cursor = ChatPullWindow.resume(await repository.loadMessageSyncCursor(for: threadID))
        let allowLegacy = cursor?.hasPrefix("v3:") != true
        var canRebuild = cursor != nil
        while true {
            try await checkAccount(accountID)
            let page: ChatRemotePullResult
            do {
                page = try await remoteAPI.pull(
                    threadID: threadID, window: cursor.map(ChatPullWindow.incremental) ?? .latest
                )
            } catch SparkNetworkError.httpError(400, let backend, _) where canRebuild && backend?.code == 40034 {
                cursor = nil
                canRebuild = false
                continue
            } catch SparkNetworkError.httpError(404, let backend, _)
                where backend?.code == 40401 || backend?.msg == "thread_not_found" {
                // A local thread can be opened before its first upload.
                return
            }
            try Task.checkCancellation()
            let legacy = allowLegacy && page.cursor?.hasPrefix("v2:") == true && page.historySupported != true
            if allowLegacy, page.cursor == nil, page.messages.isEmpty, !page.hasMore, page.historySupported != true { return }
            let messages = try Self.validatedMessages(page, threadID: threadID, legacy: legacy)
            // Migrate timestamp cursors once through a bounded latest page. The
            // forward sequence and older boundary are committed with its rows.
            let progress = try Self.next(previous: cursor, value: page.cursor, mustAdvance: page.hasMore || !messages.isEmpty, legacy: legacy)
            if cursor == nil && !legacy {
                var before = try Self.historyBoundary(page, previous: nil)
                var reloadWindow = false
                if let token = before, let first = messages.first {
                    // A cold install has no anchor. On migration, bridge the gap to
                    // the nearest older confirmed row, even across a restart.
                    if let anchor = await repository.historyAnchor(
                        threadID: threadID, through: first.createdAt, excluding: messages.map(\.clientMessageID)
                    ) {
                        before = try ChatHistoryGap(token: token, target: anchor.id, date: anchor.date).encoded()
                        reloadWindow = true
                    }
                }
                try await repository.commitRemoteMessages(
                    messages, threadID: threadID, cursor: progress, accountID: accountID,
                    history: ChatHistoryBoundary(before: before, reloadWindow: reloadWindow)
                )
                return
            }
            if !messages.isEmpty || progress != nil {
                try await repository.commitRemoteMessages(messages, threadID: threadID, cursor: progress, accountID: accountID, history: nil)
            }
            guard page.hasMore else { return }
            cursor = page.cursor
            await Task.yield()
        }
    }

    func pullOlderMessages(threadID: UUID, accountID: Int64) async throws {
        guard let before = await repository.loadChatHistoryBefore(threadID: threadID),
              await repository.loadThread(id: threadID)?.isDeleted == false else { return }
        try await checkAccount(accountID)
        let gap = ChatHistoryGap.decode(before)
        let token = gap?.token ?? before
        let page = try await remoteAPI.pull(threadID: threadID, window: .history(token))
        try await checkAccount(accountID)
        var next = try Self.historyBoundary(page, previous: token)
        let messages = try Self.validatedMessages(page, threadID: threadID)
        if let newToken = next, var pending = gap,
           !messages.contains(where: { $0.clientMessageID == pending.target || $0.createdAt < pending.date }) {
            pending.token = newToken
            next = try pending.encoded()
        }
        try await repository.commitRemoteMessages(
            messages, threadID: threadID, cursor: nil, accountID: accountID,
            history: ChatHistoryBoundary(before: next, expectedBefore: before)
        )
    }

    func clearHistory(threadID: UUID, accountID: Int64, cutoff: Date) async throws {
        try await checkAccount(accountID)
        let through = try await remoteAPI.clearHistory(threadID: threadID, through: cutoff)
        try await checkAccount(accountID)
        try await repository.applyRemoteHistoryClear(threadID: threadID, through: through, accountID: accountID)
    }

    private static func validatedMessages(_ page: ChatRemotePullResult, threadID: UUID, legacy: Bool = false) throws -> [ChatMessage] {
        let messages = page.messages.compactMap(ChatSyncEngineDTOMapper.toDomain)
        guard messages.count == page.messages.count,
              messages.allSatisfy({ $0.threadID == threadID && ($0.syncSequence == nil) == legacy }) else {
            throw SparkNetworkError.invalidResponse
        }
        return messages
    }

    private static func historyBoundary(_ page: ChatRemotePullResult, previous: String?) throws -> String? {
        guard page.historySupported == true else { throw SparkNetworkError.invalidResponse }
        guard page.hasMore else { return nil }
        guard let token = page.before, !token.isEmpty, token != previous else { throw SparkNetworkError.invalidResponse }
        return token
    }

    private func checkAccount(_ expected: Int64) async throws {
        guard await repository.currentChatAccountID() == expected else { throw CancellationError() }
        try Task.checkCancellation()
    }

    private static func next(previous: String?, value: String?, mustAdvance: Bool, legacy: Bool = false) throws -> ChatSyncCursor? {
        guard let value, value.hasPrefix(legacy ? "v2:" : "v3:"), value.count > 3 else {
            throw SparkNetworkError.invalidResponse
        }
        if previous == value {
            if mustAdvance { throw SparkNetworkError.invalidResponse }
            return nil
        }
        return ChatSyncCursor(value: legacy ? "compat:" + value : value)
    }
}

/// Persist only the unfinished gap, alongside the server-issued history token.
nonisolated struct ChatHistoryGap: Codable, Sendable {
    var token: String
    let target: UUID
    let date: Date

    func encoded() throws -> String {
        String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
    }

    static func decode(_ value: String) -> Self? {
        guard value.hasPrefix("{") else { return nil }
        return try? JSONDecoder().decode(Self.self, from: Data(value.utf8))
    }
}
