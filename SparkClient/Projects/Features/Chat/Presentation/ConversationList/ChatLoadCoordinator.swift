import Foundation

/// Coalesce IDs, never replace a pending update with a later notification.
/// One drain per selected conversation, including while a read is suspended.
@MainActor
final class ChatLoadCoordinator {
    private var thread: UUID?
    private var pending: Set<UUID> = []
    private var reload = false
    private var worker: Task<Void, Never>?

    func schedule(threadID: UUID, ids: [UUID], operation: @escaping (Set<UUID>?) async -> Void) {
        if thread != threadID { cancel() }
        thread = threadID
        if ids.isEmpty { reload = true }
        if !reload { pending.formUnion(ids) }
        guard worker == nil else { return }
        worker = Task { [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(32))
                guard !Task.isCancelled else { return }
                let batch = self.reload ? nil : self.pending
                self.reload = false
                self.pending.removeAll(keepingCapacity: true)
                await operation(batch)
                guard !Task.isCancelled else { return }
                if self.pending.isEmpty && !self.reload {
                    self.worker = nil
                    return
                }
            }
        }
    }

    func cancel() {
        worker?.cancel()
        worker = nil
        thread = nil
        reload = false
        pending.removeAll()
    }
}
