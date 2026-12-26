import CoreData
import Foundation

extension CoreDataChatStore {
    func loadMessages(
        threadID: UUID, limit: Int = 24, before: Date? = nil, beforeClientMessageID: UUID? = nil
    ) async -> [ChatMessage] {
        await loadPage(threadID: threadID, limit: limit, date: before, id: beforeClientMessageID, ascending: false)
    }

    func loadMessages(
        threadID: UUID, limit: Int, after: Date, afterClientMessageID: UUID
    ) async -> [ChatMessage] {
        await loadPage(threadID: threadID, limit: limit, date: after, id: afterClientMessageID, ascending: true)
    }

    private func loadPage(threadID: UUID, limit: Int, date: Date?, id: UUID?, ascending: Bool) async -> [ChatMessage] {
        guard limit > 0 else { return [] }
        return (try? await kernel.read { context, accountID in
            guard let accountID else { return [] }
            let request = NSFetchRequest<NSManagedObject>(entityName: EntityName.message)
            var predicates: [NSPredicate] = [
                Self.ownerPredicate(accountID),
                NSPredicate(format: "threadID == %@", threadID as CVarArg),
                NSPredicate(format: "isTombstone == NO"),
            ]
            if let date, let id {
                predicates.append(NSPredicate(
                    format: ascending
                        ? "createdAt > %@ OR (createdAt == %@ AND clientMessageID > %@)"
                        : "createdAt < %@ OR (createdAt == %@ AND clientMessageID < %@)",
                    date as NSDate, date as NSDate, id as CVarArg
                ))
            } else if let date {
                predicates.append(NSPredicate(format: "createdAt < %@", date as NSDate))
            }
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
            request.sortDescriptors = [
                NSSortDescriptor(key: "createdAt", ascending: ascending),
                NSSortDescriptor(key: "clientMessageID", ascending: ascending),
            ]
            request.fetchLimit = limit
            let messages = try Self.readMessages(
                context.fetch(request), context: context, owner: accountID,
                decoder: self.decoder, logger: self.logger
            )
            return ascending ? messages : Array(messages.reversed())
        }) ?? []
    }

