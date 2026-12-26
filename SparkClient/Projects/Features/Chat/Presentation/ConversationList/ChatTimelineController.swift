import Foundation

nonisolated protocol ChatHistorySyncing: Sendable {
    func pullThreadMessagesIncrementalOnOpen(threadID: UUID) async throws
    func hasOlderMessages(threadID: UUID) async -> Bool
    func hasPendingHistoryGap(threadID: UUID) async -> Bool
    func pullOlderMessages(threadID: UUID) async throws -> Bool
}

extension ChatSyncSupervisor: ChatHistorySyncing {}

/// Local reads and remote catch-up share a lifetime scoped to a navigation entry.
@MainActor
final class ChatTimelineController {
    private let state: ChatStateStore
    private let repository: any ChatMessageStoring
    private let sync: any ChatHistorySyncing
    private let notifications: any NotificationClient
    private let updates = ChatLoadCoordinator()
    private var observer: Task<Void, Never>?
    private var catchUp: Task<Void, Never>?
    private var generation = UUID()
    private var loading: UUID?
    private var opened: (thread: UUID, session: UUID)?

    init(state: ChatStateStore, repository: any ChatMessageStoring, sync: any ChatHistorySyncing,
         commits: ChatCommitFeed, notifications: any NotificationClient) {
        self.state = state
        self.repository = repository
        self.sync = sync
        self.notifications = notifications
        let stream = commits.subscribe()
        observer = Task { [weak self] in
            for await change in stream where change.kind != .threadsChanged {
                self?.receive(change)
            }
        }
    }

    deinit {
        observer?.cancel()
        catchUp?.cancel()
    }

    func reset() {
        opened = nil
        generation = UUID()
        loading = nil
        catchUp?.cancel()
        updates.cancel()
    }

    private func current(_ thread: UUID, _ token: UUID) -> Bool {
        !Task.isCancelled && generation == token && state.selectedThreadID == thread
    }

    func open(_ thread: UUID, session: UUID) async {
        guard state.selectedThreadID == thread, !Task.isCancelled else { return }
        if opened?.thread == thread && opened?.session == session { return }
        reset()
        let token = generation
        state.timeline.open(thread, generating: Set(state.runs.keys))
        await readLatest(thread, token: token, scroll: true)
        guard current(thread, token) else { return }
        opened = (thread, session)
        catchUp = Task { [weak self] in await self?.refresh(thread, automatic: true) }
    }

    func refresh(_ thread: UUID, automatic: Bool = false) async {
        let token = generation
        guard current(thread, token) else { return }
        do {
            try await sync.pullThreadMessagesIncrementalOnOpen(threadID: thread)
            if await sync.hasOlderMessages(threadID: thread), current(thread, token) {
                state.timeline.mutate(thread) { $0.hasEarlier = true }
            }
        } catch {
            if !automatic && current(thread, token) && !(error is CancellationError) {
                notifications.error(error.localizedDescription, title: nil, source: "chat.refresh")
            }
        }
    }

    private func readLatest(_ thread: UUID, token: UUID, scroll: Bool) async {
        let count = ChatMessageWindow.initialNewestLimit
        var rows: [ChatMessage]
        var revision: UInt64
        repeat {
            revision = state.timeline[thread].revision
            rows = await repository.loadMessages(threadID: thread, limit: count + 1)
            guard current(thread, token), loading == nil else { return }
        } while revision != state.timeline[thread].revision
        state.setMessages(Array(rows.suffix(count)), for: thread, hasMore: rows.count > count)
        state.timeline.mutate(thread) { $0.loading = false }
        if scroll { state.requestScrollToBottom(for: thread) }
        if await sync.hasOlderMessages(threadID: thread), current(thread, token) {
            state.timeline.mutate(thread) { $0.hasEarlier = true }
        }
    }

    func didClear(_ thread: UUID) async {
        guard state.selectedThreadID == thread else {
            state.timeline.remove(thread)
            return
        }
        await jumpToLatest(thread)
    }

    func jumpToLatest(_ thread: UUID) async {
        guard state.selectedThreadID == thread else { return }
        generation = UUID()
        loading = nil
        updates.cancel()
        await readLatest(thread, token: generation, scroll: true)
    }

    func prepareToSend(_ thread: UUID) {
        state.timeline.setReviewing(thread, false)
        guard state.timeline[thread].hasLater || loading != nil else { return }
        generation = UUID()
        let token = generation
        loading = nil
        updates.cancel()
        state.timeline.mutate(thread) {
            $0.loading = false
            if $0.hasLater { $0.replace([], earlier: true) }
        }
        Task { [weak self] in await self?.readLatest(thread, token: token, scroll: true) }
    }

