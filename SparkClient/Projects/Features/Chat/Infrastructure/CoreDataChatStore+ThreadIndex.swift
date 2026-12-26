import CoreData
import Foundation

extension CoreDataChatStore {
    func loadThreadListItems() async -> [ChatThreadListItem] {
        await threadIndex(threadID: nil)
    }

    func loadThreadListItem(threadID: UUID) async -> ChatThreadListItem? {
        await threadIndex(threadID: threadID).first
    }

    private func threadIndex(threadID: UUID?) async -> [ChatThreadListItem] {
        do {
            let items = try await readIndex(threadID: threadID)
            if let items { return items }

            // A nil user flag identifies a pre-index row after lightweight migration.
            // Check it again under the write lease. Normal reads never acquire that lease.
            try await kernel.write { context, owner in
                let request = Self.threadIndexRequest(owner: owner, threadID: threadID, unindexedOnly: true)
                for row in try context.fetch(request) {
                    try Self.refreshIndex(row, context: context, owner: owner)
                }
            }
            return try await readIndex(threadID: threadID) ?? []
        } catch {
            return []
        }
    }

    private nonisolated static func threadIndexRequest(owner: Int64, threadID: UUID?, unindexedOnly: Bool = false) -> NSFetchRequest<NSManagedObject> {
        let request = NSFetchRequest<NSManagedObject>(entityName: EntityName.thread)
        var predicates = [ownerPredicate(owner), NSPredicate(format: "isSoftDeleted == NO")]
        if unindexedOnly { predicates.append(NSPredicate(format: "containsUserMessage == nil")) }
        if let threadID { predicates.append(NSPredicate(format: "id == %@", threadID as CVarArg)) }
        request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
        return request
    }

    private func readIndex(threadID: UUID?) async throws -> [ChatThreadListItem]? {
        try await kernel.read { context, owner in
            guard let owner else { return [] }
            let threads = try context.fetch(Self.threadIndexRequest(owner: owner, threadID: threadID))
            guard !threads.contains(where: { $0.value(forKey: "containsUserMessage") == nil }) else { return nil }
            let ids = threads.compactMap { $0.value(forKey: "latestClientID") as? UUID }
            var latest: [UUID: ChatMessage] = [:]
            for start in stride(from: 0, to: ids.count, by: 400) {
                let request = NSFetchRequest<NSManagedObject>(entityName: EntityName.message)
                request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                    Self.ownerPredicate(owner), NSPredicate(format: "isTombstone == NO"),
                    NSPredicate(format: "clientMessageID IN %@", Array(ids[start..<min(start + 400, ids.count)]))
                ])
                for message in try Self.readMessages(context.fetch(request), context: context, owner: owner,
                                                     decoder: self.decoder, logger: self.logger, includeUsage: false) {
                    latest[message.threadID] = message
                }
            }
            return Self.sortThreadListItems(threads.compactMap { row in
                guard let thread = Self.toThread(row) else { return nil }
                return Self.makeThreadListProjectionItem(thread: thread, latestMessage: latest[thread.id],
                    containsUser: row.value(forKey: "containsUserMessage") as? Bool == true)
            })
        }
    }

    // Maintain both fields in the transaction that changes the timeline. Streaming block
    // edits leave the identity intact and readers always see the current block payload.
    nonisolated static func refreshIndex(_ thread: NSManagedObject, context: NSManagedObjectContext, owner: Int64) throws {
        guard let id = thread.value(forKey: "id") as? UUID else { throw ChatStorageError.mismatchedThread }
        let visible = NSCompoundPredicate(andPredicateWithSubpredicates: [
            ownerPredicate(owner), NSPredicate(format: "threadID == %@ AND isTombstone == NO", id as CVarArg)
        ])
        let query = NSFetchRequest<NSManagedObject>(entityName: EntityName.message)
        query.fetchLimit = 1
        query.predicate = visible
        query.sortDescriptors = [
            NSSortDescriptor(key: "createdAt", ascending: false),
            NSSortDescriptor(key: "clientMessageID", ascending: false)
        ]
        let latest = try context.fetch(query).first
        query.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            visible, NSPredicate(format: "role == %@", ChatMessageRole.user.rawValue)
        ])
        query.sortDescriptors = nil
        let hasUser = try !context.fetch(query).isEmpty
        thread.setValue(latest?.value(forKey: "clientMessageID"), forKey: "latestClientID")
        thread.setValue(hasUser, forKey: "containsUserMessage")
    }

    private nonisolated static func sortThreadListItems(_ items: [ChatThreadListItem]) -> [ChatThreadListItem] {
        let pinned = items.filter { $0.thread.isPinned }
        let unpinned = items.filter { !$0.thread.isPinned }

        let pinnedSorted = pinned.sorted { lhs, rhs in
            switch (lhs.thread.pinnedAt, rhs.thread.pinnedAt) {
            case (.some(let l), .some(let r)):
                if l != r { return l > r }
                return lhs.latestMessageAt > rhs.latestMessageAt
            case (.some, .none):
                return true
            case (.none, .some):
                return false
            case (.none, .none):
                return lhs.latestMessageAt > rhs.latestMessageAt
            }
        }
        let unpinnedSorted = unpinned.sorted { $0.latestMessageAt > $1.latestMessageAt }
        return pinnedSorted + unpinnedSorted
    }

    private nonisolated static func makeThreadListProjectionItem(
        thread: ChatThread, latestMessage: ChatMessage?, containsUser: Bool
    ) -> ChatThreadListItem {
        // Remote-only history must never be mistaken for an empty local draft.
        let hasUserMessage = containsUser || (thread.serverUpdatedAt != nil && latestMessage == nil)

        var previewRaw = ""
        for block in latestMessage?.blocks ?? [] where previewRaw.count < 240 {
            // Tool logs, reasoning and serialized payloads are never conversation previews.
            guard block.kind == .text, let text = block.text, !text.isEmpty else { continue }
            if !previewRaw.isEmpty { previewRaw.append("\n") }
            previewRaw.append(contentsOf: text.prefix(max(0, 240 - previewRaw.count)))
        }
        let lines = previewRaw.split(whereSeparator: \.isNewline).map {
            $0.trimmingCharacters(in: CharacterSet(charactersIn: "#* >-\t"))
        }
        previewRaw = lines.filter { !$0.isEmpty }.joined(separator: " ").replacingOccurrences(of: "**", with: "")
        let fallbackTitle = thread.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let preview = previewRaw.isEmpty == false ? previewRaw : (fallbackTitle.isEmpty ? "新对话" : fallbackTitle)

        return ChatThreadListItem(
            id: thread.id,
            thread: thread,
            latestMessagePreview: preview,
            latestMessageAt: latestMessage?.createdAt ?? thread.updatedAt,
            latestListImageAttachment: Self.firstListThumbnailAttachment(from: latestMessage),
            hasUserMessage: hasUserMessage
        )
    }

    private nonisolated static func firstListThumbnailAttachment(from message: ChatMessage?) -> ChatAttachment? {
        guard let message else { return nil }
        for attachment in message.blocks
            .filter({ $0.kind == .imageGallery || $0.kind == .fileAttachments })
            .flatMap(\.attachments)
            where attachment.isChatImageLike {
            if attachment.sparkClientOSSFileUUIDAndFileName() != nil {
                return attachment
            }
            if attachment.effectiveHTTPSImageDownloadURL != nil {
                return attachment
            }
        }
        return nil
    }
}
