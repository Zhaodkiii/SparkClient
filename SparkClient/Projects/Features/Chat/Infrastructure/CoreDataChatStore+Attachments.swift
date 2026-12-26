import CoreData
import Foundation

extension CoreDataChatStore {
    func loadPendingAttachmentDownloadJobs(limit: Int) async -> [ChatAttachmentDownloadJobRecord] {
        (try? await kernel.read { context, accountID in
            guard let accountID else { return [] }
            let request = NSFetchRequest<NSManagedObject>(entityName: EntityName.downloadJob)
            request.fetchLimit = max(1, limit)
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                Self.ownerPredicate(accountID),
                try Self.visibleThreadFilter(context, owner: accountID),
                NSPredicate(format: "stateRaw == %@", ChatAttachmentDownloadJobRecord.State.pending.rawValue),
            ])
            request.sortDescriptors = [NSSortDescriptor(key: "updatedAt", ascending: true)]
            return try context.fetch(request).compactMap { Self.toDownloadJob(object: $0, decoder: self.decoder, logger: self.logger) }
        }) ?? []
    }

    func updateAttachmentDownloadJob(id: UUID, state: ChatAttachmentDownloadJobRecord.State, localFileURLString: String?) async {
        _ = try? await kernel.write { context, accountID in
            let req = NSFetchRequest<NSManagedObject>(entityName: EntityName.downloadJob)
            req.fetchLimit = 1
            req.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                Self.ownerPredicate(accountID),
                NSPredicate(format: "id == %@", id as CVarArg),
            ])
            guard let row = try context.fetch(req).first else { return }
            row.setValue(state.rawValue, forKey: "stateRaw")
            row.setValue(localFileURLString, forKey: "localFileURLString")
            row.setValue(Date(), forKey: "updatedAt")
        }
    }

    nonisolated static func insertImageDownloadJobsIfNeeded(
        context: NSManagedObjectContext,
        ownerAccountID: Int64,
        threadID: UUID,
        message: ChatMessage,
        encoder: JSONEncoder
    ) throws {
        let now = Date()
        for attachment in message.blocks
            .filter({ $0.kind == .imageGallery || $0.kind == .fileAttachments })
            .flatMap(\.attachments)
            where attachment.isChatImageLike && attachment.effectiveHTTPSImageDownloadURL != nil {
            let dedupeKey = attachment.imageDownloadDedupeKey
            let existing = NSFetchRequest<NSManagedObject>(entityName: EntityName.downloadJob)
            existing.fetchLimit = 1
            existing.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                ownerPredicate(ownerAccountID),
                NSPredicate(format: "dedupeKey == %@", dedupeKey),
            ])
            if try context.fetch(existing).first != nil {
                continue
            }
            let row = NSEntityDescription.insertNewObject(forEntityName: EntityName.downloadJob, into: context)
            row.setValue(UUID(), forKey: "id")
            row.setValue(ownerAccountID, forKey: Field.ownerAccountID)
            row.setValue(dedupeKey, forKey: "dedupeKey")
            row.setValue(threadID, forKey: "threadID")
            row.setValue(message.clientMessageID, forKey: "clientMessageID")
            row.setValue(attachment.id, forKey: "attachmentID")
            row.setValue(ChatAttachmentDownloadJobRecord.State.pending.rawValue, forKey: "stateRaw")
            row.setValue(try encoder.encode(attachment), forKey: "attachmentPayload")
            row.setValue(nil, forKey: "localFileURLString")
            row.setValue(now, forKey: "createdAt")
            row.setValue(now, forKey: "updatedAt")
        }
    }

    private nonisolated static func toDownloadJob(
        object: NSManagedObject,
        decoder: JSONDecoder,
        logger: Logger
    ) -> ChatAttachmentDownloadJobRecord? {
        guard
            let id = object.value(forKey: "id") as? UUID,
            let dedupeKey = object.value(forKey: "dedupeKey") as? String,
            let threadID = object.value(forKey: "threadID") as? UUID,
            let clientMessageID = object.value(forKey: "clientMessageID") as? UUID,
            let attachmentID = object.value(forKey: "attachmentID") as? UUID,
            let stateRaw = object.value(forKey: "stateRaw") as? String,
            let state = ChatAttachmentDownloadJobRecord.State(rawValue: stateRaw),
            let payload = object.value(forKey: "attachmentPayload") as? Data,
            let snapshot = try? decoder.decode(ChatAttachment.self, from: payload)
        else {
            logger.warning("聊天附件下载任务行解析失败", module: .general)
            return nil
        }
        return ChatAttachmentDownloadJobRecord(
            id: id,
            dedupeKey: dedupeKey,
            threadID: threadID,
            clientMessageID: clientMessageID,
            attachmentID: attachmentID,
            attachmentSnapshot: snapshot,
            state: state,
            localFileURLString: object.value(forKey: "localFileURLString") as? String
        )
    }
}
