import CoreData
import Foundation

extension CoreDataChatStore {
    func loadActiveThread() async -> ChatThread? {
        try? await kernel.read { context, accountID in
            guard let accountID else { return nil }
            let request = NSFetchRequest<NSManagedObject>(entityName: EntityName.thread)
            request.fetchLimit = 1
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                Self.ownerPredicate(accountID),
                NSPredicate(format: "isActive == YES"),
                NSPredicate(format: "isSoftDeleted == NO"),
            ])
            request.sortDescriptors = [NSSortDescriptor(key: "updatedAt", ascending: false)]
            return try context.fetch(request).first.flatMap(Self.toThread)
        }
    }

    func loadThread(id: UUID) async -> ChatThread? {
        try? await kernel.read { context, accountID in
            guard let accountID else { return nil }
            let request = NSFetchRequest<NSManagedObject>(entityName: EntityName.thread)
            request.fetchLimit = 1
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                Self.ownerPredicate(accountID),
                NSPredicate(format: "id == %@", id as CVarArg),
            ])
            return try context.fetch(request).first.flatMap(Self.toThread)
        }
    }

    func createThread(
        memberID: Int?, title: String, imageDeliveryModeRaw: String? = nil, rolePrompt: String = ""
    ) async throws -> ChatThread {
        let now = Date()
        let thread = ChatThread(
            memberID: memberID, title: title, rolePrompt: rolePrompt, imageDeliveryModeRaw: imageDeliveryModeRaw,
            createdAt: now, updatedAt: now
        )
        try await kernel.write { context, accountID in
            let clearRequest = NSFetchRequest<NSManagedObject>(entityName: EntityName.thread)
            clearRequest.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                Self.ownerPredicate(accountID),
                NSPredicate(format: "isActive == YES"),
            ])
            for object in try context.fetch(clearRequest) {
                object.setValue(false, forKey: "isActive")
            }

            let object = NSEntityDescription.insertNewObject(forEntityName: EntityName.thread, into: context)
            object.setValue(thread.id, forKey: "id")
            object.setValue(accountID, forKey: Field.ownerAccountID)
            object.setValue(thread.memberID.map { Int64($0) }, forKey: "memberID")
            object.setValue(thread.title, forKey: "title")
            object.setValue(thread.scenario.rawValue, forKey: "scenario")
            object.setValue(false, forKey: "isSoftDeleted")
            object.setValue(nil, forKey: "deletedAt")
            object.setValue(thread.createdAt, forKey: "createdAt")
            object.setValue(thread.updatedAt, forKey: "updatedAt")
            object.setValue(thread.updatedAt, forKey: "metadataModifiedAt")
            object.setValue(thread.serverUpdatedAt, forKey: "serverUpdatedAt")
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
            object.setValue(false, forKey: "containsUserMessage")
            object.setValue(true, forKey: "isActive")
        }
        await kernel.postChangeNotification(
            ChatConversationChangeEvent(
                threadID: thread.id,
                kind: .threadsChanged,
                affectedClientMessageIDs: [],
                affectsThreadList: true
            )
        )

        return thread
    }

    private func mutateThread(_ id: UUID, apply: @escaping @Sendable (NSManagedObject) -> Void) async {
        let changed = try? await kernel.write { context, owner in
            guard let row = try Self.fetchThread(context: context, ownerAccountID: owner, threadID: id),
                  row.value(forKey: "isSoftDeleted") as? Bool != true else { return false }
            apply(row)
            guard row.hasPersistentChangedValues else { return false }
            let now = Date()
            row.setValue(now, forKey: "updatedAt")
            row.setValue(now, forKey: "metadataModifiedAt")
            return true
        }
        if changed == true {
            await kernel.postChangeNotification(ChatConversationChangeEvent(
                threadID: id, kind: .threadsChanged, affectedClientMessageIDs: [], affectsThreadList: true
            ))
        }
    }

    func updateThreadImageDeliveryMode(threadID: UUID, imageDeliveryModeRaw: String?) async {
        await mutateThread(threadID) { object in
            object.setValue(imageDeliveryModeRaw, forKey: "imageDeliveryModeRaw")
        }
    }

    func updateThreadAppearance(
        threadID: UUID,
        title: String,
        iconName: String?,
        iconColorName: String?
    ) async {
        await mutateThread(threadID) { object in
            object.setValue(title, forKey: "title")
            object.setValue(iconName, forKey: "iconName")
            object.setValue(iconColorName, forKey: "iconColorName")
        }
    }

    func updateThreadTitle(threadID: UUID, title: String) async {
        await mutateThread(threadID) { object in
            object.setValue(title, forKey: "title")
        }
    }

    func updateThreadPinState(threadID: UUID, isPinned: Bool, pinnedAt: Date?) async {
        await mutateThread(threadID) { object in
            object.setValue(isPinned, forKey: "isPinned")
            object.setValue(pinnedAt, forKey: "pinnedAt")
        }
    }

    func updateThreadGenerationConfig(
        threadID: UUID,
        currentModelName: String?,
        temperature: Double?,
        topP: Double,
        maxTokens: Int?,
        maxMessages: Int,
        rolePrompt: String
    ) async {
        await mutateThread(threadID) { object in
            object.setValue(currentModelName, forKey: "currentModelName")
            object.setValue(temperature, forKey: "temperature")
            object.setValue(min(max(topP, 0), 1), forKey: "topP")
            object.setValue(maxTokens.map { max($0, 1) }, forKey: "maxTokens")
            object.setValue(max(maxMessages, 1), forKey: "maxMessages")
            object.setValue(rolePrompt, forKey: "rolePrompt")
        }
    }

    func updateThreadMemberBinding(threadID: UUID, memberID: Int?) async {
        await mutateThread(threadID) { object in
            object.setValue(memberID.map { Int64($0) }, forKey: "memberID")
        }
    }

    func softDeleteThread(id: UUID) async {
        let changed = try? await kernel.write { context, owner in
            guard let thread = try Self.fetchThread(context: context, ownerAccountID: owner, threadID: id),
                  thread.value(forKey: "isSoftDeleted") as? Bool != true else { return false }
            let now = Date()
            thread.setValue(true, forKey: "isSoftDeleted")
            thread.setValue(now, forKey: "deletedAt")
            thread.setValue(now, forKey: "updatedAt")
            thread.setValue(false, forKey: "isActive")
            try Self.setCursor(ChatSyncCursor(value: now.ISO8601Format()), key: CursorKey.pendingThreadDelete(id),
                               context: context, owner: owner)
            return true
        }
        if changed == true {
            await kernel.postChangeNotification(ChatConversationChangeEvent(
                threadID: id, kind: .threadsChanged, affectedClientMessageIDs: [], affectsThreadList: true
            ))
        }
    }

    nonisolated static func toThread(_ object: NSManagedObject) -> ChatThread? {
        guard
            let id = object.value(forKey: "id") as? UUID,
            let title = object.value(forKey: "title") as? String,
            let scenarioRaw = object.value(forKey: "scenario") as? String,
            let scenario = AIScenario(rawValue: scenarioRaw),
            let createdAt = object.value(forKey: "createdAt") as? Date,
            let updatedAt = object.value(forKey: "updatedAt") as? Date
        else {
            return nil
        }

        return ChatThread(
            id: id,
            memberID: (object.value(forKey: "memberID") as? Int64).map(Int.init),
            title: title,
            scenario: scenario,
            currentModelName: object.value(forKey: "currentModelName") as? String,
            temperature: Self.doubleValue(object.value(forKey: "temperature")),
            topP: object.value(forKey: "topP") as? Double ?? 1.0,
            maxTokens: Self.intValue(object.value(forKey: "maxTokens")),
            maxMessages: object.value(forKey: "maxMessages") as? Int ?? 20,
            rolePrompt: object.value(forKey: "rolePrompt") as? String ?? "",
            imageDeliveryModeRaw: object.value(forKey: "imageDeliveryModeRaw") as? String,
            iconName: object.value(forKey: "iconName") as? String,
            iconColorName: object.value(forKey: "iconColorName") as? String,
            isPinned: object.value(forKey: "isPinned") as? Bool ?? false,
            pinnedAt: object.value(forKey: "pinnedAt") as? Date,
            isDeleted: object.value(forKey: "isSoftDeleted") as? Bool ?? false,
            deletedAt: object.value(forKey: "deletedAt") as? Date,
            createdAt: createdAt,
            updatedAt: updatedAt,
            serverUpdatedAt: object.value(forKey: "serverUpdatedAt") as? Date,
            syncSequence: object.value(forKey: "syncSequence") as? Int64,
            clearedThrough: object.value(forKey: "clearedThrough") as? Date
        )
    }

    private nonisolated static func doubleValue(_ value: Any?) -> Double? {
        if let value = value as? Double { return value }
        if let value = value as? NSNumber { return value.doubleValue }
        return nil
    }

    nonisolated static func intValue(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? Int32 { return Int(value) }
        if let value = value as? NSNumber { return value.intValue }
        return nil
    }
}
