import Foundation
import UIKit

/// 编排聊天同步子系统：REST/WebSocket 同步引擎 + 附件落盘管线，供生命周期与用例统一入口。
actor ChatSyncSupervisor {
    private let syncEngine: ChatSyncEngine
    private let attachmentPipeline: ChatAttachmentPipeline
    private let commitListener: Task<Void, Never>
    private nonisolated(unsafe) var foregroundObserver: NSObjectProtocol?

    init(syncEngine: ChatSyncEngine, attachmentPipeline: ChatAttachmentPipeline, commits: ChatCommitFeed) {
        self.syncEngine = syncEngine
        self.attachmentPipeline = attachmentPipeline
        let stream = commits.subscribe()
        self.commitListener = Task {
            for await event in stream {
                guard !Task.isCancelled else { return }
                await syncEngine.localChange(event)
                if event.kind == .messagesMerged { await attachmentPipeline.schedule() }
            }
        }
        self.foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil
        ) { _ in
            Task {
                await syncEngine.foreground()
                await attachmentPipeline.schedule()
            }
        }
    }

    deinit {
        commitListener.cancel()
        if let foregroundObserver { NotificationCenter.default.removeObserver(foregroundObserver) }
    }

    func networkRecovered() async {
        await syncEngine.foreground()
        await attachmentPipeline.schedule()
    }

    func syncNow() async throws {
        try await syncEngine.syncNow()
    }

    func refreshThreadListIncremental() async throws {
        try await syncEngine.refreshThreadListIncremental()
    }

    func pullThreadMessagesIncrementalOnOpen(threadID: UUID) async throws {
        try await syncEngine.pullThreadMessagesIncrementalOnOpen(threadID: threadID)
    }

    func clearHistory(threadID: UUID) async throws {
        try await syncEngine.clearHistory(threadID: threadID)
    }

    func hasOlderMessages(threadID: UUID) async -> Bool {
        await syncEngine.hasOlderMessages(threadID: threadID)
    }

    func hasPendingHistoryGap(threadID: UUID) async -> Bool {
        await syncEngine.hasPendingHistoryGap(threadID: threadID)
    }

    func pullOlderMessages(threadID: UUID) async throws -> Bool {
        try await syncEngine.pullOlderMessages(threadID: threadID)
    }

    func startRealtimeSync(accountID: Int64? = nil) async {
        await syncEngine.startRealtimeSync(accountID: accountID)
    }

    func stopRealtimeSync() async {
        await attachmentPipeline.stop()
        await syncEngine.stopRealtimeSync()
    }

    /// 登录/会话引导后可选调用：不阻塞 UI 地消化积压图片任务。
    func kickAttachmentDrain() async {
        await attachmentPipeline.schedule()
    }
}
