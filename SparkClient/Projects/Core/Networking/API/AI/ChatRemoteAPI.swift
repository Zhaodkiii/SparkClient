import Foundation

nonisolated struct ChatRemoteMessageDTO: Codable, Sendable {
    let threadId: UUID
    let role: String
    let blocks: [ChatMessageBlock]
    let clientMessageId: UUID
    let serverMessageId: String?
    let deliveryState: String
    let createdAt: Date
    let serverUpdatedAt: Date?
    let tombstone: Bool
    let threadCurrentModelName: String?
    let threadTemperature: Double?
    let threadTopP: Double?
    let threadMaxTokens: Int?
    let threadMaxMessages: Int?
    let threadRolePrompt: String?
    let threadSystemPrompt: String?
    let modelName: String?
    var syncSeq: Int64?
}

nonisolated struct ChatRemoteMessageBlockUpdateDTO: Codable, Sendable {
    let threadId: UUID
    let clientMessageId: UUID
    let block: ChatMessageBlock
}

nonisolated struct ChatPushAcceptedMessageDTO: Codable, Sendable {
    let clientMessageId: UUID
    let serverMessageId: String?
    let serverUpdatedAt: Date
    var syncSeq: Int64?
    var syncSequence: Int64? { syncSeq }
}

nonisolated struct ChatPushAcceptedBlockUpdateDTO: Codable, Sendable {
    let clientMessageId: UUID
    let blockId: UUID
    let serverUpdatedAt: Date
    var syncSeq: Int64?
    var syncSequence: Int64? { syncSeq }
}

nonisolated struct ChatPushAckResponse: Codable, Sendable {
    let acceptedMessages: [ChatPushAcceptedMessageDTO]
    let acceptedBlockUpdates: [ChatPushAcceptedBlockUpdateDTO]
}

nonisolated struct ChatRemotePullResult: Decodable, Sendable {
    let cursor: String?
    let messages: [ChatRemoteMessageDTO]
    let hasMore: Bool
    let historySupported: Bool?
    let before: String?
}

nonisolated struct ChatRemoteThreadDTO: Codable, Sendable {
    let threadId: UUID
    let title: String
    let scenario: String
    let patientId: UUID?
    let memberId: Int?
    let isDeleted: Bool
    let deletedAt: Date?
    let clearedThrough: Date?
    let updatedAt: Date
    let serverUpdatedAt: Date
    let imageDeliveryMode: String?
    let iconName: String?
    let iconColorName: String?
    let isPinned: Bool?
    let pinnedAt: Date?
    let currentModelName: String?
    let temperature: Double?
    let topP: Double?
    let maxTokens: Int?
    let maxMessages: Int?
    let rolePrompt: String?
    let systemPrompt: String?
    var syncSeq: Int64?

    nonisolated var threadID: UUID { threadId }
    nonisolated var patientID: UUID? { patientId }
    nonisolated var memberID: Int? { memberId }
    nonisolated var imageDeliveryModeRaw: String? { imageDeliveryMode }

    nonisolated init(
        threadID: UUID,
        title: String,
        scenario: String,
        patientID: UUID?,
        memberID: Int?,
        isDeleted: Bool,
        deletedAt: Date?,
        updatedAt: Date,
        serverUpdatedAt: Date,
        imageDeliveryModeRaw: String?,
        iconName: String? = nil,
        iconColorName: String? = nil,
        isPinned: Bool? = nil,
        pinnedAt: Date? = nil,
        currentModelName: String?,
        temperature: Double?,
        topP: Double?,
        maxTokens: Int?,
        maxMessages: Int?,
        rolePrompt: String?,
        systemPrompt: String? = nil
    ) {
        self.threadId = threadID
        self.title = title
        self.scenario = scenario
        self.patientId = patientID
        self.memberId = memberID
        self.isDeleted = isDeleted
        self.deletedAt = deletedAt
        self.clearedThrough = nil
        self.updatedAt = updatedAt
        self.serverUpdatedAt = serverUpdatedAt
        self.imageDeliveryMode = imageDeliveryModeRaw
        self.iconName = iconName
        self.iconColorName = iconColorName
        self.isPinned = isPinned
        self.pinnedAt = pinnedAt
        self.currentModelName = currentModelName
        self.temperature = temperature
        self.topP = topP
        self.maxTokens = maxTokens
        self.maxMessages = maxMessages
        self.rolePrompt = systemPrompt ?? rolePrompt
        self.systemPrompt = systemPrompt
    }
}

nonisolated struct ChatRemoteThreadPullResult: Decodable, Sendable {
    let cursor: String?
    let threads: [ChatRemoteThreadDTO]
    let hasMore: Bool
}

struct SparkChatRemoteAPI {
    let configuration: SparkBackendConfiguration

    init(configuration: SparkBackendConfiguration) {
        self.configuration = configuration
    }

    func push(messages: [ChatRemoteMessageDTO]) async throws -> ChatPushAckResponse {
        try await post("push", ChatPushRequest(messages: messages))
    }

