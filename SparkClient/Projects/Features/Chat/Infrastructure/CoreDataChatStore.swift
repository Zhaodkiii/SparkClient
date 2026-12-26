import CoreData
import Foundation

actor CoreDataChatStore: ChatReplicaStore {
    nonisolated enum EntityName {
        static let thread = "ChatThreadEntity"
        static let message = "ChatMessageEntity"
        static let messageBlock = "ChatMessageBlockEntity"
        static let messageUsageEvent = "ChatMessageUsageEventEntity"
        static let messageUsageSummary = "ChatMessageUsageSummaryEntity"
        static let cursor = "ChatSyncCursorEntity"
        static let downloadJob = "ChatAttachmentDownloadEntity"
    }

    nonisolated enum Field {
        static let ownerAccountID = "ownerAccountID"
    }

    nonisolated enum CursorKey {
        static let threadSync = "chat.thread.cursor"
        static let threadMessageSyncPrefix = "chat.thread.message.cursor."
        static let pendingThreadDeletePrefix = "chat.thread.delete."

        nonisolated static func pendingThreadDelete(_ threadID: UUID) -> String {
            pendingThreadDeletePrefix + threadID.uuidString.lowercased()
        }

        nonisolated static func threadMessageSync(_ threadID: UUID) -> String {
            threadMessageSyncPrefix + threadID.uuidString.lowercased()
        }
    }

    let startedAt = Date()
    let kernel: ChatDatabaseKernel
    let snapshotStore: SessionSnapshotStore
    let encoder = JSONEncoder.default
    let decoder = JSONDecoder.default
    let logger: Logger

    init(
        coreDataStack: CoreDataStack,
        snapshotStore: SessionSnapshotStore = SessionSnapshotStore(),
        logger: Logger = ConsoleLogger(),
        commits: ChatCommitFeed = ChatCommitFeed()
    ) {
        self.snapshotStore = snapshotStore
        self.kernel = ChatDatabaseKernel(coreDataStack: coreDataStack, snapshotStore: snapshotStore, commits: commits)
        self.logger = logger
    }

    nonisolated static func fetchThread(
        context: NSManagedObjectContext,
        ownerAccountID: Int64,
        threadID: UUID
    ) throws -> NSManagedObject? {
        let request = NSFetchRequest<NSManagedObject>(entityName: EntityName.thread)
        request.fetchLimit = 1
        request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            ownerPredicate(ownerAccountID),
            NSPredicate(format: "id == %@", threadID as CVarArg),
        ])
        return try context.fetch(request).first
    }

    nonisolated static func fetchMessage(
        context: NSManagedObjectContext,
        ownerAccountID: Int64,
        clientMessageID: UUID,
        serverMessageID: String?
    ) throws -> NSManagedObject? {
        let request = NSFetchRequest<NSManagedObject>(entityName: EntityName.message)
        request.fetchLimit = 1

        if let serverMessageID, serverMessageID.isEmpty == false {
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                ownerPredicate(ownerAccountID),
                NSCompoundPredicate(orPredicateWithSubpredicates: [
                    NSPredicate(format: "clientMessageID == %@", clientMessageID as CVarArg),
                    NSPredicate(format: "serverMessageID == %@", serverMessageID),
                ]),
            ])
        } else {
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                ownerPredicate(ownerAccountID),
                NSPredicate(format: "clientMessageID == %@", clientMessageID as CVarArg),
            ])
        }

        return try context.fetch(request).first
    }

    nonisolated static func ownerPredicate(_ accountID: Int64) -> NSPredicate {
        NSPredicate(format: "\(Field.ownerAccountID) == %lld", accountID)
    }

    func currentChatAccountID() async -> Int64? {
        await snapshotStore.load()?.accountID
    }
}
