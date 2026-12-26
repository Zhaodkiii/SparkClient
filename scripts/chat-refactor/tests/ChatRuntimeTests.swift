import Foundation
import Combine
@testable import SparkClient

func XCTFail(_ message: String) { fatalError(message) }
func XCTAssertTrue(_ value: Bool) { precondition(value) }
func XCTAssertEqual<T: Equatable>(_ lhs: T, _ rhs: T, line: UInt = #line) {
    precondition(lhs == rhs, "Mismatch at line \(line)")
}

@main
struct ChatRuntimeTests {
    @MainActor static func main() async throws {
        if CommandLine.arguments.count == 3 {
            try await wire(mode: CommandLine.arguments[1], dir: URL(fileURLWithPath: CommandLine.arguments[2]))
            return
        }
        try consultationScope()
        let oldAnswer = Data(#"{"question_id":"range","selected_option_i_ds":["today"]}"#.utf8)
        let answerRow = try JSONDecoder.chatRemote.decode(ToolQuestionResponse.self, from: oldAnswer)
        precondition(answerRow.questionID == "range" && answerRow.selectedOptionIDs == ["today"])
        let canonical = try JSONEncoder.chatRemote.encode(answerRow)
        precondition(String(decoding: canonical, as: UTF8.self).contains("selected_option_ids"))
        let fixtures = ContentCardFixtures.make() + InteractionCardFixtures.make() + HealthCardFixtures.make()
        var bad: [String] = []
        for block in fixtures {
            let data = try ChatMessageBlockCodec.encode(block)
            do {
                let decoded = try JSONDecoder.chatRemote.decode(ChatMessageBlock.self, from: data)
                let encoded = try ChatMessageBlockCodec.encode(decoded)
                if !(try JSONSerialization.jsonObject(with: data) as! NSDictionary).isEqual(try JSONSerialization.jsonObject(with: encoded)) {
                    bad.append("\(block.kind) changed")
                }
            } catch {
                bad.append("\(block.kind) \(CodableDiagnostics.describe(error))")
            }
        }
        precondition(bad.isEmpty, bad.joined(separator: " / "))
        print("PASS production storage codec, all card fixtures")
        let trace = ChatMessageBlock(kind: .tool, text: "internal tool status")
        let thought = ChatMessageBlock(kind: .deepThought, text: "private reasoning")
        let answer = ChatMessageBlock(kind: .text, text: "visible answer")
        for (blocks, expected) in [([trace, thought, answer], "visible answer"), ([trace, thought], "")] {
            let row = ChatMessage(threadID: UUID(), role: .assistant, blocks: blocks, createdAt: Date())
            precondition(ChatOrchestrator.historyText(row) == expected)
        }
        print("PASS model history excludes internal tool and reasoning blocks")
        let reading = TaskIntentExtraction.ruleBased(from: "读书 8 分钟")
        precondition(reading.supportedTaskType(explicit: nil) == nil)
        let walk = TaskIntentExtraction.ruleBased(from: "步行8分钟")
        precondition(walk.supportedTaskType(explicit: nil) == .exercise && walk.durationMinutes == 8)
        precondition(TaskIntentExtraction.ruleBased(from: "步行 8000 步").durationMinutes == nil)
        let diet = TaskIntentExtraction.ruleBased(from: "饮食 400 千卡")
        precondition(diet.calories == 400 && diet.durationMinutes == nil)
        print("PASS unknown tasks stay unclassified, steps, duration and energy are distinct")
        precondition(walk.exerciseIntensity == "unspecified" && diet.mealType == "unspecified")
        let formatted = TaskDisplayMapping.previewTitle("walk 8 minutes", type: .exercise)
        precondition(formatted.hasPrefix(TaskDisplayMapping.exerciseType("walking")) && formatted.contains("8"))
        precondition(TaskDisplayMapping.previewTitle("Walk in the park", type: .exercise) == "Walk in the park")
        let tests = ChatStorageTransactionTests()
        try await tests.testPageRollbackAndAccountIsolation()
        try await tests.testBidirectionalWindowAndThreadIndex()
        try await tests.testClearReplaysAndOutboxDoNotResurrectMessages()
        try await tests.testAcknowledgementCannotEraseNewEdit()
        try await tests.testMessageDeletionSurvivesOldReceiptAndReplay()
        print("PASS storage transactions, account isolation, cutoff, ACK races")
        try await runLifecycle()
        try await localTimeline()
        try await changes()
        streams()
        scroll()
        timeline()
        print("PASS notification coalescing, SSE, scroll anchoring, streaming isolation and account switch")
    }

    @MainActor static func consultationScope() throws {
        let store = ChatStateStore()
        let first = UUID(), second = UUID()
        store.setDraft("保留草稿", for: first)
        store.setConsultationMode(.report, for: first)
        store.setConsultationMode(.medicine, for: second)
        let draft = store.composerDraft(for: first)
        XCTAssertEqual(draft.consultationMode, .report)
        XCTAssertTrue(draft.consultationMode?.question(draft.text).hasSuffix(draft.text) == true)
        store.consumeDraft(for: first)
        XCTAssertEqual(store.composerDraft(for: first).consultationMode, nil)
        XCTAssertEqual(store.composerDraft(for: second).consultationMode, .medicine)
        XCTAssertEqual(store.draft(for: second), "")
        store.restoreUnsent(draft, for: first)
        XCTAssertEqual(store.composerDraft(for: first), draft)
        let input = ChatOrchestratorInferenceOptions.default
        let limited = input.scopedToConsultation(memberID: nil)
        XCTAssertTrue(!limited.useKnowledgeBag)
        guard let allowed = limited.allowedToolNames else { fatalError("Missing tool restrictions") }
        XCTAssertTrue(allowed.contains(SparkToolName.searchOnline.rawValue))
        XCTAssertTrue(!allowed.contains(SparkToolName.saveMemory.rawValue))
        XCTAssertTrue(!allowed.contains(SparkToolName.retrieveMemory.rawValue))
        XCTAssertTrue(!allowed.contains(SparkToolName.queryMemberProfile.rawValue))
        XCTAssertEqual(input.scopedToConsultation(memberID: 11), input)
        var noWeb = input
        noWeb.useWebSearch = false
        XCTAssertTrue(!noWeb.scopedToConsultation(memberID: nil).useTools)
        var tools = input
        tools.allowedToolNames = [SparkToolName.retrieveMemory.rawValue]
        XCTAssertTrue(!tools.scopedToConsultation(memberID: nil).useTools)
        print("PASS consultation mode isolation, draft restoration, member-free policy and tool restrictions")
    }

    @MainActor static func wire(mode: String, dir: URL) async throws {
        struct Request: Codable { let messages: [ChatRemoteMessageDTO] }
        func data(_ name: String) throws -> Data {
            try Data(contentsOf: dir.appendingPathComponent(name))
        }
        if mode == "emit" {
            let thread = UUID()
            let fixtures = ContentCardFixtures.make() + InteractionCardFixtures.make() + HealthCardFixtures.make()
            let rows = (0..<45).map { i in
                let block = i < fixtures.count ? fixtures[i] : ChatMessageBlock(kind: .text, text: "消息 \(i)")
                return ChatRemoteMessageDTO(threadId: thread, role: i < fixtures.count ? "assistant" : "user",
                    blocks: [block],
                    clientMessageId: UUID(), serverMessageId: nil, deliveryState: "pending",
                    createdAt: Date(timeIntervalSince1970: 1_760_000_000.125 + Double(i)),
                    serverUpdatedAt: nil, tombstone: false, threadCurrentModelName: nil, threadTemperature: nil,
                    threadTopP: nil, threadMaxTokens: nil, threadMaxMessages: nil, threadRolePrompt: nil,
                    threadSystemPrompt: nil, modelName: "user")
            }
            try JSONEncoder.chatRemote.encode(Request(messages: rows)).write(to: dir.appendingPathComponent("push.json"))
            return
        }
        let decoder = JSONDecoder.chatRemote
        let ack = try decoder.decode(ChatPushAckResponse.self, from: data("ack.json"))
        let page = try decoder.decode(ChatRemotePullResult.self, from: data("latest.json"))
        let older = try decoder.decode(ChatRemotePullResult.self, from: data("older.json"))
        let changes = try decoder.decode(ChatRemotePullResult.self, from: data("changes.json"))
        let threads = try decoder.decode(ChatRemoteThreadPullResult.self, from: data("threads.json"))
        precondition(ack.acceptedMessages.count == 45 && page.historySupported == true && page.before != nil)
        precondition(page.hasMore && !older.hasMore && page.cursor?.hasPrefix("v3:") == true)
        let rows = (older.messages + page.messages).compactMap(ChatSyncEngineDTOMapper.toDomain)
        precondition(rows.count == 45 && Set(rows.map(\.clientMessageID)).count == 45)
        precondition(rows.allSatisfy { ($0.syncSequence ?? 0) > 0 })
        let expected = try decoder.decode(Request.self, from: data("push.json")).messages
        for (i, message) in rows.enumerated() {
            precondition(message.deliveryState == .sent)
            precondition(message.blocks == expected[i].blocks, "Wire changed row \(i)")
        }
        precondition(changes.messages.count == 1 && changes.messages[0].tombstone)
        let thread = threads.threads.compactMap(ChatSyncEngineDTOMapper.toDomainThread)
        precondition(thread.first?.id == rows[0].threadID && threads.threads.first?.clearedThrough != nil)
        let initial = try decoder.decode(ChatRemoteThreadPullResult.self, from: data("initial.json"))
        precondition(ack.acceptedMessages.allSatisfy { ($0.syncSequence ?? 0) > 0 })
        let session = SessionSnapshotStore(userDefaults: UserDefaults(suiteName: UUID().uuidString)!)
        try await session.save(UserSession(accountID: 91, email: "", displayName: "test", signedInAt: Date()))
        let store = CoreDataChatStore(coreDataStack: CoreDataStack(inMemory: true), snapshotStore: session)
        let id = rows[0].threadID
        try await store.commitRemoteThreads(initial.threads.compactMap(ChatSyncEngineDTOMapper.toDomainThread),
                                            cursor: ChatSyncCursor(value: initial.cursor!), accountID: 91)
        try await store.commitRemoteMessages(Array(rows.suffix(40)), threadID: id,
                                             cursor: ChatSyncCursor(value: page.cursor!), accountID: 91,
                                             history: ChatHistoryBoundary(before: page.before))
        try await store.commitRemoteMessages(Array(rows.prefix(5)), threadID: id, cursor: nil, accountID: 91)
        let saved = await store.loadMessages(threadID: id, limit: 50)
        precondition(saved.map(\.clientMessageID) == rows.map(\.clientMessageID))
        for (i, message) in saved.enumerated() {
            precondition(message.blocks.map(\.payload) == rows[i].blocks.map(\.payload), "Storage changed row \(i)")
        }
        print("PASS 36 card kinds across Django and Core Data")
        try await store.commitRemoteMessages(changes.messages.compactMap(ChatSyncEngineDTOMapper.toDomain),
                                             threadID: id, cursor: ChatSyncCursor(value: changes.cursor!), accountID: 91)
        try await store.commitRemoteMessages([rows[44]], threadID: id, cursor: nil, accountID: 91)
        let remaining = await store.loadMessages(threadID: id, limit: 50)
        precondition(remaining.count == 44)
        try await store.commitRemoteThreads(thread, cursor: ChatSyncCursor(value: threads.cursor!), accountID: 91)
        try await store.commitRemoteMessages(rows, threadID: id, cursor: nil, accountID: 91)
        let cleared = await store.loadMessages(threadID: id, limit: 50)
        precondition(cleared.isEmpty)
        print("PASS iOS → Django → iOS Core Data, 45 messages, v3 ACK, latest, before, tombstone, clear and replay")
    }

    @MainActor static func runLifecycle() async throws {
        let session = SessionSnapshotStore(userDefaults: UserDefaults(suiteName: UUID().uuidString)!)
        try await session.save(UserSession(accountID: 17, email: "", displayName: "test", signedInAt: Date()))
        let store = CoreDataChatStore(coreDataStack: CoreDataStack(inMemory: true), snapshotStore: session)
        let actor = MessageRunActor(repository: store)
        let thread = try await store.createThread(memberID: nil, title: "isolated")
        let state = ChatStateStore()
        let run = ChatGeneration(thread.id)
        state.begin(run)
        let sink: ChatLiveSink = { blocks in state.renderLive(blocks, for: run) }
        let row = try await ChatRunScope.$sink.withValue(sink) {
            try await actor.startAssistantMessage(threadID: thread.id, assistantClientMessageID: run.id,
                                                   modelName: "offline", priceTier: 0)
        }
        state.integrate([row], threadID: thread.id)
        for index in 1...100 {
            let delta = ChatAssistantPartialDelta(answer: String(repeating: "字", count: index), reasoning: nil,
                kind: .text, toolName: nil, toolContent: nil, toolArguments: nil,
                toolInvocationArguments: nil, toolCallID: nil, toolPhase: nil)
            await actor.apply(.assistantPartial(delta, assistantClientMessageID: run.id))
            if index == 80 { try await Task.sleep(for: .milliseconds(150)) }
        }
        precondition((run.live.message?.blocks.first?.text?.count ?? 0) >= 80)
        let didFinish = await actor.finalizeInterruptedAssistantMessage(
            statusCard: ChatAssistantStatusCardPayload(type: .interrupted, message: "stopped"),
            assistantClientMessageID: run.id)
        precondition(didFinish)
        let saved = await store.loadMessages(clientMessageIDs: [run.id])
        precondition(saved.count == 1 && saved[0].deliveryState == .failed)
        precondition(saved[0].blocks.contains { $0.kind == .text && $0.text?.count == 100 })
        precondition(saved[0].blocks.contains { $0.kind == .assistantStatusCard })
        print("PASS real run actor and Core Data preserved latest text on interruption")
    }

    @MainActor static func changes() async throws {
        let queue = ChatLoadCoordinator()
        let a = UUID(), b = UUID(), first = UUID(), second = UUID()
        let feed = ChatCommitFeed()
        var stream = feed.subscribe().makeAsyncIterator()
        var secondStream = feed.subscribe().makeAsyncIterator()
        ChatCommitFeed().publish(.genericThreadsChanged)
        for thread in [a, b] {
            feed.publish(.init(threadID: thread, kind: .messagesMerged, affectedClientMessageIDs: [first], affectsThreadList: true))
        }
        for thread in [a, b] {
            let one = await stream.next(), two = await secondStream.next()
            precondition(one?.threadID == thread && two?.threadID == thread)
        }
        var batches: [Set<UUID>?] = []
        for id in [first, second, first] {
            queue.schedule(threadID: a, ids: [id]) { ids in
                batches.append(ids)
                if batches.count == 1 {
                    queue.schedule(threadID: a, ids: [first]) { _ in }
                    try? await Task.sleep(for: .milliseconds(5))
                }
            }
        }
        try await Task.sleep(for: .milliseconds(200))
        precondition(batches == [[first, second], [first]])
        queue.schedule(threadID: a, ids: [first]) { _ in fatalError("obsolete read") }
        queue.schedule(threadID: b, ids: []) { batches.append($0) }
        queue.schedule(threadID: b, ids: [second]) { batches.append($0) }
        try await Task.sleep(for: .milliseconds(120))
        precondition(batches.count == 3 && batches[2] == nil)
    }

    static func streams() {
        var reader = CompletionLineReader()
        precondition(reader.consume(":keepalive") == .skip)
        let json = #"{"delta":"keep data: intact"}"#
        for i in 0..<10_000 {
            let prefix = i.isMultiple(of: 2) ? "data:" : "data: "
            precondition(reader.consume(prefix + json) == .data(Data(json.utf8)))
        }
        precondition(reader.fallback.isEmpty && !reader.complete(finishReason: nil))
        precondition(reader.complete(finishReason: "stop"))
        precondition(reader.consume("data:[DONE]") == .done && reader.complete(finishReason: nil))
        var plain = CompletionLineReader()
        _ = plain.consume(json)
        precondition(!plain.isStream && plain.fallback == Data((json + "\n").utf8))
    }

    @MainActor static func scroll() {
        let policy = ChatSwiftUIScrollAnchorPolicy()
        func frame(_ generation: UInt64, _ request: UInt64 = 0) -> ChatSwiftUIConversationFrame {
            ChatSwiftUIConversationFrame(hasMessages: true,
                scrollToBottomRequestGeneration: request, generation: generation)
        }
        policy.reset(to: frame(0), layoutGeneration: 0, reason: .firstOpen)
        precondition(policy.shouldScrollToBottom(frame: frame(0), layoutGeneration: 0))
        policy.markUserInteraction()
        for i in 1...200 {
            precondition(!policy.shouldScrollToBottom(frame: frame(UInt64(i)),
                                                      layoutGeneration: UInt64(i)))
        }
        precondition(policy.shouldScrollToBottom(frame: frame(201, 1), layoutGeneration: 201))
        precondition(!policy.hasUserInteractedSinceOpen)
    }

    @MainActor static func timeline() {
        let state = ChatStateStore()
        let a = ChatGeneration(UUID()), b = ChatGeneration(UUID())
        state.setSelectedThreadID(a.threadID)
        state.begin(a)
        let timestamp = Date(timeIntervalSince1970: 1_740_000_000)
        let rows = (0..<10_000).map { _ in
            ChatMessage(threadID: a.threadID, role: .user, blocks: [], createdAt: timestamp)
        }
        var window = ChatMessageWindow()
        let ordered = rows.sorted { ChatMessageWindow.precedes($0, $1) }
        let ids = ordered.map(\.clientMessageID)
        let limit = ChatMessageWindow.capacity
        let step = ChatMessageWindow.pageSize
        var start = rows.count - ChatMessageWindow.initialNewestLimit
        window.replace(Array(ordered[start...]), earlier: true)
        while window.hasEarlier {
            let next = max(0, start - step)
            window.apply(Array(ordered[next..<start]), direction: .earlier, hasMore: next > 0)
            start = next
            precondition(window.rows.map(\.clientMessageID) == Array(ids.dropFirst(start).prefix(limit)))
        }
        precondition(start == 0 && window.hasLater)
        window.apply([ordered.last!], retainViewport: true)
        precondition(window.rows.map(\.clientMessageID) == Array(ids.prefix(limit)))
        var end = window.rows.count
        while window.hasLater {
            let next = min(rows.count, end + step)
            window.apply(Array(ordered[end..<next]), direction: .later, hasMore: next < rows.count)
            end = next
            precondition(window.rows.map(\.clientMessageID) == Array(ids.prefix(end).suffix(limit)))
        }
        precondition(end == rows.count && window.hasEarlier)
        print("PASS 10k bidirectional traversal, live insert while reviewing, 160-row bound")
        let reply = ChatMessage(threadID: a.threadID, role: .assistant, blocks: [],
                                clientMessageID: a.id, deliveryState: .sending)
        state.setMessages(Array(ordered.suffix(limit - 1)) + [reply], for: a.threadID)
        var publications = 0
        let subscription = state.objectWillChange.sink { publications += 1 }
        let block = UUID()
        let clock = ContinuousClock()
        let elapsed = clock.measure {
            for revision in 1...1000 {
                let update = ChatMessageBlock(id: block, kind: .text, text: String(revision), revision: Int64(revision))
                state.renderLive([update], for: a)
            }
        }
        state.renderLive([ChatMessageBlock(id: block, kind: .text, text: "late", revision: 3)], for: a)
        precondition(a.live.message?.blocks.first?.text == "1000" && publications == 0)
        subscription.cancel()
        print("160 visible rows + 1000 partials, zero global publications, state updates took \(elapsed)")
        state.setSelectedThreadID(b.threadID)
        precondition(!state.isSending)
        state.begin(b)
        state.discardRun(for: a.threadID)
        precondition(a.token.isCancelled && !b.token.isCancelled && state.isSending)
        state.resetForSessionSwitch()
        precondition(b.token.isCancelled && !state.isSending && state.timeline.windows.isEmpty)
        for _ in 0..<20 {
            let id = UUID()
            state.timeline.open(id, generating: [])
            state.setMessages([], for: id)
        }
        precondition(state.timeline.windows.count <= ChatMessageWindow.warmThreads)
    }
}

@MainActor
private final class TimelineNotifications: NotificationClient {
    func publish(_ intent: NotificationIntent) {}
    func error(_ message: String, title: String?, source: String) { fatalError(source) }
    func success(_ message: String, title: String?, source: String) {}
    func warning(_ message: String, title: String?, source: String) {}
    func info(_ message: String, title: String?, source: String) {}
}

private actor LocalHistory: ChatHistorySyncing {
    func pullThreadMessagesIncrementalOnOpen(threadID: UUID) async throws {}
    func hasOlderMessages(threadID: UUID) async -> Bool { false }
    func hasPendingHistoryGap(threadID: UUID) async -> Bool { false }
    func pullOlderMessages(threadID: UUID) async throws -> Bool { false }
}

extension ChatRuntimeTests {
    @MainActor static func localTimeline() async throws {
        let session = SessionSnapshotStore(userDefaults: UserDefaults(suiteName: UUID().uuidString)!)
        try await session.save(UserSession(accountID: 91, email: "", displayName: "test", signedInAt: Date()))
        let feed = ChatCommitFeed()
        let store = CoreDataChatStore(coreDataStack: CoreDataStack(inMemory: true), snapshotStore: session, commits: feed)
        let id = try await store.createThread(memberID: nil, title: "timeline").id
        let rows = (0..<330).map { index in
            ChatMessage(threadID: id, role: .user,
                        blocks: [ChatMessageBlock(kind: .text, text: "message \(index)")],
                        deliveryState: .sent, createdAt: Date(timeIntervalSince1970: Double(1000 + index)),
                        serverUpdatedAt: Date(), syncSequence: Int64(index + 1))
        }
        try await store.commitRemoteMessages(Array(rows.prefix(329)), threadID: id, cursor: nil, accountID: 91)
        let state = ChatStateStore()
        let controller = ChatTimelineController(state: state, repository: store, sync: LocalHistory(),
                                                commits: feed, notifications: TimelineNotifications())
        state.setSelectedThreadID(id)
        let screen = UUID()
        await controller.open(id, session: screen)
        let ids = rows.map(\.clientMessageID)
        func windowIDs() -> [UUID] { state.timeline[id].rows.map(\.clientMessageID) }
        precondition(windowIDs() == Array(ids[305..<329]))
        for _ in 0..<10 { await controller.page(id, direction: .earlier) }
        precondition(windowIDs() == Array(ids.prefix(160)) && !state.timeline[id].hasEarlier)
        await controller.open(id, session: screen)
        precondition(windowIDs() == Array(ids.prefix(160)))
        try await store.commitRemoteMessages([rows[329]], threadID: id, cursor: nil, accountID: 91)
        try await Task.sleep(for: .milliseconds(120))
        precondition(windowIDs() == Array(ids.prefix(160)))
        for _ in 0..<6 { await controller.page(id, direction: .later) }
        precondition(windowIDs() == Array(ids.suffix(160)) && !state.timeline[id].hasLater)
        await controller.jumpToLatest(id)
        precondition(windowIDs() == Array(ids.suffix(24)))
        try await store.softDeleteMessage(clientMessageID: ids[329])
        for _ in 0..<100 {
            if windowIDs().last == ids[328] { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(windowIDs().last == ids[328])
        print("PASS Core Data → commit feed → viewport, 330 rows, navigation, live insert and deletion")
    }
}