    func pushBlockUpdates(_ updates: [ChatRemoteMessageBlockUpdateDTO]) async throws -> ChatPushAckResponse {
        try await post("push", ChatBlockPushRequest(blockUpdates: updates))
    }

    func pushThreads(_ threads: [ChatRemoteThreadDTO]) async throws -> [ChatRemoteThreadDTO] {
        let result: ChatThreadBatch = try await post("thread-push", ChatThreadBatch(threads: threads))
        return result.threads
    }

    func deleteThreads(threadIDs: [UUID]) async throws -> [UUID] {
        let result: ChatThreadDeletion = try await post("thread-delete", ChatThreadDeletion(threadIds: threadIDs))
        return result.threadIds
    }

    func clearHistory(threadID: UUID, through: Date) async throws -> Date {
        let result: ChatClearHistory = try await post("clear", ChatClearHistory(threadId: threadID, through: through))
        guard result.threadId == threadID else { throw SparkNetworkError.invalidResponse }
        return result.through
    }

    func pull(threadID: UUID, window: ChatPullWindow) async throws -> ChatRemotePullResult {
        let query: [URLQueryItem] = [
            .init(name: "thread_id", value: threadID.uuidString),
            .init(name: "compact", value: "1"),
            .init(name: "limit", value: String(window.limit)),
            window.parameter
        ]
        return try await request("pull", query: query, scope: threadID.uuidString)
    }

    func pullThreads(cursor: String?) async throws -> ChatRemoteThreadPullResult {
        var query = [URLQueryItem(name: "limit", value: "100")]
        if let cursor { query.append(.init(name: "cursor", value: cursor)) }
        return try await request("thread-pull", query: query)
    }

    private func post<Input: Encodable & Sendable, Output: Decodable & Sendable>(
        _ route: String, _ value: Input
    ) async throws -> Output {
        try await request(route, body: ChatWireCodec.encode(value))
    }

    private func request<Output: Decodable & Sendable>(
        _ route: String, query: [URLQueryItem] = [], scope: String = "", body: Data? = nil
    ) async throws -> Output {
        try Task.checkCancellation()
        let request = SparkNetworkRequest(
            method: body == nil ? .get : .post,
            path: "/api/v1/ai/chat/sync/\(route)/",
            queryItems: [URLQueryItem(name: "v", value: "3")] + query,
            body: body.map { .raw($0, contentType: "application/json") } ?? .none,
            strategy: NetworkStrategy(
                requiresAuth: true, allowETag: false, serialKey: "chat.sync.\(route).\(scope)",
                retryConfig: .default, isIdempotent: true, queuePriority: body == nil ? .normal : .high
            )
        )
        let operation = ChatNetworkOperation(name: "Chat.Sync.\(route)", apiName: "ChatRemoteAPI", request: request)
        let response = try await configuration.execute(operation)
        return try await ChatWireCodec.decode(Output.self, from: response)
    }
}

private nonisolated struct ChatPushRequest: Encodable, Sendable {
    let messages: [ChatRemoteMessageDTO]
}

private nonisolated struct ChatBlockPushRequest: Encodable, Sendable {
    let blockUpdates: [ChatRemoteMessageBlockUpdateDTO]
}

private nonisolated struct ChatThreadBatch: Codable, Sendable {
    let threads: [ChatRemoteThreadDTO]
}

private nonisolated struct ChatThreadDeletion: Codable, Sendable {
    let threadIds: [UUID]
}

private nonisolated struct ChatClearHistory: Codable, Sendable {
    let threadId: UUID
    let through: Date
}

// ChatSyncScheduler already coalesces work within one authenticated session.
// The app-wide GET callback cache keys by URL only, so it cannot be shared here.
private struct ChatNetworkOperation: SparkNetworkOperation {
    let name: String
    let apiName: String
    let request: SparkNetworkRequest
    var callbackCacheKey: String? { nil }
}

/// Decoding histories can involve thousands of nested content blocks. Keep that
/// work off the UI actor and avoid a second JSON parse just for response logging.
private nonisolated enum ChatWireCodec {
    private nonisolated struct Envelope<Value: Decodable & Sendable>: Decodable {
        let code: Int
        let data: Value?
    }

    @concurrent static func encode<T: Encodable & Sendable>(_ value: T) async throws -> Data {
        try Task.checkCancellation()
        let body = try JSONEncoder.chatRemote.encode(value)
        try Task.checkCancellation()
        return body
    }

    @concurrent static func decode<T: Decodable & Sendable>(_ type: T.Type, from response: SparkNetworkResponse) async throws -> T {
        try Task.checkCancellation()
        let wrapped = try JSONDecoder.chatRemote.decode(Envelope<T>.self, from: response.data)
        if wrapped.code == 0, let data = wrapped.data { return data }
        // Preserve shared business error mapping and auth invalidation.
        return try await APIResponseDecoder.decodeWrappedData(type, from: response, decoder: JSONDecoder.chatRemote)
    }
}
