import CoreData
import Foundation

extension CoreDataChatStore {
    nonisolated static func sortBlocksByOrderKey(_ blocks: [ChatMessageBlock]) -> [ChatMessageBlock] {
        reconcilePresentationBlockOrderKeys(blocks).sorted { lhs, rhs in
            switch (lhs.orderKey, rhs.orderKey) {
            case let (l?, r?) where l != r:
                return l < r
            case (.some, nil):
                return true
            case (nil, .some):
                return false
            default:
                if lhs.createdAt != rhs.createdAt {
                    return lhs.createdAt < rhs.createdAt
                }
                return lhs.id.uuidString < rhs.id.uuidString
            }
        }
    }

    /// 将 toolPresentation 块（如 structuredHealthCards）排在对应 tool 行之后，修复历史数据与同步后乱序。
    private nonisolated static func reconcilePresentationBlockOrderKeys(_ blocks: [ChatMessageBlock]) -> [ChatMessageBlock] {
        var toolOrderByCallID: [String: Double] = [:]
        for block in blocks where block.kind == .tool {
            guard let toolCallID = block.toolCallID, let orderKey = block.orderKey else { continue }
            toolOrderByCallID[toolCallID] = orderKey
        }

        return blocks.map { block in
            guard isToolPresentationRichBlock(block) else { return block }
            let anchorToolCallID = block.parentToolCallID ?? block.toolCallID
            guard let anchorToolCallID,
                  let toolOrderKey = toolOrderByCallID[anchorToolCallID] else {
                return block
            }
            let desiredOrderKey = toolOrderKey + 100
            guard block.orderKey != desiredOrderKey else { return block }
            return block.replacingIdentity(id: block.id, orderKey: desiredOrderKey)
        }
    }

    private nonisolated static func isToolPresentationRichBlock(_ block: ChatMessageBlock) -> Bool {
        guard block.nodeRole == .toolPresentation else { return false }
        switch block.kind {
        case .structuredHealthCards, .sleepVisualization, .stepVisualization, .energyVisualization, .nutritionReadVisualization, .weatherVisualization, .weatherConfigCard, .searchSummary, .workoutVisualization, .nutritionCards, .medicalRiskNotice,
             .healthResourceReference, .knowledgeCards, .taskCards, .captureCard, .html,
             .pendingMemberToolCards, .toolQuestionCards, .toolMemberSelectionCards,
             .healthResourceCandidateCards, .toolConsentCards, .locationPermissionCards:
            return true
        case .medicalDisclaimerCard:
            return false
        default:
            return false
        }
    }

