import Foundation
import Combine

/// Only the row displaying this reply subscribes to its partial text.
@MainActor
final class ChatLiveRow: ObservableObject {
    static let idle = ChatLiveRow()
    @Published var message: ChatMessage?
}

/// Generation lifetime belongs to a conversation, not a view or navigation selection.
@MainActor
final class ChatGeneration {
    let threadID: UUID
    let guideID: String?
    let id = UUID()
    let userID = UUID()
    let live = ChatLiveRow()
    let token = AIRuntimeCancellationToken()
    var task: Task<Void, Never>?
    var cancelInteraction: (() -> Void)?
    var userPersisted = false
    var replacingFailureID: UUID?

    init(_ threadID: UUID, guideID: String? = nil) {
        self.threadID = threadID
        self.guideID = guideID
    }

    func cancel() {
        token.cancel()
        task?.cancel()
        cancelInteraction?()
    }
}

typealias ChatLiveSink = @MainActor @Sendable ([ChatMessageBlock]) -> Void

nonisolated enum ChatRunScope {
    @TaskLocal static var sink: ChatLiveSink?
    @TaskLocal static var id: UUID?
}
