import CoreData
import Foundation

extension CoreDataChatStore {
    nonisolated static func fillMessage(
        object: NSManagedObject,
        message: ChatMessage,
        context: NSManagedObjectContext,
        ownerAccountID: Int64,
        logger: Logger? = nil
    ) throws {
        let sortedBlocks = sortBlocksByOrderKey(message.blocks)
        if object.isInserted { object.setValue(message.id, forKey: "id") }
        object.setValue(ownerAccountID, forKey: Field.ownerAccountID)
        object.setValue(message.threadID, forKey: "threadID")
        object.setValue(message.role.rawValue, forKey: "role")
        object.setValue(message.modelName, forKey: "modelName")
        object.setValue(message.clientMessageID, forKey: "clientMessageID")
        object.setValue(message.serverMessageID, forKey: "serverMessageID")
        object.setValue(message.deliveryState.rawValue, forKey: "deliveryState")
        object.setValue(message.createdAt, forKey: "createdAt")
        object.setValue(message.serverUpdatedAt, forKey: "serverUpdatedAt")
        if let seq = message.syncSequence { object.setValue(seq, forKey: "syncSequence") }
        object.setValue(message.isTombstone, forKey: "isTombstone")
        try replaceBlockRows(
            context: context,
            ownerAccountID: ownerAccountID,
            clientMessageID: message.clientMessageID,
            threadID: message.threadID,
            blocks: sortedBlocks
        )
    }

    /// Batch only the selected page. Empty block/usage groups must not cause a per-row fallback fetch.
    nonisolated static func readMessages(
        _ rows: [NSManagedObject], context: NSManagedObjectContext,
        owner: Int64, decoder: JSONDecoder, logger: Logger, includeUsage: Bool = true
    ) throws -> [ChatMessage] {
        var result: [ChatMessage] = []
        result.reserveCapacity(rows.count)
        for offset in stride(from: 0, to: rows.count, by: 400) {
            let page = rows[offset..<min(offset + 400, rows.count)]
            let ids = page.compactMap { $0.value(forKey: "clientMessageID") as? UUID }
            guard !ids.isEmpty else { continue }

            let blockRequest = NSFetchRequest<NSManagedObject>(entityName: EntityName.messageBlock)
            blockRequest.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                ownerPredicate(owner), NSPredicate(format: "clientMessageID IN %@", ids)
            ])
            var blocks = [UUID: [ChatMessageBlock]]()
            for row in try context.fetch(blockRequest) {
                guard let id = row.value(forKey: "clientMessageID") as? UUID,
                      let snapshot = blockRowSnapshot(from: row),
                      let block = ChatMessageBlockCodec.decodeBlock(from: snapshot) else { continue }
                blocks[id, default: []].append(block)
            }
            let usageRequest = NSFetchRequest<NSManagedObject>(entityName: EntityName.messageUsageSummary)
            usageRequest.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                ownerPredicate(owner), NSPredicate(format: "messageID IN %@", ids)
            ])
            var summaries = [UUID: ChatMessageUsageSummary]()
            let usageRows = includeUsage ? try context.fetch(usageRequest) : []
            for row in usageRows {
                guard let id = row.value(forKey: "messageID") as? UUID else { continue }
                summaries[id] = toUsageSummary(row)
            }
            for row in page {
                guard let id = row.value(forKey: "clientMessageID") as? UUID else { continue }
                let group = sortBlocksByOrderKey(blocks[id] ?? [])
                if let message = try toMessage(object: row, context: context, ownerAccountID: owner,
                    decoder: decoder, logger: logger, preloaded: (group, summaries[id])) {
                    result.append(message)
                }
            }
        }
        return result
    }

    nonisolated static func toMessage(
        object: NSManagedObject,
        context: NSManagedObjectContext,
        ownerAccountID: Int64,
        decoder: JSONDecoder,
        logger: Logger,
        preloaded: (blocks: [ChatMessageBlock], usage: ChatMessageUsageSummary?)? = nil
    ) throws -> ChatMessage? {
        guard
            let id = object.value(forKey: "id") as? UUID,
            let threadID = object.value(forKey: "threadID") as? UUID,
            let roleRaw = object.value(forKey: "role") as? String,
            let role = ChatMessageRole(rawValue: roleRaw),
            let clientMessageID = object.value(forKey: "clientMessageID") as? UUID,
            let deliveryRaw = object.value(forKey: "deliveryState") as? String,
            let deliveryState = ChatDeliveryState(rawValue: deliveryRaw),
            let createdAt = object.value(forKey: "createdAt") as? Date
        else {
            return nil
        }

        let blockRows = try preloaded?.blocks ?? loadBlockRows(
            context: context,
            ownerAccountID: ownerAccountID,
            clientMessageID: clientMessageID,
            logger: logger
        )
        let blocks = blockRows

        return ChatMessage(
            id: id,
            threadID: threadID,
            role: role,
            blocks: blocks,
            clientMessageID: clientMessageID,
            serverMessageID: object.value(forKey: "serverMessageID") as? String,
            deliveryState: deliveryState,
            createdAt: createdAt,
            serverUpdatedAt: object.value(forKey: "serverUpdatedAt") as? Date,
            isTombstone: object.value(forKey: "isTombstone") as? Bool ?? false,
            modelName: object.value(forKey: "modelName") as? String,
            usageSummary: try preloaded != nil ? preloaded?.usage : fetchUsageSummary(
                context: context,
                ownerAccountID: ownerAccountID,
                messageID: clientMessageID
            ).flatMap(toUsageSummary),
            syncSequence: object.value(forKey: "syncSequence") as? Int64
        )
    }
}
