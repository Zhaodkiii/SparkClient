import Foundation

actor ChatRealtimeSyncClient {
    typealias SyncHintHandler = @Sendable (ChatSyncHint) async -> Void

    private let socket: SparkWebSocketClient
    private let tokenProvider: AuthTokenProvider
    private let baseURL: URL
    private let logger: Logger

    private var isRunning = false
    private var reconnectAttempt = 0
    private var connectionID = UUID()
    private var handshakeTimer: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var hintHandler: SyncHintHandler?

    init(
        socket: SparkWebSocketClient = SparkWebSocketClient(),
        tokenProvider: AuthTokenProvider,
        baseURL: URL,
        logger: Logger = ConsoleLogger()
    ) {
        self.socket = socket
        self.tokenProvider = tokenProvider
        self.baseURL = baseURL
        self.logger = logger
    }

    func start(onSyncHint: @escaping SyncHintHandler) async {
        hintHandler = onSyncHint
        guard isRunning == false else { return }
        isRunning = true
        reconnectAttempt = 0
        await connectIfNeeded()
    }

    func stop() async {
        isRunning = false
        connectionID = UUID()
        handshakeTimer?.cancel()
        hintHandler = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectAttempt = 0
        await socket.disconnect()
    }

    func reconnect() async {
        guard isRunning else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
        await connectIfNeeded()
    }

    private func connectIfNeeded() async {
        guard isRunning else { return }
        handshakeTimer?.cancel()
        let id = UUID()
        connectionID = id

        do {
            var request = try await makeRequest()
            guard isRunning, connectionID == id else { return }
            request.timeoutInterval = 20
            handshakeTimer = Task {
                try? await Task.sleep(for: .seconds(20))
                guard !Task.isCancelled, connectionID == id else { return }
                await socket.disconnect()
                guard connectionID == id else { return }
                scheduleReconnect()
            }
            await socket.connect(request: request) { [weak self] event in
                await self?.handle(event: event, id: id)
            }
        } catch {
            guard isRunning, connectionID == id else { return }
            logger.warning("chat realtime connect failed: \(error.localizedDescription)", module: .general)
            // Token refresh owns authentication errors. A local transport
            // exception alone is never evidence that a session was revoked.
            scheduleReconnect()
        }
    }

    private func makeRequest() async throws -> URLRequest {
        let auth = try await tokenProvider.authorizationHeaderValue()
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw URLError(.badURL)
        }

        components.scheme = (components.scheme == "https") ? "wss" : "ws"
        components.path = "/ws/chat/sync/"

        guard let url = components.url else {
            throw URLError(.badURL)
        }

        var request = URLRequest(url: url)
        request.setValue(auth, forHTTPHeaderField: "Authorization")
        return request
    }

    private func handle(event: SparkWebSocketEvent, id: UUID) async {
        guard isRunning, id == connectionID else { return }

        switch event {
        case .text(let text):
            guard let data = text.data(using: .utf8) else { return }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            guard let type = json["type"] as? String else { return }

            if type == "auth.session.invalidated" {
                let message = (json["msg"] as? String) ?? type
                postAuthSessionInvalidation(message: message, source: "ChatRealtimeSyncClient.text")
                await stop()
                return
            }

            guard let hint = ChatSyncHint(json: json) else { return }
            if hint == .ready {
                handshakeTimer?.cancel()
                handshakeTimer = nil
                reconnectAttempt = 0
            }
            await hintHandler?(hint)

        case .disconnected(let code, let reason):
            handshakeTimer?.cancel()
            logger.warning("chat realtime disconnected: \(reason)", module: .general)
            if code == 4401 {
                postAuthSessionInvalidation(message: "websocket_auth_close_4401", source: "ChatRealtimeSyncClient.disconnected")
                await stop()
                return
            }
            scheduleReconnect()
        }
    }

    private func scheduleReconnect() {
        guard reconnectTask == nil else { return }
        guard isRunning else { return }

        let attempt = reconnectAttempt
        reconnectAttempt = min(5, reconnectAttempt + 1)
        let delaySeconds = min(30, max(1, Int(pow(2.0, Double(attempt)))))

        reconnectTask = Task {
            try? await Task.sleep(for: .milliseconds(delaySeconds * 1000 + Int.random(in: 0...450)))
            guard !Task.isCancelled else { return }
            // REST may still be reachable through a proxy that blocks WebSocket.
            // Reuse the backed-off reconnect timer instead of polling while healthy.
            if attempt >= 3 {
                await hintHandler?(.changed(threads: [], messages: true))
                guard !Task.isCancelled, isRunning else { return }
            }
            reconnectTask = nil
            await connectIfNeeded()
        }
    }

    private func postAuthSessionInvalidation(message: String, source: String) {
        AuthSessionInvalidation.postIfNeeded(
            statusCode: 401,
            backendCode: nil,
            message: message,
            source: source
        )
    }
}