    func loadMessages(clientMessageIDs: [UUID]) async -> [ChatMessage] {
        let uniqueIDs = Array(Set(clientMessageIDs))
        guard uniqueIDs.isEmpty == false else { return [] }
        return (try? await kernel.read { context, accountID in
            guard let accountID else { return [] }
            let request = NSFetchRequest<NSManagedObject>(entityName: EntityName.message)
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                Self.ownerPredicate(accountID),
                NSPredicate(format: "clientMessageID IN %@", uniqueIDs),
                NSPredicate(format: "isTombstone == NO"),
            ])
            request.sortDescriptors = [NSSortDescriptor(key: "createdAt", ascending: true)]
            return try Self.readMessages(
                context.fetch(request), context: context, owner: accountID,
                decoder: self.decoder, logger: self.logger
            )
        }) ?? []
    }

    func appendMessage(_ message: ChatMessage) async throws -> ChatMessage {
        try await saveLocalMessage(message, allowUpdate: false)
    }

    func upsertLocalMessage(_ message: ChatMessage) async throws -> ChatMessage {
        try await saveLocalMessage(message, allowUpdate: true)
    }

    private func saveLocalMessage(_ message: ChatMessage, allowUpdate: Bool) async throws -> ChatMessage {
        let inserted = try await kernel.write { context, accountID in
            guard let threadObject = try Self.fetchThread(context: context, ownerAccountID: accountID, threadID: message.threadID),
                  threadObject.value(forKey: "isSoftDeleted") as? Bool != true,
                  message.createdAt > (threadObject.value(forKey: "clearedThrough") as? Date ?? .distantPast) else {
                throw ChatFeatureError.threadNotFound
            }

            let object: NSManagedObject
            let didInsert: Bool
            if let existing = try Self.fetchMessage(
                context: context,
                ownerAccountID: accountID,
                clientMessageID: message.clientMessageID,
                serverMessageID: nil
            ) {
                guard existing.value(forKey: "threadID") as? UUID == message.threadID,
                      existing.value(forKey: "isTombstone") as? Bool != true else {
                    throw ChatStorageError.mismatchedThread
                }
                guard allowUpdate else { throw ChatStorageError.duplicateMessage }
                object = existing
                didInsert = false
            } else {
                object = NSEntityDescription.insertNewObject(forEntityName: EntityName.message, into: context)
                didInsert = true
            }

            try Self.fillMessage(
                object: object,
                message: message,
                context: context,
                ownerAccountID: accountID,
                logger: self.logger
            )
            threadObject.setValue(Date(), forKey: "updatedAt")
            try Self.refreshIndex(threadObject, context: context, owner: accountID)
            return didInsert
        }
        await kernel.postChangeNotification(
            ChatConversationChangeEvent(
                threadID: message.threadID,
                kind: inserted ? .messagesAppended : .messagesUpdated,
                affectedClientMessageIDs: [message.clientMessageID],
                affectsThreadList: true
            )
        )

        return message
    }

    func updateMessageDeliveryState(clientMessageID: UUID, state: ChatDeliveryState, notifyUI: Bool = true) async {
        let change = try? await kernel.write { context, accountID in
            guard let object = try Self.fetchMessage(
                context: context,
                ownerAccountID: accountID,
                clientMessageID: clientMessageID,
                serverMessageID: nil
            ) else {
                return nil as (UUID, Bool)?
            }
            guard object.value(forKey: "isTombstone") as? Bool != true else { return nil }
            let roleRaw = object.value(forKey: "role") as? String
            let role = ChatMessageRole(rawValue: roleRaw ?? "") ?? .user
            object.setValue(state.rawValue, forKey: "deliveryState")
            guard let threadID = object.value(forKey: "threadID") as? UUID else { return nil }
            // Re-queued user messages must wake the outbox, too.
            return (threadID, role == .assistant || state == .pending)
        }
        if notifyUI, let change {
            await kernel.postChangeNotification(
                ChatConversationChangeEvent(
                    threadID: change.0,
                    kind: .messagesUpdated,
                    affectedClientMessageIDs: [clientMessageID],
                    affectsThreadList: change.1
                )
            )
        }
    }

    func softDeleteMessage(clientMessageID: UUID) async throws {
        let change = try await kernel.write { context, accountID in
            guard let object = try Self.fetchMessage(
                context: context,
                ownerAccountID: accountID,
                clientMessageID: clientMessageID,
                serverMessageID: nil
            ) else {
                return nil as UUID?
            }
            guard object.value(forKey: "isTombstone") as? Bool != true else { return nil }
            object.setValue(true, forKey: "isTombstone")
            // Never upload a failed, local-only assistant placeholder during retry.
            let localFailure = object.value(forKey: "deliveryState") as? String == ChatDeliveryState.failed.rawValue
                && object.value(forKey: "serverMessageID") == nil
            if !localFailure {
                object.setValue(true, forKey: "pendingRemoval")
                object.setValue(ChatDeliveryState.pending.rawValue, forKey: "deliveryState")
            }
            for block in try Self.fetchBlockRows(context: context, ownerAccountID: accountID, clientMessageID: clientMessageID) {
                block.setValue(false, forKey: "isPendingSync")
            }
            guard let threadID = object.value(forKey: "threadID") as? UUID,
                  let thread = try Self.fetchThread(context: context, ownerAccountID: accountID, threadID: threadID)
            else { throw ChatStorageError.mismatchedThread }
            try Self.refreshIndex(thread, context: context, owner: accountID)
            return threadID
        }
        if let threadID = change {
            await kernel.postChangeNotification(
                ChatConversationChangeEvent(
                    threadID: threadID,
                    kind: .messagesUpdated,
                    affectedClientMessageIDs: [clientMessageID],
                    affectsThreadList: true
                )
            )
        }
    }

    /// blocks-only 更新入口：直接以完整 blocks 快照覆盖消息内容。
    func updateMessageBlocks(
        clientMessageID: UUID,
        blocks: [ChatMessageBlock],
        markPendingForSync: Bool
    ) async {
        let change = try? await kernel.write { context, accountID in
            guard let object = try Self.fetchMessage(
                context: context,
                ownerAccountID: accountID,
                clientMessageID: clientMessageID,
                serverMessageID: nil
            ) else {
                return nil as (UUID, Bool)?
            }
            guard object.value(forKey: "isTombstone") as? Bool != true,
                  let threadID = object.value(forKey: "threadID") as? UUID,
                  let thread = try Self.fetchThread(context: context, ownerAccountID: accountID, threadID: threadID),
                  thread.value(forKey: "isSoftDeleted") as? Bool != true else { return nil }
            let isLatestMessage = thread.value(forKey: "latestClientID") as? UUID == clientMessageID
            let sortedBlocks = Self.sortBlocksByOrderKey(blocks)
            try Self.replaceBlockRows(
                context: context,
                ownerAccountID: accountID,
                clientMessageID: clientMessageID,
                threadID: threadID,
                blocks: sortedBlocks,
                markChangedBlocksPendingForSync: markPendingForSync
            )
            thread.setValue(Date(), forKey: "updatedAt")
            return (threadID, isLatestMessage || markPendingForSync)
        }
        if let change {
            await kernel.postChangeNotification(
                ChatConversationChangeEvent(
                    threadID: change.0,
                    kind: .messagesUpdated,
                    affectedClientMessageIDs: [clientMessageID],
                    affectsThreadList: change.1
                )
            )
        }
    }

    @discardableResult
    func upsertMessageBlock(
        clientMessageID: UUID,
        block: ChatMessageBlock,
        markPendingForSync: Bool
    ) async -> Bool {
        let change = try? await kernel.write { context, accountID in
            guard let messageObject = try Self.fetchMessage(
                context: context,
                ownerAccountID: accountID,
                clientMessageID: clientMessageID,
                serverMessageID: nil
            ) else {
                return nil as (threadID: UUID, needSync: Bool, didApply: Bool)?
            }

            guard messageObject.value(forKey: "isTombstone") as? Bool != true,
                  let threadID = messageObject.value(forKey: "threadID") as? UUID else {
                return nil as (threadID: UUID, needSync: Bool, didApply: Bool)?
            }

            let didApply = try Self.upsertBlockRowIfNewer(
                context: context,
                ownerAccountID: accountID,
                clientMessageID: clientMessageID,
                threadID: threadID,
                block: block,
                markPendingForSync: markPendingForSync
            )

            guard didApply else {
                return (threadID: threadID, needSync: false, didApply: false)
            }

            // Stream fragments update the open bubble only. Finalization wakes the list and outbox.
            let generating = messageObject.value(forKey: "deliveryState") as? String == ChatDeliveryState.sending.rawValue
            if !generating, let thread = try Self.fetchThread(context: context, ownerAccountID: accountID, threadID: threadID) {
                thread.setValue(Date(), forKey: "updatedAt")
            }
            return (threadID: threadID, needSync: !generating, didApply: true)
        }

        if let change, change.didApply {
            await kernel.postChangeNotification(
                ChatConversationChangeEvent(
                    threadID: change.threadID,
                    kind: .messagesUpdated,
                    affectedClientMessageIDs: [clientMessageID],
                    affectsThreadList: change.needSync
                )
            )
        }
        return change?.didApply ?? false
    }
}
