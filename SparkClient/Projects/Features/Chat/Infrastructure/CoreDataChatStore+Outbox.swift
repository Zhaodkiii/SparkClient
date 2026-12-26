import CoreData
import Foundation

extension CoreDataChatStore {
    func loadDirtyChatThreads() async -> [ChatThread] {
        (try? await kernel.read { context, accountID in
            guard let accountID else { return [] }
            let request = NSFetchRequest<NSManagedObject>(entityName: EntityName.thread)
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                Self.ownerPredicate(accountID), NSPredicate(format: "isSoftDeleted == NO AND metadataModifiedAt != nil")
            ])
            return try context.fetch(request).compactMap(Self.toThread)
        }) ?? []
    }

    func acknowledgeThreadUpload(_ sent: ChatThread, remote: ChatThread, accountID: Int64) async throws {
        guard sent.id == remote.id else { throw ChatStorageError.invalidReceipt }
        try await kernel.write { context, owner in
            guard owner == accountID else { throw ChatStorageError.staleAccount }
            guard let row = try Self.fetchThread(context: context, ownerAccountID: owner, threadID: sent.id),
                  row.value(forKey: "isSoftDeleted") as? Bool != true else { return }
            if let modified = row.value(forKey: "metadataModifiedAt") as? Date, modified > sent.updatedAt { return }
            Self.recordSequence(remote.syncSequence, on: row)
            if let serverDate = remote.serverUpdatedAt { Self.recordServerDate(serverDate, on: row) }
            row.setValue(nil, forKey: "metadataModifiedAt")
        }
    }

    /// A receipt describes a specific outbound snapshot, never a download position.
    /// Match just the accepted IDs; an edit made while the request was in flight stays dirty.
    func acknowledgeUploads(
        messages: [ChatMessage], blocks: [ChatPendingMessageBlock],
        ack: ChatPushAckResponse, accountID: Int64
    ) async throws {
        let sent = Dictionary(messages.map { ($0.clientMessageID, $0) }, uniquingKeysWith: { _, last in last })
        let edits = Dictionary(blocks.map { ($0.block.id, $0) }, uniquingKeysWith: { _, last in last })
        let changes = try await kernel.write { context, owner in
            guard owner == accountID else { throw ChatStorageError.staleAccount }
            var changed: [UUID: [UUID]] = [:]
            for meta in ack.acceptedMessages {
                let id = meta.clientMessageId
                guard let original = sent[id] else { throw ChatStorageError.invalidReceipt }
                guard let message = try Self.fetchMessage(context: context, ownerAccountID: owner,
                    clientMessageID: id, serverMessageID: nil),
                    message.value(forKey: "threadID") as? UUID == original.threadID,
                    message.value(forKey: "isTombstone") as? Bool == original.isTombstone else { continue }
                if original.isTombstone { message.setValue(false, forKey: "pendingRemoval") }
                if let serverID = meta.serverMessageId, !serverID.isEmpty {
                    message.setValue(serverID, forKey: "serverMessageID")
                }
                Self.recordSequence(meta.syncSequence, on: message)
                Self.recordServerDate(meta.serverUpdatedAt, on: message)
                let versions = Dictionary(original.blocks.map { ($0.id, $0.revision) },
                                          uniquingKeysWith: max)
                for row in try Self.fetchBlockRows(context: context, ownerAccountID: owner, clientMessageID: id) {
                    guard let blockID = row.value(forKey: "id") as? UUID,
                          let version = row.value(forKey: "revision") as? Int64 else { continue }
                    if versions[blockID] == version {
                        row.setValue(false, forKey: "isPendingSync")
                    }
                }
                if message.value(forKey: "deliveryState") as? String == ChatDeliveryState.pending.rawValue {
                    message.setValue(ChatDeliveryState.sent.rawValue, forKey: "deliveryState")
                    changed[original.threadID, default: []].append(id)
                }
            }

            for meta in ack.acceptedBlockUpdates {
                guard let original = edits[meta.blockId], original.clientMessageID == meta.clientMessageId else {
                    throw ChatStorageError.invalidReceipt
                }
                guard let row = try Self.fetchBlockRow(context: context, ownerAccountID: owner, blockID: meta.blockId),
                      row.value(forKey: "clientMessageID") as? UUID == meta.clientMessageId,
                      row.value(forKey: "threadID") as? UUID == original.threadID,
                      row.value(forKey: "revision") as? Int64 == original.block.revision else { continue }
                row.setValue(false, forKey: "isPendingSync")
                if let parent = try Self.fetchMessage(context: context, ownerAccountID: owner,
                    clientMessageID: meta.clientMessageId, serverMessageID: nil) {
                    Self.recordSequence(meta.syncSequence, on: parent)
                    Self.recordServerDate(meta.serverUpdatedAt, on: parent)
                }
            }
            return changed
        }
        for (id, ids) in changes {
            await kernel.postChangeNotification(ChatConversationChangeEvent(
                threadID: id, kind: .messagesUpdated, affectedClientMessageIDs: ids, affectsThreadList: false
            ))
        }
    }

    private nonisolated static func recordSequence(_ sequence: Int64?, on object: NSManagedObject) {
        if let sequence, sequence > (object.value(forKey: "syncSequence") as? Int64 ?? -1) {
            object.setValue(sequence, forKey: "syncSequence")
        }
    }

    private nonisolated static func recordServerDate(_ date: Date, on object: NSManagedObject) {
        if let previous = object.value(forKey: "serverUpdatedAt") as? Date, previous > date { return }
        object.setValue(date, forKey: "serverUpdatedAt")
    }

    /// Recover transport state from previous processes. Never auto-run a model or a tool.
    func recoverInterruptedChatOperations(accountID: Int64) async throws {
        let changes = try await kernel.write { context, owner in
            guard owner == accountID else { throw ChatStorageError.staleAccount }
            let request = NSFetchRequest<NSManagedObject>(entityName: EntityName.message)
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                Self.ownerPredicate(owner), try Self.visibleThreadFilter(context, owner: owner),
                NSPredicate(format: "isTombstone == NO AND deliveryState == %@ AND createdAt < %@",
                            ChatDeliveryState.sending.rawValue, self.startedAt as NSDate)
            ])
            let jobs = NSFetchRequest<NSManagedObject>(entityName: EntityName.downloadJob)
            jobs.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                Self.ownerPredicate(owner), NSPredicate(format: "stateRaw == %@", ChatAttachmentDownloadJobRecord.State.processing.rawValue)
            ])
            for job in try context.fetch(jobs) {
                job.setValue(ChatAttachmentDownloadJobRecord.State.pending.rawValue, forKey: "stateRaw")
            }
            var changed: [UUID: [UUID]] = [:]
            for message in try context.fetch(request) {
                guard let id = message.value(forKey: "clientMessageID") as? UUID,
                      let threadID = message.value(forKey: "threadID") as? UUID else { continue }
                let assistant = message.value(forKey: "role") as? String == ChatMessageRole.assistant.rawValue
                let next: ChatDeliveryState = assistant ? .failed : .pending
                message.setValue(next.rawValue, forKey: "deliveryState")
                if assistant {
                    // Keep partial text visible and make the interrupted turn retryable.
                    let card = ChatMessageBlock(kind: .assistantStatusCard, assistantStatusCard:
                        ChatAssistantStatusCardPayload(type: .interrupted, message: L10n.text("chat.generation.interrupted")))
                    _ = try Self.upsertBlockRowIfNewer(context: context, ownerAccountID: owner,
                        clientMessageID: id, threadID: threadID, block: card)
                }
                changed[threadID, default: []].append(id)
            }
            return changed
        }
        for (id, ids) in changes {
            await kernel.postChangeNotification(ChatConversationChangeEvent(
                threadID: id, kind: .messagesUpdated, affectedClientMessageIDs: ids, affectsThreadList: true
            ))
        }
    }

    /// Queries use the same tombstone exclusion, including after an account change or cold start.
    nonisolated static func visibleThreadFilter(_ context: NSManagedObjectContext, owner: Int64) throws -> NSPredicate {
        let request = NSFetchRequest<NSDictionary>(entityName: EntityName.thread)
        request.resultType = .dictionaryResultType
        request.propertiesToFetch = ["id"]
        request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            ownerPredicate(owner), NSPredicate(format: "isSoftDeleted == YES")
        ])
        let ids = try context.fetch(request).compactMap { $0["id"] as? UUID }
        return ids.isEmpty ? NSPredicate(value: true) : NSPredicate(format: "NOT (threadID IN %@)", ids)
    }

    func loadOutboxMessages(limit: Int) async -> [ChatMessage] {
        (try? await kernel.read { context, accountID in
            guard let accountID else { return [] }
            let request = NSFetchRequest<NSManagedObject>(entityName: EntityName.message)
            request.fetchLimit = max(1, limit)
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                Self.ownerPredicate(accountID),
                try Self.visibleThreadFilter(context, owner: accountID),
                NSPredicate(format: "isTombstone == NO OR pendingRemoval == YES"),
                NSPredicate(format: "deliveryState == %@", ChatDeliveryState.pending.rawValue),
            ])
            request.sortDescriptors = [NSSortDescriptor(key: "createdAt", ascending: true)]
            return try Self.readMessages(
                context.fetch(request), context: context, owner: accountID,
                decoder: self.decoder, logger: self.logger
            )
        }) ?? []
    }

    func loadPendingMessageBlocks(limit: Int) async -> [ChatPendingMessageBlock] {
        (try? await kernel.read { context, accountID in
            guard let accountID else { return [] }
            let request = NSFetchRequest<NSManagedObject>(entityName: EntityName.messageBlock)
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                Self.ownerPredicate(accountID),
                try Self.visibleThreadFilter(context, owner: accountID),
                NSPredicate(format: "isPendingSync == YES"),
            ])
            request.sortDescriptors = [
                NSSortDescriptor(key: "updatedAt", ascending: true),
                NSSortDescriptor(key: "id", ascending: true),
            ]
            guard limit > 0 else { return [] }
            // Unacknowledged parents may occupy an entire batch. Continue scanning
            // without materializing every unsent payload or fetching one parent per row.
            request.fetchLimit = min(400, max(64, limit))
            var pendingBlocks: [ChatPendingMessageBlock] = []
            while pendingBlocks.count < limit {
                let rows = try context.fetch(request)
                guard !rows.isEmpty else { break }
                let ids = Set(rows.compactMap { $0.value(forKey: "clientMessageID") as? UUID })
                let parents = NSFetchRequest<NSManagedObject>(entityName: EntityName.message)
                parents.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                    Self.ownerPredicate(accountID), NSPredicate(format: "clientMessageID IN %@", Array(ids)),
                    NSPredicate(format: "isTombstone == NO AND deliveryState IN %@",
                                [ChatDeliveryState.sent.rawValue, ChatDeliveryState.read.rawValue])
                ])
                var acknowledged: [UUID: UUID] = [:]
                for parent in try context.fetch(parents) {
                    guard let id = parent.value(forKey: "clientMessageID") as? UUID else { continue }
                    acknowledged[id] = parent.value(forKey: "threadID") as? UUID
                }
                for row in rows {
                    guard pendingBlocks.count < limit else { break }
                    guard let threadID = row.value(forKey: "threadID") as? UUID,
                          let id = row.value(forKey: "clientMessageID") as? UUID,
                          acknowledged[id] == threadID,
                          let snapshot = Self.blockRowSnapshot(from: row),
                          let block = ChatMessageBlockCodec.decodeBlock(from: snapshot) else { continue }
                    pendingBlocks.append(ChatPendingMessageBlock(threadID: threadID, clientMessageID: id, block: block))
                }
                if rows.count < request.fetchLimit { break }
                request.fetchOffset += rows.count
            }
            return pendingBlocks
        }) ?? []
    }

    func loadPendingThreadDeletionIDs(limit: Int = 50) async -> [UUID] {
        (try? await kernel.read { context, accountID in
            guard let accountID else { return [] }
            let request = NSFetchRequest<NSManagedObject>(entityName: EntityName.cursor)
            request.fetchLimit = max(1, limit)
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                Self.ownerPredicate(accountID),
                NSPredicate(format: "key BEGINSWITH %@", CursorKey.pendingThreadDeletePrefix),
            ])
            request.sortDescriptors = [NSSortDescriptor(key: "updatedAt", ascending: true)]
            return try context.fetch(request).compactMap { row in
                guard let key = row.value(forKey: "key") as? String else { return nil }
                let rawID = String(key.dropFirst(CursorKey.pendingThreadDeletePrefix.count))
                return UUID(uuidString: rawID)
            }
        }) ?? []
    }

    func removePendingThreadDeletionIDs(_ ids: [UUID], accountID: Int64) async throws {
        guard ids.isEmpty == false else { return }
        try await kernel.write { context, owner in
            guard owner == accountID else { throw ChatStorageError.staleAccount }
            let keys = ids.map(CursorKey.pendingThreadDelete)
            let request = NSFetchRequest<NSManagedObject>(entityName: EntityName.cursor)
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                Self.ownerPredicate(accountID),
                NSPredicate(format: "key IN %@", keys),
            ])
            for row in try context.fetch(request) {
                context.delete(row)
            }
        }
    }
}
