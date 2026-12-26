import Foundation

enum ChatSwiftUIConversationLayoutConstants {
    static let bottomAnchorID = UUID(uuidString: "00000000-0000-0000-0000-0000000000F2")!
}

/// Layout changes are tracked separately from token delivery. The live reply
/// publishes directly to its row, so text is never joined or hashed here.
struct ChatSwiftUIConversationFrame: Equatable, Sendable {
    let hasMessages: Bool
    let scrollToBottomRequestGeneration: UInt64
    let generation: UInt64
}
