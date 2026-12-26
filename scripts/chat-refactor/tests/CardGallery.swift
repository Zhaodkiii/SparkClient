import SwiftUI
import UIKit
@testable import SparkClient

// Separate simulator bundle. Never launches the signed-in app or the app delegate.
@main
struct CardGallery: App {
    var body: some Scene { WindowGroup { GalleryScreen() } }
}

@MainActor
private struct GalleryScreen: View {
    private let app = AppContainer.preview
    private let id = UUID()
    @State private var current: ChatMessage?
    @State private var measured: CGSize = .zero
    @State private var index = 0
    @State private var phase = ""
    @State private var title = ""
    @StateObject private var ui = ChatMessageUIStateStore()
    @StateObject private var speech = ChatSpeechHelper()
    @StateObject private var navigation = ChatMessageNavigationCoordinator()
    private let actions = ChatMessageActionStateHandle(ChatMessageActionState())
    private let appearance = ChatConversationAppearancePreferences(
        cardStyle: .bodyFocused, toolTraceDisplayMode: .expanded,
        collapseToolsWhileStreaming: false, separatesToolPresentationsInBodyFocused: true
    )

    var body: some View {
        VStack(spacing: 0) {
            Text("\(index) · \(title) · \(phase)").font(.footnote.bold()).padding(6)
            Divider()
            ScrollView {
                if let row = current {
                    ChatConversationMessageRow(
                        rowWidth: UIScreen.main.bounds.width, threadID: id, baseMessage: row, live: .idle, isLast: true, isLastReply: true,
                        stateStore: app.chatStateStore, detailViewModel: app.chatDetailViewModel,
                        aiSettingsViewModel: app.makeAISettingsViewModel(ownerAccountID: 1),
                        knowledgeDependencies: .preview, knowledgeViewModel: app.knowledgeViewModel,
                        uiStateStore: ui, speechHelper: speech, memberContextStore: app.memberContextStore,
                        navigationCoordinator: navigation, actionState: actions.state,
                        conversationAppearance: appearance, taskManager: app.taskManager, logger: app.logger
                    )
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { measured = $0 }
                    .id(row.clientMessageID)
                }
            }
        }
        .background(Color(uiColor: .systemBackground))
        .task { await run() }
    }

    private func verifyProjection(_ fixtures: [ChatMessageBlock]) {
        func layout(_ blocks: [ChatMessageBlock], separate: Bool = true) -> ChatMessageLayout {
            ChatMessageLayout(blocks: blocks, role: .assistant, bodyFocused: true, separateResults: separate)
        }
        let calls = (0..<4).map { index in
            ChatMessageBlock(kind: .tool, toolName: "test", toolCallID: "call-\(index)", status: .streaming)
        }
        let trace = layout(calls)
        precondition(trace.trace.count == 4 && trace.body.isEmpty && trace.traceBlocks.count == 4)
        let result = fixtures.first { $0.kind == .taskCards }!
        let card = ChatMessageBlock(kind: .taskCards, parentToolCallID: "call-3", taskCards: result.taskCards)
        for separate in [false, true] {
            let reply = layout(calls + [card], separate: separate)
            precondition(reply.trace.count == 4 && reply.body.map(\.id) == [card.id])
        }
        let search = fixtures.first { $0.kind == .searchSummary }!
        let sources = ChatMessageBlock(kind: .searchSummary, parentToolCallID: "call-3", searchSummary: search.searchSummary)
        let summary = layout(calls + [sources], separate: false)
        precondition(summary.body.map(\.id) == [sources.id])
        let task = fixtures.first { $0.kind == .smallTaskCard }!
        let payload = task.smallTaskCard!
        let text = ChatMessageBlock(kind: .text, text: "小任务：\(payload.name)\n\(payload.brief)")
        let question = ChatMessageLayout(blocks: [text, task], role: .user, bodyFocused: true, separateResults: true)
        precondition(question.body.map(\.id) == [task.id])
    }

    private func run() async {
        do {
            let folder = URL.documentsDirectory
            let blocks = ContentCardFixtures.make() + InteractionCardFixtures.make() + HealthCardFixtures.make()
            var report = ""
            let all = Set(blocks.map(\.kind))
            precondition(all.count == 36)
            verifyProjection(blocks)
            for (i, block) in blocks.enumerated() {
                index = i + 1
                title = block.kind.rawValue
                let user = [ChatMessageBlockKind.smallTaskCard, .imageGallery, .fileAttachments, .healthResourceReference].contains(block.kind)
                let role: ChatMessageRole = user ? .user : (block.kind == .chatGuideCard ? .system : .assistant)
                let messageID = UUID()
                let decoded = try JSONDecoder.chatRemote.decode(ChatMessageBlock.self, from: ChatMessageBlockCodec.encode(block))
                precondition(decoded.id == block.id && decoded.kind == block.kind)
                for step in ["stream", "final", "reopen"] {
                    phase = step
                    let state: ChatDeliveryState = step == "stream" ? (user ? .pending : .sending) : (block.kind == .error ? .failed : .sent)
                    current = ChatMessage(threadID: id, role: role, blocks: [step == "reopen" ? decoded : block],
                                          clientMessageID: messageID, deliveryState: state)
                    let wait = block.kind == .html ? 1450 : (step == "reopen" ? 350 : 165)
                    try await Task.sleep(for: .milliseconds(wait))
                    guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first?.keyWindow else { return }
                    let format = UIGraphicsImageRendererFormat()
                    format.scale = 1
                    let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
                        window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
                    }
                    let name = String(format: "%02d", index) + "-" + title + "-" + step
                    try image.pngData()!.write(to: folder.appendingPathComponent(name + ".png"))
                    report += "\(name) \(measured.width) \(measured.height)\n"
                    try report.write(to: folder.appendingPathComponent("report"), atomically: true, encoding: .utf8)
                    if step == "final" {
                        current = nil
                        try await Task.sleep(for: .milliseconds(50))
                    }
                }
            }
            try "ok".write(to: folder.appendingPathComponent("done"), atomically: true, encoding: .utf8)
        } catch {
            try? String(describing: error).write(to: URL.documentsDirectory.appendingPathComponent("failure"), atomically: true, encoding: .utf8)
        }
    }
}
