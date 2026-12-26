#if canImport(XCTest)
import Foundation
import XCTest

nonisolated final class ChatStorageTransactionTests: XCTestCase {
    @MainActor private func fixture() async throws -> (CoreDataChatStore, ChatThread) {
        let session = SessionSnapshotStore(userDefaults: UserDefaults(suiteName: UUID().uuidString)!)
        try await session.save(UserSession(accountID: 7, email: "", displayName: "test", signedInAt: Date()))
        let store = CoreDataChatStore(coreDataStack: CoreDataStack(inMemory: true), snapshotStore: session)
        let thread = try await store.createThread(memberID: nil, title: "test")
        return (store, thread)
    }

    @MainActor func testPageRollbackAndAccountIsolation() async throws {
        let anonymous = CoreDataChatStore(coreDataStack: CoreDataStack(inMemory: true),
                                          snapshotStore: SessionSnapshotStore(userDefaults: UserDefaults(suiteName: UUID().uuidString)!))
        do {
            _ = try await anonymous.createThread(memberID: nil, title: "anonymous")
            XCTFail("Should not return a thread that could not be persisted")
        } catch ChatDatabaseKernelError.notAuthenticated {}

        let (store, thread) = try await fixture()
        let first = ChatMessage(threadID: thread.id, role: .assistant,
                                blocks: [ChatMessageBlock(kind: .text, text: "first")], deliveryState: .sent)
        let cursor = ChatSyncCursor(value: "1-opaque")
        try await store.commitRemoteMessages([first], threadID: thread.id, cursor: cursor, accountID: 7,
                                             history: ChatHistoryBoundary(before: "h1"))
        let second = ChatMessage(threadID: thread.id, role: .assistant,
                                 blocks: [ChatMessageBlock(kind: .text, text: "second")], deliveryState: .sent)
        // This would steal the first message's block. Reject the whole page, including the valid row.
        let collision = ChatMessage(threadID: thread.id, role: .assistant, blocks: first.blocks, deliveryState: .sent)
        do {
            try await store.commitRemoteMessages([second, collision], threadID: thread.id,
                                                 cursor: ChatSyncCursor(value: "bad"), accountID: 7,
                                                 history: ChatHistoryBoundary(before: "h2"))
            XCTFail("Expected a block owner mismatch")
        } catch ChatStorageError.mismatchedThread {}
        do {
            try await store.commitRemoteMessages([second], threadID: thread.id,
                                                 cursor: ChatSyncCursor(value: "foreign"), accountID: 8)
            XCTFail("Expected account rejection")
        } catch ChatStorageError.staleAccount {}
        try await store.commitRemoteMessages([second], threadID: thread.id, cursor: nil, accountID: 7,
                                             history: ChatHistoryBoundary(before: "h0", expectedBefore: "stale"))
        let messages = await store.loadMessages(threadID: thread.id)
        let savedCursor = await store.loadMessageSyncCursor(for: thread.id)
        XCTAssertEqual(messages.map(\.clientMessageID), [first.clientMessageID])
        XCTAssertEqual(savedCursor?.value, cursor.value)
        let history = await store.loadChatHistoryBefore(threadID: thread.id)
        XCTAssertEqual(history, "h1")
    }

    @MainActor func testBidirectionalWindowAndThreadIndex() async throws {
        let (store, thread) = try await fixture()
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let ids = (0..<7).map { _ in UUID() }.sorted { $0.uuidString < $1.uuidString }
        let rows = ids.enumerated().map { index, id in
            ChatMessage(threadID: thread.id, role: index == 6 ? .user : .assistant,
                        blocks: [ChatMessageBlock(kind: .text, text: "row \(index)")],
                        clientMessageID: id, deliveryState: .sent, createdAt: date, serverUpdatedAt: date, syncSequence: 5)
        }
        try await store.commitRemoteMessages(Array(rows.reversed()), threadID: thread.id, cursor: nil, accountID: 7)
        let before = await store.loadMessages(threadID: thread.id, limit: 2, before: date, beforeClientMessageID: ids[3])
        let after = await store.loadMessages(threadID: thread.id, limit: 2, after: date, afterClientMessageID: ids[3])
        let empty = await store.loadMessages(threadID: thread.id, limit: 0)
        XCTAssertEqual(before.map(\.clientMessageID), Array(ids[1...2]))
        XCTAssertEqual(after.map(\.clientMessageID), Array(ids[4...5]))
        XCTAssertTrue(empty.isEmpty)
        let anchor = await store.historyAnchor(threadID: thread.id, through: date, excluding: Array(ids.suffix(4)))
        XCTAssertEqual(anchor?.id, ids[2])
        XCTAssertEqual(anchor?.date, date)

        let outdated = ChatMessage(threadID: thread.id, role: .user, blocks: [], clientMessageID: ids[6],
                                   deliveryState: .sent, createdAt: date, serverUpdatedAt: Date(), syncSequence: 4)
        try await store.commitRemoteMessages([outdated], threadID: thread.id, cursor: nil, accountID: 7)
        let snapshot = await store.loadMessages(clientMessageIDs: [ids[6]])
        XCTAssertEqual(snapshot.first?.syncSequence, 5)
        _ = try await store.createThread(memberID: nil, title: "empty")
        let items = await store.loadThreadListItems()
        XCTAssertEqual(items.count, 2)
        let item = items.first { $0.id == thread.id }
        XCTAssertEqual(item?.latestMessagePreview, "row 6")
        XCTAssertTrue(item?.hasUserMessage == true)
        try await store.softDeleteMessage(clientMessageID: ids[6])
        let updated = await store.loadThreadListItem(threadID: thread.id)
        XCTAssertEqual(updated?.latestMessagePreview, "row 5")
        XCTAssertTrue(updated?.hasUserMessage == false)
    }

    @MainActor func testClearReplaysAndOutboxDoNotResurrectMessages() async throws {
        let (store, thread) = try await fixture()
        let now = Date()
        let first = ChatMessage(threadID: thread.id, role: .user, blocks: [], createdAt: now.addingTimeInterval(-1))
        let later = ChatMessage(threadID: thread.id, role: .user, blocks: [], createdAt: now.addingTimeInterval(1))
        _ = try await store.appendMessage(first)
        do {
            _ = try await store.appendMessage(first)
            XCTFail("Expected a duplicate local identity to be rejected")
        } catch ChatStorageError.duplicateMessage {}
        _ = try await store.appendMessage(later)
        try await store.applyRemoteHistoryClear(threadID: thread.id, through: now, accountID: 7)
        let unseen = ChatMessage(threadID: thread.id, role: .assistant, blocks: [], deliveryState: .sent, createdAt: now)
        try await store.commitRemoteMessages([first, unseen], threadID: thread.id, cursor: nil, accountID: 7)
        let visible = await store.loadMessages(threadID: thread.id)
        let pending = await store.loadOutboxMessages(limit: 10)
        XCTAssertEqual(visible.map(\.clientMessageID), [later.clientMessageID])
        XCTAssertEqual(pending.map(\.clientMessageID), [later.clientMessageID])
        await store.softDeleteThread(id: thread.id)
        try await store.commitRemoteThreads([thread], cursor: nil, accountID: 7)
        let remaining = await store.loadOutboxMessages(limit: 10)
        XCTAssertTrue(remaining.isEmpty)
        do {
            try await store.removePendingThreadDeletionIDs([thread.id], accountID: 8)
            XCTFail("A receipt from another account must not clear deletion markers")
        } catch ChatStorageError.staleAccount {}
        let queued = await store.loadPendingThreadDeletionIDs()
        XCTAssertEqual(queued, [thread.id])
    }

    @MainActor func testMessageDeletionSurvivesOldReceiptAndReplay() async throws {
        let (store, thread) = try await fixture()
        let row = ChatMessage(threadID: thread.id, role: .user,
                              blocks: [ChatMessageBlock(kind: .text, text: "private")])
        _ = try await store.appendMessage(row)
        try await store.softDeleteMessage(clientMessageID: row.clientMessageID)
        let ack = ChatPushAckResponse(acceptedMessages: [
            ChatPushAcceptedMessageDTO(clientMessageId: row.clientMessageID, serverMessageId: "remote", serverUpdatedAt: Date())
        ], acceptedBlockUpdates: [])
        try await store.acknowledgeUploads(messages: [row], blocks: [], ack: ack, accountID: 7)
        let pending = await store.loadOutboxMessages(limit: 20)
        XCTAssertEqual(pending.count, 1)
        XCTAssertTrue(pending.first?.isTombstone == true)
        try await store.acknowledgeUploads(messages: pending, blocks: [], ack: ack, accountID: 7)
        try await store.commitRemoteMessages([row], threadID: thread.id, cursor: nil, accountID: 7)
        let visible = await store.loadMessages(threadID: thread.id)
        let remaining = await store.loadOutboxMessages(limit: 20)
        XCTAssertTrue(visible.isEmpty && remaining.isEmpty)
    }

    @MainActor func testAcknowledgementCannotEraseNewEdit() async throws {
        let (store, thread) = try await fixture()
        let block = ChatMessageBlock(kind: .text, text: "v1")
        let message = ChatMessage(threadID: thread.id, role: .user, blocks: [block])
        _ = try await store.appendMessage(message)
        let edit = ChatMessageBlock(id: block.id, kind: .text, text: "v2")
        _ = await store.upsertMessageBlock(clientMessageID: message.clientMessageID, block: edit, markPendingForSync: true)
        let ack = ChatPushAckResponse(acceptedMessages: [
            ChatPushAcceptedMessageDTO(clientMessageId: message.clientMessageID, serverMessageId: "server", serverUpdatedAt: Date())
        ], acceptedBlockUpdates: [])
        try await store.acknowledgeUploads(messages: [message], blocks: [], ack: ack, accountID: 7)
        let outstanding = await store.loadPendingMessageBlocks(limit: 10)
        XCTAssertEqual(outstanding.count, 1)
        XCTAssertEqual(outstanding.first?.block.text, "v2")
        XCTAssertEqual(outstanding.first?.block.revision, block.revision + 1)
    }
}
#endif
