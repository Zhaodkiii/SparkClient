import SwiftUI

private struct ChatSwiftUIScrollEvent: Equatable {
    let generation: UInt64
    let scrollRequestGeneration: UInt64
    let layoutGeneration: UInt64
}

struct ChatSwiftUIConversationView: View {
    let threadID: UUID
    let stateStore: ChatStateStore
    @ObservedObject var detailViewModel: ChatDetailViewModel
    @ObservedObject var aiSettingsViewModel: AISettingsViewModel
    let knowledgeDependencies: KnowledgeFeatureDependencies
    @ObservedObject var knowledgeViewModel: KnowledgeLibraryViewModel
    @ObservedObject var uiStateStore: ChatMessageUIStateStore
    @ObservedObject var speechHelper: ChatSpeechHelper
    @ObservedObject var memberContextStore: MemberContextStore
    @ObservedObject var navigationCoordinator: ChatMessageNavigationCoordinator
    let taskManager: TaskManager
    let logger: Logger
    let actionStateHandle: ChatMessageActionStateHandle
    let conversationAppearance: ChatConversationAppearancePreferences
    @ObservedObject var timeline: ChatTimelineStore
    let activeRunID: UUID?
    private var window: ChatMessageWindow { timeline[threadID] }
    private var visibleMessages: [ChatMessage] {
        let rows = window.rows
        guard let replacing = stateStore.runs[threadID]?.replacingFailureID else { return rows }
        return rows.filter { $0.clientMessageID != replacing }
    }
    private var hasMoreMessages: Bool { window.hasEarlier }
    private var isLoadingMoreMessages: Bool { window.loading }
    private var scrollToBottomRequestGeneration: UInt64 { window.scrollRequest }
    /// 引导卡片滑块 → 健康首页 destination（CHAT-000025）；nil 时滑块降级为纯展示。
    var guideHomeDestinationBuilder: ChatGuideHomeDestinationBuilder? = nil

    @State private var viewportWidth: CGFloat = 0
    @State private var forwardAnchor: UUID?
    @State private var pageAnchor: UUID?
    @State private var nearBottom = true
    @StateObject private var scrollPolicy = ChatSwiftUIScrollAnchorPolicy()
    @State private var layoutGeneration: UInt64 = 0
    /// 当前 SwiftUI 列表已经完成首次初始化的 thread。
    /// SwiftUI 的 `onAppear` 不只代表首次进入会话（子页面 pop 返回也会触发），
    /// 用它区分「首次打开/切换会话」与「同 thread 导航返回」，后者不得重置滚动策略。
    @State private var initializedThreadID: UUID?