    private func receive(_ change: ChatConversationChangeEvent) {
        guard let thread = change.threadID, state.selectedThreadID == thread else { return }
        let token = generation
        updates.schedule(threadID: thread, ids: change.affectedClientMessageIDs) { [weak self] ids in
            guard let self, self.current(thread, token) else { return }
            guard let ids, ids.count <= ChatMessageWindow.capacity else {
                await self.reloadViewport(thread, token: token)
                return
            }
            let rows = await self.repository.loadMessages(clientMessageIDs: Array(ids))
            guard self.current(thread, token) else { return }
            let removed = ids.subtracting(rows.map(\.clientMessageID))
            self.state.integrate(rows, threadID: thread, removed: removed)
            let window = self.state.timeline[thread]
            if window.rows.isEmpty && (window.hasEarlier || window.hasLater) {
                await self.readLatest(thread, token: token, scroll: false)
            }
        }
    }

    /// Keep the reader's first row when a full invalidation or a large
    /// background backfill arrives. Limit decoding even for a huge backlog.
    private func reloadViewport(_ thread: UUID, token: UUID) async {
        let old = state.timeline[thread]
        guard state.timeline.isReviewing(thread), let first = old.rows.first else {
            await readLatest(thread, token: token, scroll: false)
            return
        }
        let count = ChatMessageWindow.capacity
        let anchor = await repository.loadMessages(clientMessageIDs: [first.clientMessageID])
        let next = await repository.loadMessages(threadID: thread, limit: count + 1,
            after: first.createdAt, afterClientMessageID: first.clientMessageID)
        guard current(thread, token) else { return }
        guard state.timeline[thread].rows.first?.clientMessageID == first.clientMessageID,
              state.timeline.isReviewing(thread) else { return }
        let result = anchor + next
        if result.isEmpty {
            await readLatest(thread, token: token, scroll: false)
        } else {
            let prior = await repository.loadMessages(threadID: thread, limit: 1, before: result[0].createdAt,
                beforeClientMessageID: result[0].clientMessageID)
            let remote = await sync.hasOlderMessages(threadID: thread)
            guard current(thread, token), state.timeline[thread].revision == old.revision else { return }
            state.setMessages(Array(result.prefix(count)), for: thread, hasMore: remote || !prior.isEmpty,
                              hasLater: result.count > count)
        }
    }

    func page(_ thread: UUID, direction: ChatMessageWindow.Direction) async {
        let token = generation
        let window = state.timeline[thread]
        guard current(thread, token), loading == nil,
              direction == .earlier ? window.hasEarlier : window.hasLater else { return }
        loading = thread
        state.timeline.setReviewing(thread, true)
        state.timeline.mutate(thread) { $0.loading = true }
        defer {
            if generation == token {
                loading = nil
                state.timeline.mutate(thread) { $0.loading = false }
            }
        }
        let count = ChatMessageWindow.pageSize
        switch direction {
        case .earlier:
            let first = window.rows.first
            func local() async -> [ChatMessage] {
                await repository.loadMessages(threadID: thread, limit: count + 1,
                    before: first?.createdAt, beforeClientMessageID: first?.clientMessageID)
            }
            var rows = await local()
            let gap = await sync.hasPendingHistoryGap(threadID: thread)
            if (rows.isEmpty || gap) && current(thread, token) {
                do {
                    if try await sync.pullOlderMessages(threadID: thread) { rows = await local() }
                } catch {
                    guard rows.isEmpty else {
                        if current(thread, token) {
                            state.mergePage(Array(rows.suffix(count)), for: thread, direction: direction, more: true)
                        }
                        return
                    }
                    if current(thread, token) && !(error is CancellationError) {
                        notifications.error(error.localizedDescription, title: nil, source: "chat.history")
                    }
                    return
                }
            }
            let remote = await sync.hasOlderMessages(threadID: thread)
            guard current(thread, token) else { return }
            state.mergePage(Array(rows.suffix(count)), for: thread, direction: direction, more: remote || rows.count > count)
        case .later:
            guard let last = window.rows.last else { return }
            let rows = await repository.loadMessages(threadID: thread, limit: count + 1,
                after: last.createdAt, afterClientMessageID: last.clientMessageID)
            guard current(thread, token) else { return }
            state.mergePage(Array(rows.prefix(count)), for: thread, direction: direction, more: rows.count > count)
        }
    }
}
