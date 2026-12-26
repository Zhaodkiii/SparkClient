import Foundation

/// Pending records stay durable across process death. The transport never marks
/// an assistant as generating, nor does an upload advance an inbound cursor.
struct ChatOutboxPipeline: Sendable {
    let repository: any ChatReplicaStore
    let remoteAPI: SparkChatRemoteAPI

    func pushThread(threadID: UUID, accountID: Int64) async throws {
        guard let thread = await repository.loadThread(id: threadID), !thread.isDeleted else { return }
        try await checkAccount(accountID)
        let result = try await remoteAPI.pushThreads([Self.toRemoteThread(thread)])
        guard result.count == 1, let accepted = result.first, accepted.threadID == threadID, accepted.syncSeq != nil || thread.syncSequence == nil,
              let updated = ChatSyncEngineDTOMapper.toDomainThread(accepted) else {
            throw SparkNetworkError.invalidResponse
        }
        try Task.checkCancellation()
        try await repository.acknowledgeThreadUpload(thread, remote: updated, accountID: accountID)
    }

    func drain(accountID: Int64) async throws {
        while true {
            let deletions = await repository.loadPendingThreadDeletionIDs(limit: 50)
            if !deletions.isEmpty {
                try await checkAccount(accountID)
                let accepted = try await remoteAPI.deleteThreads(threadIDs: deletions)
                try await checkAccount(accountID)
                let confirmed = Set(accepted).intersection(deletions)
                try await repository.removePendingThreadDeletionIDs(Array(confirmed), accountID: accountID)
                guard confirmed.count == deletions.count else { throw SparkNetworkError.invalidResponse }
            }
            let messages = await repository.loadOutboxMessages(limit: 50)
            if !messages.isEmpty {
                try await send(messages, accountID: accountID)
            }
            let blocks = await repository.loadPendingMessageBlocks(limit: 100)
            if !blocks.isEmpty {
                try await send(blocks, accountID: accountID)
            }
            guard deletions.count == 50 || messages.count == 50 || blocks.count == 100 else { return }
            try Task.checkCancellation()
            await Task.yield()
        }
    }

    private func send(_ messages: [ChatMessage], accountID: Int64) async throws {
        var threads: [UUID: ChatThread] = [:]
        for id in Set(messages.map(\.threadID)) {
            threads[id] = await repository.loadThread(id: id)
        }
        let outgoing = messages.filter { threads[$0.threadID]?.isDeleted == false }
        guard !outgoing.isEmpty else { throw SparkNetworkError.invalidResponse }
        let payload = outgoing.map { message in
            let thread = threads[message.threadID]
            return ChatRemoteMessageDTO(
                threadId: message.threadID, role: message.role.rawValue, blocks: message.isTombstone ? [] : message.blocks,
                clientMessageId: message.clientMessageID, serverMessageId: message.serverMessageID,
                deliveryState: message.deliveryState.rawValue, createdAt: message.createdAt,
                serverUpdatedAt: message.serverUpdatedAt, tombstone: message.isTombstone,
                threadCurrentModelName: thread?.currentModelName, threadTemperature: thread?.temperature,
                threadTopP: thread?.topP, threadMaxTokens: thread?.maxTokens, threadMaxMessages: thread?.maxMessages,
                threadRolePrompt: thread?.rolePrompt, threadSystemPrompt: nil, modelName: message.modelName
            )
        }
        try await checkAccount(accountID)
        let ack: ChatPushAckResponse
        do {
            ack = try await remoteAPI.push(messages: payload)
        } catch SparkNetworkError.httpError(let code, let backend, _) where
                    [400, 409, 413, 422].contains(code) && backend?.msg != "thread_deleted" {
            // A malformed historical row must not poison the rest of a batch.
            try await checkAccount(accountID)
            if outgoing.count == 1 {
                if outgoing[0].isTombstone { throw SparkNetworkError.invalidResponse }
                await repository.updateMessageDeliveryState(clientMessageID: outgoing[0].clientMessageID, state: .failed)
            } else {
                let mid = outgoing.count / 2
                try await send(Array(outgoing[..<mid]), accountID: accountID)
                try await send(Array(outgoing[mid...]), accountID: accountID)
            }
            return
        }
        try Task.checkCancellation()
        guard ack.acceptedBlockUpdates.isEmpty, ack.acceptedMessages.count == outgoing.count,
              ack.acceptedMessages.allSatisfy({ $0.syncSequence != nil }) ||
                (outgoing.allSatisfy({ $0.syncSequence == nil }) && ack.acceptedMessages.allSatisfy({ $0.syncSequence == nil })),
              Set(ack.acceptedMessages.map(\.clientMessageId)) == Set(outgoing.map(\.clientMessageID)) else {
            throw SparkNetworkError.invalidResponse
        }
        try await repository.acknowledgeUploads(messages: outgoing, blocks: [], ack: ack, accountID: accountID)
    }

