import Foundation
import os

nonisolated enum ChatConversationChangeKind: String, Sendable {
    case threadsChanged
    case messagesAppended
    case messagesUpdated
    case messagesMerged
}

nonisolated struct ChatConversationChangeEvent: Sendable {
    let threadID: UUID?
    let kind: ChatConversationChangeKind
    let affectedClientMessageIDs: [UUID]
    let affectsThreadList: Bool

    static let genericThreadsChanged = ChatConversationChangeEvent(
        threadID: nil,
        kind: .threadsChanged,
        affectedClientMessageIDs: [],
        affectsThreadList: true
    )
}

/// Created once per repository, with synchronous registration before the
/// first read. Each consumer drains its own ordered stream of commit hints.
/// Message bodies and account credentials never cross this boundary.
nonisolated final class ChatCommitFeed: Sendable {
    typealias Stream = AsyncStream<ChatConversationChangeEvent>
    private let listeners = OSAllocatedUnfairLock(initialState: [UUID: Stream.Continuation]())

    func subscribe() -> Stream {
        let id = UUID()
        let (stream, sink) = Stream.makeStream()
        sink.onTermination = { [weak self] _ in
            self?.listeners.withLock { $0[id] = nil }
        }
        listeners.withLock { $0[id] = sink }
        return stream
    }

    func publish(_ event: ChatConversationChangeEvent) {
        let sinks = listeners.withLock { Array($0.values) }
        for sink in sinks { sink.yield(event) }
    }

    deinit {
        for sink in listeners.withLock({ Array($0.values) }) { sink.finish() }
    }
}
