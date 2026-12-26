import Foundation

enum SparkWebSocketEvent: Sendable {
    case text(String)
    case disconnected(code: Int, reason: String)
}

actor SparkWebSocketClient {
    typealias EventHandler = @Sendable (SparkWebSocketEvent) async -> Void

    private let session: URLSession
    private var task: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var eventHandler: EventHandler?

    init(session: URLSession = .shared) {
        self.session = session
    }

    func connect(request: URLRequest, eventHandler: @escaping EventHandler) {
        disconnect()

        self.eventHandler = eventHandler
        let socketTask = session.webSocketTask(with: request)
        self.task = socketTask

        socketTask.resume()
        startReceiveLoop(task: socketTask)
        startPingLoop(task: socketTask)
    }

    func disconnect() {
        receiveTask?.cancel()
        pingTask?.cancel()
        receiveTask = nil
        pingTask = nil
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        eventHandler = nil
    }

    private func startReceiveLoop(task: URLSessionWebSocketTask) {
        receiveTask = Task {
            while Task.isCancelled == false {
                do {
                    let message = try await task.receive()
                    guard self.task === task else { return }
                    switch message {
                    case .string(let text):
                        await eventHandler?(.text(text))
                    case .data(let data):
                        if let text = String(data: data, encoding: .utf8) {
                            await eventHandler?(.text(text))
                        }
                    @unknown default:
                        break
                    }
                } catch {
                    await fail(task, error: error)
                    return
                }
            }
        }
    }

    private func startPingLoop(task: URLSessionWebSocketTask) {
        pingTask = Task {
            while Task.isCancelled == false {
                do {
                    try await Task.sleep(nanoseconds: 15_000_000_000)
                    guard self.task === task else { return }
                    let deadline = Task {
                        try? await Task.sleep(for: .seconds(12))
                        guard !Task.isCancelled else { return }
                        await fail(task, error: URLError(.timedOut))
                    }
                    defer { deadline.cancel() }
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                        task.sendPing { error in
                            if let error { continuation.resume(throwing: error) }
                            else { continuation.resume() }
                        }
                    }
                } catch {
                    await fail(task, error: error)
                    return
                }
            }
        }
    }

    private func fail(_ failed: URLSessionWebSocketTask, error: Error) async {
        // A cancelled receive/ping can finish after a new socket has opened.
        guard task === failed else { return }
        let code = failed.closeCode.rawValue
        let handler = eventHandler
        disconnect()
        await handler?(.disconnected(code: code, reason: error.localizedDescription))
    }
}