    private func send(_ blocks: [ChatPendingMessageBlock], accountID: Int64) async throws {
        let payload = blocks.map {
            ChatRemoteMessageBlockUpdateDTO(threadId: $0.threadID, clientMessageId: $0.clientMessageID, block: $0.block)
        }
        try await checkAccount(accountID)
        do {
            let ack = try await remoteAPI.pushBlockUpdates(payload)
            try Task.checkCancellation()
            guard ack.acceptedMessages.isEmpty, ack.acceptedBlockUpdates.count == blocks.count,
                  ack.acceptedBlockUpdates.allSatisfy({ $0.syncSequence != nil }) || ack.acceptedBlockUpdates.allSatisfy({ $0.syncSequence == nil }),
                  Dictionary(grouping: ack.acceptedBlockUpdates, by: \.clientMessageId).mapValues({ Set($0.map(\.blockId)) })
                    == Dictionary(grouping: blocks, by: \.clientMessageID).mapValues({ Set($0.map(\.block.id)) }) else {
                throw SparkNetworkError.invalidResponse
            }
            try await repository.acknowledgeUploads(messages: [], blocks: blocks, ack: ack, accountID: accountID)
        } catch {
            if let id = Self.detailID(error, message: "message_not_found", field: "client_message_id"),
               blocks.contains(where: { $0.clientMessageID == id }) {
                try await checkAccount(accountID)
                await repository.updateMessageDeliveryState(clientMessageID: id, state: .pending)
            }
            throw error
        }
    }

    private func checkAccount(_ expected: Int64) async throws {
        guard await repository.currentChatAccountID() == expected else { throw CancellationError() }
        try Task.checkCancellation()
    }

    nonisolated static func detailID(_ error: Error, message: String, field: String) -> UUID? {
        guard case SparkNetworkError.httpError(_, let backend, _) = error,
              backend?.msg == message, let data = backend?.data,
              case .object(let fields) = data, case .string(let raw)? = fields[field] else { return nil }
        return UUID(uuidString: raw)
    }

    private static func toRemoteThread(_ thread: ChatThread) -> ChatRemoteThreadDTO {
        ChatRemoteThreadDTO(
            threadID: thread.id,
            title: thread.title,
            scenario: thread.scenario.rawValue,
            patientID: nil,
            memberID: thread.memberID,
            isDeleted: thread.isDeleted,
            deletedAt: thread.deletedAt,
            updatedAt: thread.updatedAt,
            serverUpdatedAt: thread.serverUpdatedAt ?? thread.updatedAt,
            imageDeliveryModeRaw: thread.imageDeliveryModeRaw,
            iconName: thread.iconName,
            iconColorName: thread.iconColorName,
            isPinned: thread.isPinned,
            pinnedAt: thread.pinnedAt,
            currentModelName: thread.currentModelName,
            temperature: thread.temperature,
            topP: thread.topP,
            maxTokens: thread.maxTokens,
            maxMessages: thread.maxMessages,
            rolePrompt: thread.rolePrompt
        )
    }
}
