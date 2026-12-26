// Exercise the production socket lifecycle with a controllable frame source.
import Foundation
import os

nonisolated struct Logger: Sendable {
    enum Module { case general }
    func warning(_ message: String, module: Module) {}
}
typealias ConsoleLogger = Logger

nonisolated enum AuthSessionInvalidation {
    static let count = OSAllocatedUnfairLock(initialState: 0)
    static func postIfNeeded(statusCode: Int, backendCode: Int?, message: String, source: String) {
        precondition(statusCode == 401)
        count.withLock { $0 += 1 }
    }
}
actor AuthTokenProvider {
    var offline = true
    func restore() { offline = false }
    func authorizationHeaderValue() throws -> String {
        guard !offline else { throw URLError(.notConnectedToInternet) }
        return "Bearer fixture"
    }
}
enum SparkWebSocketEvent: Sendable {
    case text(String)
    case disconnected(code: Int, reason: String)
}
actor SparkWebSocketClient {
    typealias EventHandler = @Sendable (SparkWebSocketEvent) async -> Void
    var callbacks: [EventHandler] = []
    func connect(request: URLRequest, eventHandler: @escaping EventHandler) {
        precondition(request.url?.absoluteString == "wss://localhost/ws/chat/sync/")
        precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
        callbacks.append(eventHandler)
    }
    func disconnect() {}
}
actor HintRecorder {
    var values: [ChatSyncHint] = []
    func append(_ value: ChatSyncHint) { values.append(value) }
}

@main struct ChatRealtimeTests {
    static func main() async throws {
        let auth = AuthTokenProvider(), socket = SparkWebSocketClient(), hints = HintRecorder()
        let client = ChatRealtimeSyncClient(socket: socket, tokenProvider: auth, baseURL: URL(string: "https://localhost")!)
        await client.start { await hints.append($0) }
        precondition(AuthSessionInvalidation.count.withLock { $0 } == 0)
        await auth.restore()
        await client.reconnect()
        let first = await socket.callbacks[0]
        await first(.text(#"{"type":"chat.sync.connected"}"#))
        await first(.text(#"{"type":"chat.sync.updated","msg":"ignore metadata"}"#))
        let received = await hints.values
        precondition(received == [.ready, .changed(threads: [], messages: true)])
        await first(.disconnected(code: 1006, reason: "network lost, trace 4401"))
        precondition(AuthSessionInvalidation.count.withLock { $0 } == 0)
        for _ in 0..<300 {
            if await socket.callbacks.count == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let count = await socket.callbacks.count
        precondition(count == 2)
        await first(.disconnected(code: 4401, reason: "stale socket"))
        precondition(AuthSessionInvalidation.count.withLock { $0 } == 0)
        let current = await socket.callbacks[1]
        await current(.text(#"{"type":"auth.session.invalidated","msg":"revoked"}"#))
        await current(.disconnected(code: 4401, reason: "duplicate"))
        precondition(AuthSessionInvalidation.count.withLock { $0 } == 1)
        print("PASS  offline token fetch, ordered hints, network disconnect + reconnect, stale frames, explicit session revocation")
    }
}