    var body: some View {
        let visibleMessages = self.visibleMessages
        let lastID = window.hasLater ? nil : visibleMessages.last?.clientMessageID
        let lastReplyID = window.hasLater ? nil : visibleMessages.last(where: { $0.role == .assistant })?.clientMessageID
        let frame = ChatSwiftUIConversationFrame(
            hasMessages: !visibleMessages.isEmpty,
            scrollToBottomRequestGeneration: scrollToBottomRequestGeneration,
            generation: window.revision
        )
        let scrollEvent = ChatSwiftUIScrollEvent(
            generation: frame.generation,
            scrollRequestGeneration: frame.scrollToBottomRequestGeneration,
            layoutGeneration: layoutGeneration
        )

        ScrollViewReader { proxy in
            ScrollView {
                messageStack {
                    if hasMoreMessages {
                        loadMoreRow
                    }

                    ForEach(visibleMessages, id: \.clientMessageID) { row in
                        ChatConversationMessageRow(
                            rowWidth: viewportWidth,
                            threadID: threadID,
                            baseMessage: row,
                            live: stateStore.liveRow(for: row),
                            isLast: lastID == row.clientMessageID,
                            isLastReply: lastReplyID == row.clientMessageID,
                            stateStore: stateStore,
                            detailViewModel: detailViewModel,
                            aiSettingsViewModel: aiSettingsViewModel,
                            knowledgeDependencies: knowledgeDependencies,
                            knowledgeViewModel: knowledgeViewModel,
                            uiStateStore: uiStateStore,
                            speechHelper: speechHelper,
                            memberContextStore: memberContextStore,
                            navigationCoordinator: navigationCoordinator,
                            actionState: actionStateHandle.state,
                            conversationAppearance: conversationAppearance,
                            taskManager: taskManager,
                            logger: logger,
                            guideHomeDestinationBuilder: guideHomeDestinationBuilder
                        )
                        .transaction { if row.deliveryState == .sending { $0.animation = nil } }
                        .id(row.clientMessageID)
                    }

                    if let activeRunID, !window.hasLater,
                       !visibleMessages.contains(where: { $0.clientMessageID == activeRunID }) {
                        ChatReplyProgress()
                            .padding(.horizontal, 20)
                    }
                    if window.hasLater {
                        Button(L10n.text("chat.timeline.load_newer")) {
                            Task { await loadNextPage() }
                        }
                        .disabled(window.loading)
                        .padding(.vertical, 12)
                    }
                    Color.clear
                        .frame(height: 1)
                        .id(ChatSwiftUIConversationLayoutConstants.bottomAnchorID)
                        .onAppear {
                            if #unavailable(iOS 18) {
                                nearBottom = true
                                if !window.hasLater { scrollPolicy.resumeFollowing() }
                            }
                        }
                        .onDisappear { if #unavailable(iOS 18) { nearBottom = false } }
                }
                .padding(.vertical, verticalContentPadding)
                .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded() } action: { _ in
                    guard !window.hasLater, !scrollPolicy.hasUserInteractedSinceOpen else { return }
                    layoutGeneration &+= 1
                }
            }
            .scrollIndicators(.hidden)
            // One width measurement for all visible rows, including rotation
            // and split-view changes, instead of per-row preference updates.
            .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded(.down) } action: {
                viewportWidth = $0
            }
            .environment(\.pauseChatFollowing, { scrollPolicy.markUserInteraction() })
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { _ in
                // Keyboard and composer changes resize the viewport even when row heights stay fixed.
                guard !window.hasLater, !scrollPolicy.hasUserInteractedSinceOpen else { return }
                layoutGeneration &+= 1
            }
            .onChange(of: activeRunID) { layoutGeneration &+= 1 }
            .refreshable {
                if hasMoreMessages {
                    await loadPreviousPage()
                } else {
                    await detailViewModel.timeline.refresh(threadID)
                }
            }
            .observeChatBottom { close in
                nearBottom = close
                if close && !window.hasLater { scrollPolicy.resumeFollowing() }
            }
            .onChatEdgeReached(interaction: { dragging in
                if dragging {
                    scrollPolicy.markUserInteraction()
                } else if nearBottom && !window.hasLater {
                    scrollPolicy.resumeFollowing()
                }
            }) { direction in
                guard scrollPolicy.hasUserInteractedSinceOpen, !window.loading else { return }
                switch direction {
                case .earlier where window.hasEarlier:
                    Task { await loadPreviousPage() }
                case .later where window.hasLater:
                    Task { await loadNextPage() }
                default:
                    break
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if window.hasLater || (scrollPolicy.hasUserInteractedSinceOpen && !nearBottom) {
                    Button {
                        if window.hasLater {
                            Task { await detailViewModel.timeline.jumpToLatest(threadID) }
                        } else {
                            scrollPolicy.resumeFollowing()
                            proxy.scrollTo(ChatSwiftUIConversationLayoutConstants.bottomAnchorID, anchor: .bottom)
                        }
                    } label: {
                        Image(systemName: "arrow.down")
                            .font(.body.weight(.semibold))
                            .frame(width: 44, height: 44)
                            .background(.regularMaterial, in: Circle())
                            .shadow(color: .black.opacity(0.12), radius: 4, y: 2)
                    }
                    .accessibilityLabel(Text(L10n.text("chat.timeline.latest")))
                    .padding(12)
                }
            }
            .onChange(of: scrollPolicy.hasUserInteractedSinceOpen) { _, reviewing in
                timeline.setReviewing(threadID, reviewing)
            }
            .onAppear {
                if initializedThreadID != threadID {
                    scrollPolicy.reset(to: frame, layoutGeneration: layoutGeneration, reason: .firstOpen)
                    initializedThreadID = threadID
                }
            }
            .onChange(of: window.revision) {
                if let anchor = forwardAnchor, visibleMessages.last?.clientMessageID != anchor {
                    forwardAnchor = nil
                    if visibleMessages.contains(where: { $0.clientMessageID == anchor }) {
                        proxy.scrollTo(anchor, anchor: .bottom)
                    }
                }
                if let anchor = pageAnchor, visibleMessages.first?.clientMessageID != anchor {
                    pageAnchor = nil
                    if visibleMessages.contains(where: { $0.clientMessageID == anchor }) {
                        proxy.scrollTo(anchor, anchor: .top)
                    }
                }
            }
            .onChange(of: threadID) { _, newThreadID in
                pageAnchor = nil
                forwardAnchor = nil
                scrollPolicy.reset(to: frame, layoutGeneration: layoutGeneration, reason: .threadChanged)
                initializedThreadID = newThreadID
                layoutGeneration &+= 1
            }
            .task(id: scrollEvent) {
                await scrollIfNeeded(
                    proxy: proxy,
                    frame: frame,
                    layoutGeneration: scrollEvent.layoutGeneration
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .chatScrollDismissesKeyboardInteractively()
    }

    // New conversations can consist of one guide taller than the keyboard-reduced
    // viewport. Measure short stacks exactly instead of re-estimating that row
    // while the composer collapses. Long histories still virtualize their rows.
    @ViewBuilder
    private func messageStack<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        if visibleMessages.count <= 6 && !window.hasEarlier && !window.hasLater {
            VStack(spacing: rowSpacing, content: content)
        } else {
            LazyVStack(spacing: rowSpacing, content: content)
        }
    }

    private var rowSpacing: CGFloat {
        switch conversationAppearance.cardStyle {
        case .standard:
            return 6
        case .bodyFocused:
            return 4
        }
    }

    private var verticalContentPadding: CGFloat {
        conversationAppearance.cardStyle == .bodyFocused ? 10 : 12
    }

    private func loadNextPage() async {
        guard !window.loading, window.hasLater else { return }
        scrollPolicy.markUserInteraction()
        forwardAnchor = visibleMessages.last?.clientMessageID
        await detailViewModel.timeline.page(threadID, direction: .later)
    }

    private func loadPreviousPage() async {
        guard !isLoadingMoreMessages else { return }
        scrollPolicy.markUserInteraction()
        pageAnchor = visibleMessages.first?.clientMessageID
        await detailViewModel.timeline.page(threadID, direction: .earlier)
    }

    @ViewBuilder
    private var loadMoreRow: some View {
        if isLoadingMoreMessages {
            HStack(spacing: 10) {
                ProgressView()
                Text(L10n.text("chat.timeline.loading_older"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
        } else {
            Button {
                Task { await loadPreviousPage() }
            } label: {
                Text(L10n.text("chat.timeline.load_older"))
                    .font(.footnote.weight(.medium))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.plain)
        }
    }

    @MainActor
    private func scrollIfNeeded(
        proxy: ScrollViewProxy,
        frame: ChatSwiftUIConversationFrame,
        layoutGeneration: UInt64
    ) async {
        await Task.yield()
        guard !Task.isCancelled, !window.hasLater else { return }
        guard scrollPolicy.shouldScrollToBottom(
            frame: frame,
            layoutGeneration: layoutGeneration
        ) else { return }

        proxy.scrollTo(ChatSwiftUIConversationLayoutConstants.bottomAnchorID, anchor: .bottom)
    }
}

private extension View {
    /// Page only after a user gesture settles, never during an animated jump or layout pass.
    @ViewBuilder
    func onChatEdgeReached(interaction: @escaping (Bool) -> Void, _ action: @escaping (ChatMessageWindow.Direction) -> Void) -> some View {
        if #available(iOS 18, *) {
            onScrollPhaseChange { previous, next, context in
                if next == .interacting { interaction(true) }
                guard next == .idle, previous == .interacting || previous == .decelerating else { return }
                defer { interaction(false) }
                let geometry = context.geometry
                guard geometry.contentSize.height > geometry.visibleRect.height else { return }
                if geometry.visibleRect.minY <= 4 {
                    action(.earlier)
                } else if geometry.contentSize.height - geometry.visibleRect.maxY <= 4 {
                    action(.later)
                }
            }
        } else {
            simultaneousGesture(DragGesture(minimumDistance: 24)
                .onChanged { value in
                    if abs(value.translation.height) > abs(value.translation.width) { interaction(true) }
                }
                .onEnded { _ in interaction(false) })
        }
    }

    @ViewBuilder
    func observeChatBottom(_ changed: @escaping (Bool) -> Void) -> some View {
        if #available(iOS 18, *) {
            onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentSize.height - geometry.visibleRect.maxY < 40
            } action: { _, near in
                changed(near)
            }
        } else {
            self
        }
    }
}


private struct PauseChatFollowingKey: EnvironmentKey {
    static let defaultValue: @MainActor () -> Void = {}
}

extension EnvironmentValues {
    var pauseChatFollowing: @MainActor () -> Void {
        get { self[PauseChatFollowingKey.self] }
        set { self[PauseChatFollowingKey.self] = newValue }
    }
}