    nonisolated static func fetchBlockRow(
        context: NSManagedObjectContext,
        ownerAccountID: Int64,
        blockID: UUID
    ) throws -> NSManagedObject? {
        let request = NSFetchRequest<NSManagedObject>(entityName: EntityName.messageBlock)
        request.fetchLimit = 1
        request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            ownerPredicate(ownerAccountID),
            NSPredicate(format: "id == %@", blockID as CVarArg),
        ])
        return try context.fetch(request).first
    }

    nonisolated static func fetchBlockRows(
        context: NSManagedObjectContext,
        ownerAccountID: Int64,
        clientMessageID: UUID
    ) throws -> [NSManagedObject] {
        let request = NSFetchRequest<NSManagedObject>(entityName: EntityName.messageBlock)
        request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            ownerPredicate(ownerAccountID),
            NSPredicate(format: "clientMessageID == %@", clientMessageID as CVarArg),
        ])
        request.sortDescriptors = [
            NSSortDescriptor(key: "orderKey", ascending: true),
            NSSortDescriptor(key: "createdAt", ascending: true),
            NSSortDescriptor(key: "id", ascending: true),
        ]
        return try context.fetch(request)
    }

    nonisolated static func blockRowSnapshot(from row: NSManagedObject) -> ChatMessageBlockRowSnapshot? {
        guard let id = row.value(forKey: "id") as? UUID else { return nil }
        let kindRaw = row.value(forKey: "kind") as? String
        let anchor: ChatBlockAnchor?
        if let anchorData = row.value(forKey: "anchorData") as? Data {
            anchor = try? JSONDecoder.default.decode(ChatBlockAnchor.self, from: anchorData)
        } else {
            anchor = nil
        }
        let nodeRoleRaw = row.value(forKey: "nodeRole") as? String
        return ChatMessageBlockRowSnapshot(
            id: id,
            kind: kindRaw.flatMap(ChatMessageBlockKind.init(rawValue:)),
            payloadData: row.value(forKey: "payloadData") as? Data,
            anchor: anchor,
            status: (row.value(forKey: "status") as? String).flatMap(ChatMessageBlockStatus.init(rawValue:)),
            revision: row.value(forKey: "revision") as? Int64 ?? 1,
            orderKey: row.value(forKey: "orderKey") as? Double,
            toolCallID: row.value(forKey: "toolCallID") as? String,
            parentToolCallID: row.value(forKey: "parentToolCallID") as? String,
            parentBlockID: row.value(forKey: "parentBlockID") as? UUID,
            nodeRole: nodeRoleRaw.flatMap(ChatMessageBlockNodeRole.init(rawValue:)),
            createdAt: row.value(forKey: "createdAt") as? Date,
            updatedAt: row.value(forKey: "updatedAt") as? Date
        )
    }

    nonisolated static func loadBlockRows(
        context: NSManagedObjectContext,
        ownerAccountID: Int64,
        clientMessageID: UUID,
        logger: Logger
    ) throws -> [ChatMessageBlock] {
        var blocks: [ChatMessageBlock] = []
        for row in try fetchBlockRows(
            context: context,
            ownerAccountID: ownerAccountID,
            clientMessageID: clientMessageID
        ) {
            guard let snapshot = blockRowSnapshot(from: row) else { continue }
            guard let block = ChatMessageBlockCodec.decodeBlock(from: snapshot) else {
                let kindRaw = snapshot.kind?.rawValue
                if kindRaw == ChatMessageBlockKind.structuredHealthCards.rawValue
                    || kindRaw == ChatMessageBlockKind.healthResourceReference.rawValue {
                    let reason = ChatMessageBlockCodec.decodeFailureReason(
                        payloadData: snapshot.payloadData,
                        kind: snapshot.kind
                    ) ?? "unknown"
                    logger.warning(
                        "messageBlock payload 解码失败，kind=\(kindRaw ?? "?"), clientMessageID=\(clientMessageID.uuidString), blockID=\(snapshot.id.uuidString), bytes=\(snapshot.payloadData?.count ?? 0), reason=\(reason)",
                        module: .general
                    )
                }
                continue
            }
            blocks.append(block)
        }
        return sortBlocksByOrderKey(blocks)
    }

    nonisolated static func replaceBlockRows(
        context: NSManagedObjectContext,
        ownerAccountID: Int64,
        clientMessageID: UUID,
        threadID: UUID,
        blocks: [ChatMessageBlock],
        markChangedBlocksPendingForSync: Bool = false
    ) throws {
        let incomingIDs = Set(blocks.map(\.id))
        let existingRows = try fetchBlockRows(
            context: context,
            ownerAccountID: ownerAccountID,
            clientMessageID: clientMessageID
        )
        let existingBlocksByID = Dictionary(
            existingRows.compactMap { row -> (UUID, ChatMessageBlock)? in
                guard let snapshot = blockRowSnapshot(from: row),
                      let block = ChatMessageBlockCodec.decodeBlock(from: snapshot)
                else {
                    return nil
                }
                return (snapshot.id, block)
            }, uniquingKeysWith: { first, second in first.revision > second.revision ? first : second }
        )
        for row in existingRows {
            guard let id = row.value(forKey: "id") as? UUID else { continue }
            if incomingIDs.contains(id) {
                continue
            }
            let isPendingSync = row.value(forKey: "isPendingSync") as? Bool ?? false
            if isPendingSync || Self.shouldPreserveLocalBlockOnRemoteMerge(existingBlocksByID[id]) {
                continue
            }
            context.delete(row)
        }
        for block in blocks {
            let shouldMarkPending = markChangedBlocksPendingForSync && existingBlocksByID[block.id] != block
            _ = try upsertBlockRowIfNewer(
                context: context,
                ownerAccountID: ownerAccountID,
                clientMessageID: clientMessageID,
                threadID: threadID,
                block: block,
                markPendingForSync: shouldMarkPending
            )
        }
    }

    private nonisolated static func shouldPreserveLocalBlockOnRemoteMerge(_ block: ChatMessageBlock?) -> Bool {
        guard let block else { return false }
        if block.kind == .healthResourceReference || block.kind == .medicalDisclaimerCard {
            return true
        }
        guard block.nodeRole == .toolPresentation else { return false }
        switch block.kind {
        case .structuredHealthCards, .sleepVisualization, .stepVisualization, .energyVisualization, .nutritionReadVisualization, .weatherVisualization, .weatherConfigCard, .searchSummary, .workoutVisualization, .nutritionCards, .medicalRiskNotice,
             .healthResourceReference, .knowledgeCards, .taskCards, .captureCard, .html,
             .pendingMemberToolCards, .toolQuestionCards, .toolMemberSelectionCards,
             .healthResourceCandidateCards, .toolConsentCards, .locationPermissionCards:
            return true
        default:
            return false
        }
    }

    /// 远端消息覆盖本地时，保留本地独有的健康资料引用 / 医疗免责声明 / 系统引导卡片 block。
    /// 引导卡片属于本地优先的系统展示块，远端回包可能暂不携带，避免卡片一闪而过。
    nonisolated static func mergeBlocksPreservingLocalHealthResources(
        local: [ChatMessageBlock],
        remote: [ChatMessageBlock]
    ) -> [ChatMessageBlock] {
        func isLocallyPreservedKind(_ block: ChatMessageBlock) -> Bool {
            block.kind == .healthResourceReference
                || block.kind == .medicalDisclaimerCard
                || block.kind == .chatGuideCard
        }
        let remotePreservedIDs = Set(
            remote
                .filter { isLocallyPreservedKind($0) }
                .map(\.id)
        )
        let preserved = local.filter { block in
            isLocallyPreservedKind(block)
                && remotePreservedIDs.contains(block.id) == false
        }
        guard preserved.isEmpty == false else { return remote }
        return sortBlocksByOrderKey(remote + preserved)
    }

    @discardableResult

    nonisolated static func upsertBlockRowIfNewer(
        context: NSManagedObjectContext,
        ownerAccountID: Int64,
        clientMessageID: UUID,
        threadID: UUID,
        block: ChatMessageBlock,
        markPendingForSync: Bool = false
    ) throws -> Bool {
        let row = try fetchBlockRow(context: context, ownerAccountID: ownerAccountID, blockID: block.id)
            ?? NSEntityDescription.insertNewObject(forEntityName: EntityName.messageBlock, into: context)
        if !row.isInserted || row.value(forKey: "clientMessageID") != nil {
            guard row.value(forKey: "clientMessageID") as? UUID == clientMessageID,
                  row.value(forKey: "threadID") as? UUID == threadID else {
                throw ChatStorageError.mismatchedThread
            }
        }
        var block = block
        let localRevision = row.value(forKey: "revision") as? Int64
        if !row.isInserted, let localRevision, localRevision == block.revision {
            if markPendingForSync {
                if let snapshot = blockRowSnapshot(from: row),
                   ChatMessageBlockCodec.decodeBlock(from: snapshot) == block { return false }
                guard localRevision < Int64.max else { return false }
                block = block.replacingPayload(block.payload, status: block.status,
                                               revision: localRevision + 1, updatedAt: block.updatedAt)
            } else if row.value(forKey: "isPendingSync") as? Bool == true {
                return false
            }
        }
        let localStatusRaw = row.value(forKey: "status") as? String
        let localStatus = localStatusRaw.flatMap(ChatMessageBlockStatus.init(rawValue:))

        let shouldPromotePendingFromLocal = Self.shouldPromotePendingFromLocal(
            localStatus: localStatus,
            incoming: block
        )
        if let localRevision, localRevision > block.revision, shouldPromotePendingFromLocal == false {
            return false
        }
        if localStatus == .ready, block.status == .pending {
            let allowPendingOverEmptyReady = block.kind == .structuredHealthCards
                && Self.localStructuredHealthCardsHasDisplayableContent(row: row) == false
            if allowPendingOverEmptyReady == false {
                return false
            }
        }
        if let localRevision,
           localRevision == block.revision,
           localStatus == block.status,
           block.status == .pending {
            return false
        }

        row.setValue(block.id, forKey: "id")
        row.setValue(ownerAccountID, forKey: Field.ownerAccountID)
        row.setValue(threadID, forKey: "threadID")
        row.setValue(clientMessageID, forKey: "clientMessageID")
        row.setValue(block.kind.rawValue, forKey: "kind")
        row.setValue(block.status.rawValue, forKey: "status")
        row.setValue(block.revision, forKey: "revision")
        row.setValue(block.orderKey, forKey: "orderKey")
        row.setValue(block.toolCallID, forKey: "toolCallID")
        row.setValue(block.parentToolCallID, forKey: "parentToolCallID")
        row.setValue(block.parentBlockID, forKey: "parentBlockID")
        row.setValue(block.nodeRole.rawValue, forKey: "nodeRole")
        row.setValue(try? JSONEncoder.default.encode(block.anchor), forKey: "anchorData")
        row.setValue(try ChatMessageBlockCodec.encode(block), forKey: "payloadData")
        row.setValue(block.createdAt, forKey: "createdAt")
        row.setValue(block.updatedAt, forKey: "updatedAt")
        if markPendingForSync {
            row.setValue(true, forKey: "isPendingSync")
        } else if let localRevision, block.revision > localRevision {
            row.setValue(false, forKey: "isPendingSync")
        }
        return true
    }

    /// 本地 pending 仅在有实质结果（或失败）时被 ready 覆盖；避免空 ready 抢在异步抽取前清掉等待态。
    private nonisolated static func shouldPromotePendingFromLocal(
        localStatus: ChatMessageBlockStatus?,
        incoming: ChatMessageBlock
    ) -> Bool {
        guard localStatus == .pending else { return false }
        switch incoming.status {
        case .failed:
            return true
        case .ready:
            if incoming.kind == .structuredHealthCards {
                return incoming.structuredHealthCards?.hasDisplayableCards ?? false
            }
            return true
        default:
            return false
        }
    }

    private nonisolated static func localStructuredHealthCardsHasDisplayableContent(row: NSManagedObject) -> Bool {
        guard let data = row.value(forKey: "payloadData") as? Data,
              let decoded = ChatMessageBlockCodec.decode(data),
              decoded.kind == .structuredHealthCards else {
            return false
        }
        return decoded.structuredHealthCards?.hasDisplayableCards ?? false
    }
}
