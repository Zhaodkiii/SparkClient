import CoreData
import Foundation

extension CoreDataChatStore {
    func appendUsageEvent(_ event: ChatMessageUsageEvent) async {
        let threadID = try? await kernel.write { context, accountID in
            let row = NSEntityDescription.insertNewObject(forEntityName: EntityName.messageUsageEvent, into: context)
            row.setValue(event.id, forKey: "id")
            row.setValue(accountID, forKey: Field.ownerAccountID)
            row.setValue(event.messageID, forKey: "messageID")
            row.setValue(event.threadID, forKey: "threadID")
            row.setValue(event.runID, forKey: "runID")
            row.setValue(event.eventType.rawValue, forKey: "eventType")
            row.setValue(Int64(event.callIndex), forKey: "callIndex")
            row.setValue(event.modelName, forKey: "modelName")
            row.setValue(event.toolCallID, forKey: "toolCallID")
            row.setValue(event.toolName, forKey: "toolName")
            row.setValue(Int64(event.promptTokens), forKey: "promptTokens")
            row.setValue(Int64(event.completionTokens), forKey: "completionTokens")
            row.setValue(Int64(event.reasoningTokens), forKey: "reasoningTokens")
            row.setValue(Int64(event.cachedPromptTokens), forKey: "cachedPromptTokens")
            row.setValue(Int64(event.totalTokens), forKey: "totalTokens")
            row.setValue(event.isEstimated, forKey: "isEstimated")
            row.setValue(event.createdAt, forKey: "createdAt")
            return event.threadID
        }
        if let threadID {
            await kernel.postChangeNotification(
                ChatConversationChangeEvent(
                    threadID: threadID,
                    kind: .messagesUpdated,
                    affectedClientMessageIDs: [event.messageID],
                    affectsThreadList: false
                )
            )
        }
    }

    func upsertUsageSummary(_ summary: ChatMessageUsageSummary) async {
        let threadID = try? await kernel.write { context, accountID in
            let row = try Self.fetchUsageSummary(
                context: context,
                ownerAccountID: accountID,
                messageID: summary.messageID
            ) ?? NSEntityDescription.insertNewObject(forEntityName: EntityName.messageUsageSummary, into: context)
            row.setValue(summary.id, forKey: "id")
            row.setValue(accountID, forKey: Field.ownerAccountID)
            row.setValue(summary.messageID, forKey: "messageID")
            row.setValue(summary.threadID, forKey: "threadID")
            row.setValue(summary.modelName, forKey: "modelName")
            row.setValue(Int16(summary.priceTier), forKey: "priceTier")
            row.setValue(summary.currencyCode, forKey: "currencyCode")
            row.setValue(Int64(summary.promptTokens), forKey: "promptTokens")
            row.setValue(Int64(summary.completionTokens), forKey: "completionTokens")
            row.setValue(Int64(summary.reasoningTokens), forKey: "reasoningTokens")
            row.setValue(Int64(summary.cachedPromptTokens), forKey: "cachedPromptTokens")
            row.setValue(Int64(summary.totalTokens), forKey: "totalTokens")
            row.setValue(Int64(summary.llmCallCount), forKey: "llmCallCount")
            row.setValue(Int64(summary.toolCallCount), forKey: "toolCallCount")
            row.setValue(NSDecimalNumber(decimal: summary.estimatedAmount), forKey: "estimatedAmount")
            row.setValue(summary.isEstimated, forKey: "isEstimated")
            row.setValue(summary.source.rawValue, forKey: "source")
            row.setValue(summary.createdAt, forKey: "createdAt")
            row.setValue(summary.updatedAt, forKey: "updatedAt")
            return summary.threadID
        }
        if let threadID {
            await kernel.postChangeNotification(
                ChatConversationChangeEvent(
                    threadID: threadID,
                    kind: .messagesUpdated,
                    affectedClientMessageIDs: [summary.messageID],
                    affectsThreadList: false
                )
            )
        }
    }

    nonisolated static func fetchUsageSummary(
        context: NSManagedObjectContext,
        ownerAccountID: Int64,
        messageID: UUID
    ) throws -> NSManagedObject? {
        let request = NSFetchRequest<NSManagedObject>(entityName: EntityName.messageUsageSummary)
        request.fetchLimit = 1
        request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            ownerPredicate(ownerAccountID),
            NSPredicate(format: "messageID == %@", messageID as CVarArg),
        ])
        return try context.fetch(request).first
    }

    nonisolated static func toUsageSummary(_ object: NSManagedObject) -> ChatMessageUsageSummary? {
        guard
            let id = object.value(forKey: "id") as? UUID,
            let messageID = object.value(forKey: "messageID") as? UUID,
            let threadID = object.value(forKey: "threadID") as? UUID,
            let currencyCode = object.value(forKey: "currencyCode") as? String,
            let sourceRaw = object.value(forKey: "source") as? String,
            let source = ChatUsageSource(rawValue: sourceRaw),
            let createdAt = object.value(forKey: "createdAt") as? Date,
            let updatedAt = object.value(forKey: "updatedAt") as? Date
        else {
            return nil
        }

        let estimatedAmount: Decimal
        if let decimal = object.value(forKey: "estimatedAmount") as? Decimal {
            estimatedAmount = decimal
        } else if let number = object.value(forKey: "estimatedAmount") as? NSDecimalNumber {
            estimatedAmount = number.decimalValue
        } else if let number = object.value(forKey: "estimatedAmount") as? NSNumber {
            estimatedAmount = number.decimalValue
        } else {
            estimatedAmount = 0
        }

        return ChatMessageUsageSummary(
            id: id,
            messageID: messageID,
            threadID: threadID,
            modelName: object.value(forKey: "modelName") as? String,
            priceTier: intValue(object.value(forKey: "priceTier")) ?? 0,
            currencyCode: currencyCode,
            promptTokens: intValue(object.value(forKey: "promptTokens")) ?? 0,
            completionTokens: intValue(object.value(forKey: "completionTokens")) ?? 0,
            reasoningTokens: intValue(object.value(forKey: "reasoningTokens")) ?? 0,
            cachedPromptTokens: intValue(object.value(forKey: "cachedPromptTokens")) ?? 0,
            totalTokens: intValue(object.value(forKey: "totalTokens")) ?? 0,
            llmCallCount: intValue(object.value(forKey: "llmCallCount")) ?? 0,
            toolCallCount: intValue(object.value(forKey: "toolCallCount")) ?? 0,
            estimatedAmount: estimatedAmount,
            isEstimated: object.value(forKey: "isEstimated") as? Bool ?? false,
            source: source,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
    }
}
