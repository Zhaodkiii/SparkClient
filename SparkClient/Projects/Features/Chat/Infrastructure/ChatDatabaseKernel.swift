import CoreData
import Foundation

/// Account-scoped Core Data reads and serialized write transactions.
actor ChatDatabaseKernel {
    private let stack: CoreDataStack
    private let snapshotStore: SessionSnapshotStore
    private let commits: ChatCommitFeed

    init(
        coreDataStack: CoreDataStack,
        snapshotStore: SessionSnapshotStore = SessionSnapshotStore(),
        commits: ChatCommitFeed = ChatCommitFeed()
    ) {
        self.stack = coreDataStack
        self.snapshotStore = snapshotStore
        self.commits = commits
    }

    // Actor isolation alone does not serialize independent Core Data contexts across awaits.
    // Hand the write lease directly to the next writer, including on rollback.
    private var writing = false
    private var writers: [CheckedContinuation<Void, Never>] = []

    private func acquireWriter() async {
        if !writing {
            writing = true
            return
        }
        await withCheckedContinuation { writers.append($0) }
    }

    private func releaseWriter() {
        if writers.isEmpty {
            writing = false
        } else {
            writers.removeFirst().resume()
        }
    }

    private func currentAccountID() async -> Int64? {
        await snapshotStore.load()?.accountID
    }

    /// 只读路径；未登录时 `accountID` 为 `nil`，由闭包自行返回空结果。
    func read<T: Sendable>(
        _ work: @Sendable @escaping (NSManagedObjectContext, Int64?) throws -> T
    ) async throws -> T {
        let accountID = await currentAccountID()
        let result = try await stack.performBackgroundTask { context in
            try work(context, accountID)
        }
        guard accountID == (await currentAccountID()) else { throw ChatStorageError.staleAccount }
        return result
    }

    func write<T: Sendable>(
        _ work: @Sendable @escaping (NSManagedObjectContext, Int64) throws -> T
    ) async throws -> T {
        guard let accountID = await currentAccountID() else {
            throw ChatDatabaseKernelError.notAuthenticated
        }
        await acquireWriter()
        defer { releaseWriter() }
        guard accountID == (await currentAccountID()) else { throw ChatStorageError.staleAccount }
        let value = try await stack.performBackgroundTask { context in
            try work(context, accountID)
        }
        guard accountID == (await currentAccountID()) else { throw ChatStorageError.staleAccount }
        return value
    }

    func postChangeNotification(_ event: ChatConversationChangeEvent? = nil) {
        commits.publish(event ?? .genericThreadsChanged)
    }
}

enum ChatDatabaseKernelError: Error {
    case notAuthenticated
}
