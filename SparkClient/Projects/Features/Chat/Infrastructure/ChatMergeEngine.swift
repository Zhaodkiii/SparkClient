import Foundation

/// All inbound snapshots share the server's transaction sequence. A receipt
/// can have the same sequence as the snapshot but omit other devices' changes,
/// so equality still reconciles blocks. Tombstones are handled by the store.
nonisolated struct ChatMergeEngine: Sendable {
    func shouldSkipApplyingRemote(local: ChatMessage, remote: ChatMessage) -> Bool {
        guard let saved = local.syncSequence else {
            if remote.syncSequence == nil, let previous = local.serverUpdatedAt, let next = remote.serverUpdatedAt {
                return previous > next
            }
            return false
        }
        guard let incoming = remote.syncSequence else { return true }
        return incoming < saved
    }
}
