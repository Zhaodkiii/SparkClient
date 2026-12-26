import CoreData
import Foundation

extension CoreDataChatStore {
    func applyRemoteHistoryClear(threadID: UUID, through: Date, accountID: Int64) async throws {
        let changed = try await kernel.write { context, owner in
            guard owner == accountID else { throw ChatStorageError.staleAccount }
            guard let thread = try Self.fetchThread(context: context, ownerAccountID: owner, threadID: threadID)
            else { throw ChatFeatureError.threadNotFound }
            return try Self.applyClear(thread, threadID: threadID, through: through, context: context, owner: owner)
        }
        if changed {
            await kernel.postChangeNotification(ChatConversationChangeEvent(
                threadID: threadID, kind: .messagesUpdated, affectedClientMessageIDs: [], affectsThreadList: true
            ))
        }
    }

    /// A cutoff only advances, including when local title edits take precedence
    /// over other remote thread fields. It commits together with the page cursor.
    nonisolated private static func applyClear(
        _ thread: NSManagedObject, threadID: UUID, through: Date, context: NSManagedObjectContext, owner: Int64
    ) throws -> Bool {
        if let previous = thread.value(forKey: "clearedThrough") as? Date, previous >= through {
            return false
        }

        let filter = NSCompoundPredicate(andPredicateWithSubpredicates: [
            Self.ownerPredicate(owner),
            NSPredicate(format: "threadID == %@ AND createdAt <= %@", threadID as CVarArg, through as NSDate)
        ])
        // Only fetch lightweight message rows. Save the marker, queue cleanup and page reset together.
        let messages = NSFetchRequest<NSManagedObject>(entityName: EntityName.message)
        messages.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            filter, NSPredicate(format: "isTombstone == NO OR pendingRemoval == YES")
        ])
        messages.fetchBatchSize = 256
        var cleared = Set<UUID>()
        for row in try context.fetch(messages) {
            row.setValue(true, forKey: "isTombstone")
            row.setValue(false, forKey: "pendingRemoval")
            row.setValue(ChatDeliveryState.sent.rawValue, forKey: "deliveryState")
            if let id = row.value(forKey: "clientMessageID") as? UUID { cleared.insert(id) }
        }

        let changes = NSFetchRequest<NSManagedObject>(entityName: EntityName.messageBlock)
        changes.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            Self.ownerPredicate(owner),
            NSPredicate(format: "threadID == %@ AND isPendingSync == YES", threadID as CVarArg)
        ])
        for row in try context.fetch(changes) {
            if let id = row.value(forKey: "clientMessageID") as? UUID, cleared.contains(id) {
                row.setValue(false, forKey: "isPendingSync")
            }
        }
        let jobs = NSFetchRequest<NSManagedObject>(entityName: EntityName.downloadJob)
        jobs.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            Self.ownerPredicate(owner), NSPredicate(format: "threadID == %@", threadID as CVarArg)
        ])
        for job in try context.fetch(jobs) {
            if let id = job.value(forKey: "clientMessageID") as? UUID, cleared.contains(id) {
                context.delete(job)
            }
        }

        thread.setValue(through, forKey: "clearedThrough")
        try Self.refreshIndex(thread, context: context, owner: owner)
        let key = "chat.history.before." + threadID.uuidString.lowercased()
        try Self.setCursor(ChatSyncCursor(value: ""), key: key, context: context, owner: owner)
        return true
    }

    func commitRemoteMessages(
        _ messages: [ChatMessage], threadID: UUID, cursor: ChatSyncCursor?, accountID: Int64,
        history: ChatHistoryBoundary? = nil
    ) async throws {
        if messages.contains(where: { $0.threadID != threadID }) {
            throw ChatStorageError.mismatchedThread
        }
        let change: ChatConversationChangeEvent? = try await kernel.write { context, owner in
            guard owner == accountID else { throw ChatStorageError.staleAccount }
            let historyKey = "chat.history.before." + threadID.uuidString.lowercased()
            if let expected = history?.expectedBefore {
                let saved = try Self.cursorRow(key: historyKey, context: context, owner: owner)
                guard saved?.value(forKey: "value") as? String == expected else { return nil }
            }
            var changed: [UUID] = []
            if !messages.isEmpty {
                let thread: NSManagedObject
                if let existing = try Self.fetchThread(context: context, ownerAccountID: owner, threadID: threadID) {
                    guard existing.value(forKey: "isSoftDeleted") as? Bool != true else { return nil }
                    thread = existing
                } else {
                    thread = NSEntityDescription.insertNewObject(forEntityName: EntityName.thread, into: context)
                    thread.setValue(threadID, forKey: "id")
                    thread.setValue(owner, forKey: Field.ownerAccountID)
                    thread.setValue(PromptLocalizer().newThreadTitle(), forKey: "title")
                    thread.setValue(AIScenario.chat.rawValue, forKey: "scenario")
                    thread.setValue(messages.map(\.createdAt).min() ?? Date(), forKey: "createdAt")
                    thread.setValue(messages.map(\.createdAt).max() ?? Date(), forKey: "updatedAt")
                    thread.setValue(false, forKey: "isActive")
                    thread.setValue(false, forKey: "isSoftDeleted")
                }

                let clearedThrough = thread.value(forKey: "clearedThrough") as? Date
                for message in messages {
                    if let clearedThrough, message.createdAt <= clearedThrough { continue }
                    let existing = try Self.fetchMessage(
                        context: context, ownerAccountID: owner, clientMessageID: message.clientMessageID,
                        serverMessageID: message.serverMessageID
                    )
                    var candidate = message
                    if let existing {
                        guard let local = try Self.toMessage(object: existing, context: context,
                            ownerAccountID: owner, decoder: self.decoder, logger: self.logger),
                            local.threadID == threadID, local.clientMessageID == message.clientMessageID else {
                            throw ChatStorageError.mismatchedThread
                        }
                        if local.isTombstone { continue }
                        if !message.isTombstone {
                            if local.deliveryState == .pending || local.deliveryState == .sending {
                                let known = Set(local.blocks.map(\.id))
                                let additions = message.blocks.filter { !known.contains($0.id) }
                                for block in additions {
                                    _ = try Self.upsertBlockRowIfNewer(context: context, ownerAccountID: owner,
                                        clientMessageID: local.clientMessageID, threadID: threadID, block: block)
                                }
                                if !additions.isEmpty { changed.append(local.clientMessageID) }
                                continue
                            }
                            if ChatMergeEngine().shouldSkipApplyingRemote(local: local, remote: message) { continue }
                        }
                        candidate = message.replacingBlocks(Self.mergeBlocksPreservingLocalHealthResources(
                            local: local.blocks, remote: message.blocks
                        ))
                    }
                    let object = existing ?? NSEntityDescription.insertNewObject(forEntityName: EntityName.message, into: context)
                    try Self.fillMessage(object: object, message: candidate, context: context,
                                         ownerAccountID: owner, logger: self.logger)
                    if !message.isTombstone {
                        try Self.insertImageDownloadJobsIfNeeded(context: context, ownerAccountID: owner,
                            threadID: threadID, message: message, encoder: self.encoder)
                    }
                    changed.append(message.clientMessageID)
                }
                if !changed.isEmpty {
                    try Self.refreshIndex(thread, context: context, owner: owner)
                    if let newest = messages.map(\.createdAt).max(),
                       newest > (thread.value(forKey: "updatedAt") as? Date ?? .distantPast) {
                        thread.setValue(newest, forKey: "updatedAt")
                    }
                }
            }
            if let cursor {
                let key = CursorKey.threadMessageSync(threadID)
                try Self.setCursor(cursor, key: key, context: context, owner: owner)
            }
            if let history {
                try Self.setCursor(ChatSyncCursor(value: history.before ?? ""), key: historyKey, context: context, owner: owner)
            }
            let reload = history?.reloadWindow == true
            guard reload || !changed.isEmpty else { return nil }
            return ChatConversationChangeEvent(threadID: threadID, kind: .messagesMerged,
                affectedClientMessageIDs: reload ? [] : changed, affectsThreadList: true)
        }
        if let change { await kernel.postChangeNotification(change) }
    }

    func historyAnchor(threadID: UUID, through: Date, excluding: [UUID]) async -> ChatHistoryAnchor? {
        try? await kernel.read { context, owner in
            guard let owner else { return nil }
            let request = NSFetchRequest<NSDictionary>(entityName: EntityName.message)
            request.resultType = .dictionaryResultType
            request.propertiesToFetch = ["clientMessageID", "createdAt"]
            request.fetchLimit = 1
            var filters = [
                Self.ownerPredicate(owner),
                NSPredicate(format: "threadID == %@ AND isTombstone == NO", threadID as CVarArg),
                NSPredicate(format: "serverUpdatedAt != nil AND createdAt <= %@", through as NSDate)
            ]
            if !excluding.isEmpty { filters.append(NSPredicate(format: "NOT (clientMessageID IN %@)", excluding)) }
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: filters)
            request.sortDescriptors = [
                NSSortDescriptor(key: "createdAt", ascending: false),
                NSSortDescriptor(key: "clientMessageID", ascending: false)
            ]
            guard let row = try context.fetch(request).first,
                  let id = row["clientMessageID"] as? UUID, let date = row["createdAt"] as? Date else { return nil }
            return ChatHistoryAnchor(id: id, date: date)
        }
    }

    func loadChatHistoryBefore(threadID: UUID) async -> String? {
        let key = "chat.history.before." + threadID.uuidString.lowercased()
        guard let cursor = await loadSyncCursor(key: key), !cursor.value.isEmpty else { return nil }
        return cursor.value
    }

    func commitRemoteThreads(_ threads: [ChatThread], cursor: ChatSyncCursor?, accountID: Int64) async throws {
        let cleared: [UUID] = try await kernel.write { context, owner in
            guard owner == accountID else { throw ChatStorageError.staleAccount }
            var removedHistory: [UUID] = []
            for thread in threads {
                let existing = try Self.fetchThread(context: context, ownerAccountID: accountID, threadID: thread.id)
                if let existing {
                    if let cutoff = thread.clearedThrough,
                       try Self.applyClear(existing, threadID: thread.id, through: cutoff, context: context, owner: owner) {
                        removedHistory.append(thread.id)
                    }
                    // A stale page is never an explicit undelete command.
                    if existing.value(forKey: "isSoftDeleted") as? Bool == true { continue }
                    if !thread.isDeleted, existing.value(forKey: "metadataModifiedAt") != nil { continue }
                    if !thread.isDeleted {
                        if let sequence = existing.value(forKey: "syncSequence") as? Int64 {
                            guard let received = thread.syncSequence, received > sequence else { continue }
                        } else if thread.syncSequence == nil, let saved = existing.value(forKey: "serverUpdatedAt") as? Date,
                                  let received = thread.serverUpdatedAt, saved > received { continue }
                    }
                }
                let object = existing ?? NSEntityDescription.insertNewObject(forEntityName: EntityName.thread, into: context)

                object.setValue(thread.id, forKey: "id")
                object.setValue(accountID, forKey: Field.ownerAccountID)
                object.setValue(thread.memberID.map { Int64($0) }, forKey: "memberID")
                object.setValue(thread.title, forKey: "title")
                object.setValue(thread.scenario.rawValue, forKey: "scenario")
                object.setValue(thread.isDeleted, forKey: "isSoftDeleted")
                object.setValue(thread.deletedAt, forKey: "deletedAt")
                if existing == nil {
                    object.setValue(thread.clearedThrough, forKey: "clearedThrough")
                    object.setValue(false, forKey: "containsUserMessage")
                    object.setValue(thread.createdAt, forKey: "createdAt")
                }
                object.setValue(thread.updatedAt, forKey: "updatedAt")
                object.setValue(thread.serverUpdatedAt, forKey: "serverUpdatedAt")
                if let seq = thread.syncSequence { object.setValue(seq, forKey: "syncSequence") }
                object.setValue(thread.imageDeliveryModeRaw, forKey: "imageDeliveryModeRaw")
                object.setValue(thread.currentModelName, forKey: "currentModelName")
                object.setValue(thread.temperature, forKey: "temperature")
                object.setValue(thread.topP, forKey: "topP")
                object.setValue(thread.maxTokens, forKey: "maxTokens")
                object.setValue(thread.maxMessages, forKey: "maxMessages")
                object.setValue(thread.rolePrompt, forKey: "rolePrompt")
                object.setValue(thread.iconName, forKey: "iconName")
                object.setValue(thread.iconColorName, forKey: "iconColorName")
                object.setValue(thread.isPinned, forKey: "isPinned")
                object.setValue(thread.pinnedAt, forKey: "pinnedAt")

                if thread.isDeleted {
                    object.setValue(false, forKey: "isActive")
                }
            }
            if let cursor {
                try Self.setCursor(cursor, key: CursorKey.threadSync, context: context, owner: owner)
            }
            return removedHistory
        }
        for id in cleared {
            await kernel.postChangeNotification(ChatConversationChangeEvent(
                threadID: id, kind: .messagesMerged, affectedClientMessageIDs: [], affectsThreadList: false
            ))
        }
        if !threads.isEmpty { await kernel.postChangeNotification(.genericThreadsChanged) }
    }

    func loadThreadSyncCursor() async -> ChatSyncCursor? {
        await loadSyncCursor(key: CursorKey.threadSync)
    }

    func loadMessageSyncCursor(for threadID: UUID) async -> ChatSyncCursor? {
        await loadSyncCursor(key: CursorKey.threadMessageSync(threadID))
    }

    private func loadSyncCursor(key: String) async -> ChatSyncCursor? {
        try? await kernel.read { context, accountID in
            guard let accountID else { return nil }
            guard
                let object = try Self.cursorRow(key: key, context: context, owner: accountID),
                let value = object.value(forKey: "value") as? String,
                let updatedAt = object.value(forKey: "updatedAt") as? Date
            else {
                return nil
            }
            return ChatSyncCursor(value: value, updatedAt: updatedAt)
        }
    }

    private nonisolated static func cursorRow(key: String, context: NSManagedObjectContext, owner: Int64) throws -> NSManagedObject? {
        let request = NSFetchRequest<NSManagedObject>(entityName: EntityName.cursor)
        request.fetchLimit = 1
        request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            ownerPredicate(owner), NSPredicate(format: "key == %@", key)
        ])
        return try context.fetch(request).first
    }

    nonisolated static func setCursor(_ cursor: ChatSyncCursor, key: String, context: NSManagedObjectContext, owner: Int64) throws {
        let object = try cursorRow(key: key, context: context, owner: owner)
            ?? NSEntityDescription.insertNewObject(forEntityName: EntityName.cursor, into: context)
        object.setValue(owner, forKey: Field.ownerAccountID)
        object.setValue(key, forKey: "key")
        object.setValue(cursor.value, forKey: "value")
        object.setValue(cursor.updatedAt, forKey: "updatedAt")
    }
}
