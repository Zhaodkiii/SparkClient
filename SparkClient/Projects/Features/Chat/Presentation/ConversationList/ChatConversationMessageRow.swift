import SwiftUI
import UIKit

struct ChatConversationMessageRow: View {
    @State private var confirmDeletion = false
    let rowWidth: CGFloat
    @State private var bubbleMenuConfig: ChatBubbleMenuConfig?
    @State private var textSelectionPayload: ChatSelectableTextPayload?

    let threadID: UUID
    let baseMessage: ChatMessage
    @ObservedObject var live: ChatLiveRow
    private var message: ChatMessage { live.message ?? baseMessage }
    let isLast: Bool
    let isLastReply: Bool
    let stateStore: ChatStateStore
    @ObservedObject var detailViewModel: ChatDetailViewModel
    @ObservedObject var aiSettingsViewModel: AISettingsViewModel
    let knowledgeDependencies: KnowledgeFeatureDependencies
    @ObservedObject var knowledgeViewModel: KnowledgeLibraryViewModel
    @ObservedObject var uiStateStore: ChatMessageUIStateStore
    @ObservedObject var speechHelper: ChatSpeechHelper
    @ObservedObject var memberContextStore: MemberContextStore
    @ObservedObject var navigationCoordinator: ChatMessageNavigationCoordinator
    let actionState: ChatMessageActionState
    let conversationAppearance: ChatConversationAppearancePreferences
    let taskManager: TaskManager
    let logger: Logger
    /// 引导卡片滑块 → 健康首页 destination（CHAT-000025）；nil 时滑块降级为纯展示。
    var guideHomeDestinationBuilder: ChatGuideHomeDestinationBuilder? = nil

    private var messageActionUseCase: any ChatMessageActionUseCase {
        DefaultChatMessageActionUseCase(taskManager: taskManager, logger: logger)
    }

    private var shouldUseUnifiedRetryFlow: Bool {
        message.role != .user
    }

    private var bubbleMaxWidth: CGFloat {
        let rowHorizontalPadding: CGFloat = 16
        let oppositeSideMinimumMargin: CGFloat = message.role == .user ? 40 : 0
        let fallbackWidth = UIScreen.main.bounds.width
        let measuredWidth = rowWidth > 0 ? rowWidth : fallbackWidth
        return max(1, measuredWidth - rowHorizontalPadding - oppositeSideMinimumMargin)
    }

    var body: some View {
        HStack {
            if message.role == .assistant || message.role == .system {
                VStack(alignment: .leading, spacing: 0) {
                    longPressableBubble
                    if isLast, message.role == .assistant,
                       message.deliveryState == .sent || message.deliveryState == .read,
                       message.blocks.contains(where: { $0.kind == .text && $0.text?.isEmpty == false }),
                       !message.blocks.contains(where: { $0.kind == .error || ($0.medicalRiskNotice?.riskLevel ?? .low) >= .medium || $0.kind == .assistantStatusCard }) {
                        ChatConsultationNextSteps(
                            message: message,
                            stateStore: stateStore,
                            memberContextStore: memberContextStore,
                            api: detailViewModel.sparkMedicalQueryAPI
                        )
                        .padding(.horizontal, 12)
                    }
                }
                .frame(maxWidth: bubbleMaxWidth, alignment: .leading)
                Spacer(minLength: 0)
            } else {
                Spacer(minLength: 40)
                longPressableBubble
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.accentColor)
                    )
                    .frame(maxWidth: bubbleMaxWidth, alignment: .trailing)
            }
        }
        .frame(maxWidth: .infinity, alignment: message.role == .user ? .trailing : .leading)
        .padding(8)
        .transparentFullScreenCover(
            isPresented: Binding(
                get: { bubbleMenuConfig != nil },
                set: { if !$0 { bubbleMenuConfig = nil } }
            )
        ) {
            if let config = bubbleMenuConfig {
                ChatBubbleMenuView(config: config) {
                    bubbleMenuConfig = nil
                }
            }
        }
        .alert(L10n.text("chat.message.confirm_delete"), isPresented: $confirmDeletion) {
            Button(L10n.text("common.cancel"), role: .cancel) {}
            Button(L10n.text("common.delete"), role: .destructive) {
                Task { await detailViewModel.delivery.deleteMessage(message) }
            }
        } message: {
            Text(L10n.text("chat.message.delete_synced"))
        }
        .sheet(item: $textSelectionPayload) { payload in
            NavigationStack {
                ChatTextSelectionView(
                    text: payload.text,
                    onSaveToKnowledge: message.role == .assistant
                        ? { saveMessageToKnowledge(message) }
                        : nil
                )
                .navigationTitle(payload.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button(L10n.text("common.done")) {
                            textSelectionPayload = nil
                        }
                    }
                }
            }
        }
    }

    /// 带长按手势的气泡，替代系统 contextMenu
    private var longPressableBubble: some View {
        bubbleContent
            .contentShape(Rectangle())
            .highPriorityGesture(
                LongPressGesture(minimumDuration: 0.45)
                    .onEnded { _ in
                        UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
                        bubbleMenuConfig = makeBubbleMenuConfig()
                    }
            )
    }

    private func makeBubbleMenuConfig() -> ChatBubbleMenuConfig {
        let metadata = ChatMessageMetadata(message: message)
        let isAssistant = message.role == .assistant
        let plain = messagePlainText(message)
        let hasText = plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        return ChatBubbleMenuConfig(
            message: message,
            isAssistant: isAssistant,
            isSpeaking: speechHelper.isSpeaking(message.id),
            isTranslated: translatedText(for: message, metadata: metadata) != nil,
            plainText: plain,
            bubbleView: AnyView(previewBubble),
            hasSelectableText: hasText,
            onCopy: { UIPasteboard.general.string = plain },
            onSelectText: hasText ? {
                textSelectionPayload = ChatSelectableTextPayload(
                    title: L10n.text("chat.bubble.menu.select_text"),
                    text: plain
                )
            } : nil,
            onDelete: { Task { await detailViewModel.delivery.deleteMessage(message) } },
            onToggleSpeech: isAssistant
                ? { speechHelper.toggle(text: plain, id: message.id) }
                : nil,
            onToggleTranslate: isAssistant
                ? { toggleTranslate(message) }
                : nil,
            onSaveToKnowledge: isAssistant
                ? { saveMessageToKnowledge(message) }
                : nil
        )
    }

    /// 原始气泡的只读预览版：内容与 bubbleContent 完全一致，
    /// showActions=false 隐藏操作栏，allowsHitTesting=false 禁止交互。
    private var previewBubble: some View {
        let metadata = ChatMessageMetadata(message: message)
        return ChatMessageBubbleContentView(
            message: message,
            metadata: metadata,
            isLastAssistantMessage: false,
            translatedText: translatedText(for: message, metadata: metadata),
            combinedKnowledgeCards: combinedKnowledgeCards(for: message, metadata: metadata),
            isMathMode: uiStateStore.isMathMode(message.id),
            conversationCardStyle: conversationAppearance.cardStyle,
            toolTraceDisplayMode: conversationAppearance.toolTraceDisplayMode,
            collapseToolsWhileStreaming: conversationAppearance.collapseToolsWhileStreaming,
            separatesToolPresentationsInBodyFocused: conversationAppearance.separatesToolPresentationsInBodyFocused,
            isTranslating: false,
            isSavingMessage: false,
            isSavedMessage: false,
            isSpeaking: false,
            taskCardLoadingIDs: uiStateStore.taskCardLoadingIDs,
            ignoredTaskCardIDs: uiStateStore.ignoredTaskCardIDs,
            createdTaskCardIDs: uiStateStore.createdTaskCardIDs,
            savingKnowledgeCardIDs: [],
            savedKnowledgeCardIDs: uiStateStore.savedKnowledgeCardIDs,
            showActions: false,
            billingEstimate: nil,
            memberContextStore: memberContextStore,
            knowledgeDependencies: knowledgeDependencies,
            knowledgeViewModel: knowledgeViewModel,
            onRetry: {},
            onCopy: {},
            onDelete: {},
            onToggleSpeech: {},
            onToggleTranslate: {},
            onOpenNetworkSearch: {},
            onSaveMessageToKnowledge: {},
            onGenerateKnowledgeCardsPreview: {},
            onSaveKnowledgeCard: { _ in },
            onKnowledgeCardSaved: { _ in },
            onTaskCardAction: { _ in },
            onTaskCardOpen: { card, _ in openTaskCard(card) },
            onTaskCardPreviewSave: { _, card in
                try await detailViewModel.saveTaskCardPreview(
                    threadID: threadID,
                    message: message,
                    card: card
                )
            },
            onTaskCardPreviewEdit: { previewContext, result in
                await detailViewModel.updateTaskCardPreviewDraft(
                    threadID: threadID,
                    message: message,
                    cardID: previewContext.card.id,
                    result: result
                )
            },
            onPendingMemberToolSelect: { _, _ in },
            onToolQuestionCardSubmit: { _, _ in },
            onToolMemberSelectionCardSubmit: { _, _ in },
            onHealthResourceCandidateCardChoose: { _ in },
            onHealthResourceCandidateCardSkip: { _ in },
            onToolConsentCardAllow: { _ in },
            onToolConsentCardDeny: { _ in },
            onToolConsentCardShowDetails: { _ in },
            onToolConsentCardOpenSettings: { _ in },
            onLocationPermissionCardAction: { _ in },
            onWeatherConfigCardOpen: { _ in },
            savingStructuredHealthCardIDs: [],
            savingNutritionCardIDs: [],
            guideMetricSectionsProvider: { threadID in
                await detailViewModel.loadGuideMetricSections(threadID: threadID)
            },
            onStructuredHealthCardAction: { _ in },
            onStructuredHealthCardOpenPreview: { _, _, _ in },
            onNutritionCardAction: { _ in },
            onCaptureAttachmentsPicked: { _, _ in },
            onCaptureCancel: { _ in },
            onSmallTaskCardOpen: { _ in },
            onGuideQuestionTap: { _ in },
            onPresentToolPreview: { _, _ in },
            fileTransferService: detailViewModel.attachmentFileTransferService,
            medicalQueryAPI: detailViewModel.sparkMedicalQueryAPI,
            cachedMemberCompleteData: detailViewModel.delivery.cachedMemberCompleteData,
            onHealthResourceUnavailableTap: {},
            healthResourceDestinationFactory: { _ in AnyView(EmptyView()) }
        )
        .allowsHitTesting(false)
    }

    private var bubbleContent: some View {
        let metadata = ChatMessageMetadata(message: message)
        return ChatMessageBubbleContentView(
            message: message,
            metadata: metadata,
            isLastAssistantMessage: isLastReply,
            translatedText: translatedText(for: message, metadata: metadata),
            combinedKnowledgeCards: combinedKnowledgeCards(for: message, metadata: metadata),
            isMathMode: uiStateStore.isMathMode(message.id),
            conversationCardStyle: conversationAppearance.cardStyle,
            toolTraceDisplayMode: conversationAppearance.toolTraceDisplayMode,
            collapseToolsWhileStreaming: conversationAppearance.collapseToolsWhileStreaming,
            separatesToolPresentationsInBodyFocused: conversationAppearance.separatesToolPresentationsInBodyFocused,
            isTranslating: uiStateStore.isTranslating(message.id),
            isSavingMessage: uiStateStore.isMessageSaving(message.id),
            isSavedMessage: uiStateStore.isMessageSaved(message.id),
            isSpeaking: speechHelper.isSpeaking(message.id),
            taskCardLoadingIDs: uiStateStore.taskCardLoadingIDs,
            ignoredTaskCardIDs: uiStateStore.ignoredTaskCardIDs,
            createdTaskCardIDs: uiStateStore.createdTaskCardIDs,
            savingKnowledgeCardIDs: uiStateStore.savingKnowledgeCardIDs,
            savedKnowledgeCardIDs: uiStateStore.savedKnowledgeCardIDs,
            showActions: isLast,
            billingEstimate: billingEstimate(for: message),
            memberContextStore: memberContextStore,
            knowledgeDependencies: knowledgeDependencies,
            knowledgeViewModel: knowledgeViewModel,
            onRetry: {
                Task {
                    if shouldUseUnifiedRetryFlow {
                        await detailViewModel.delivery.retryLatestConversationFailure(
                            for: threadID,
                            preferredClientMessageID: message.clientMessageID
                        )
                    } else {
                        await detailViewModel.delivery.retryFailedMessage(clientMessageID: message.clientMessageID)
                    }
                }
            },
            onCopy: {
                UIPasteboard.general.string = messagePlainText(message)
            },
            onDelete: {
                confirmDeletion = true
            },
            onToggleSpeech: {
                speechHelper.toggle(text: messagePlainText(message), id: message.id)
            },
            onToggleTranslate: {
                toggleTranslate(message)
            },
            onOpenNetworkSearch: {
                openNetworkSearch(with: messagePlainText(message))
            },
            onSaveMessageToKnowledge: {
                saveMessageToKnowledge(message)
            },
            onGenerateKnowledgeCardsPreview: {
                generateKnowledgeCardsPreview(for: message, metadata: metadata)
            },
            onSaveKnowledgeCard: { card in
                saveKnowledgeCard(card, from: message)
            },
            onKnowledgeCardSaved: { card in
                uiStateStore.setKnowledgeCardSaved(true, for: card.id)
            },
            onTaskCardAction: handleTaskCardAction,
            onTaskCardOpen: { card, _ in openTaskCard(card) },
            onTaskCardPreviewSave: { _, card in
                try await detailViewModel.saveTaskCardPreview(
                    threadID: threadID,
                    message: message,
                    card: card
                )
            },
            onTaskCardPreviewEdit: { previewContext, result in
                await detailViewModel.updateTaskCardPreviewDraft(
                    threadID: threadID,
                    message: message,
                    cardID: previewContext.card.id,
                    result: result
                )
            },
            onPendingMemberToolSelect: { card, memberID in
                Task {
                    await detailViewModel.setPendingMemberToolSelection(
                        threadID: threadID,
                        message: message,
                        card: card,
                        memberID: memberID
                    )
                }
            },
            onToolQuestionCardSubmit: { card, responses in
                Task {
                    await detailViewModel.submitInlineToolQuestionCard(
                        threadID: threadID,
                        message: message,
                        card: card,
                        responses: responses
                    )
                }
            },
            onToolMemberSelectionCardSubmit: { card, memberID in
                Task {
                    await detailViewModel.submitInlineToolMemberSelectionCard(
                        threadID: threadID,
                        message: message,
                        card: card,
                        memberID: memberID
                    )
                }
            },
            onHealthResourceCandidateCardChoose: { card in
                Task {
                    await detailViewModel.chooseInlineHealthResourceCandidateCard(
                        threadID: threadID,
                        message: message,
                        card: card
                    )
                }
            },
            onHealthResourceCandidateCardSkip: { card in
                Task {
                    await detailViewModel.skipInlineHealthResourceCandidateCard(
                        threadID: threadID,
                        message: message,
                        card: card
                    )
                }
            },
            onToolConsentCardAllow: { card in
                Task {
                    await detailViewModel.resolveInlineToolConsentCard(
                        threadID: threadID,
                        message: message,
                        card: card,
                        decision: ToolConsentDecision(allowed: true, rememberTool: true)
                    )
                }
            },
            onToolConsentCardDeny: { card in
                Task {
                    await detailViewModel.resolveInlineToolConsentCard(
                        threadID: threadID,
                        message: message,
                        card: card,
                        decision: ToolConsentDecision(allowed: false, rememberTool: false)
                    )
                }
            },
            onToolConsentCardShowDetails: { card in
                Task {
                    await detailViewModel.showInlineToolConsentDetails(
                        threadID: threadID,
                        message: message,
                        card: card
                    )
                }
            },
            onToolConsentCardOpenSettings: { card in
                if let toolName = card.prompt.primaryToolName {
                    navigationCoordinator.activeToolConsentDetailTarget = ToolConsentDetailNavigationTarget(toolName: toolName)
                }
            },
            onLocationPermissionCardAction: { card in
                Task {
                    await detailViewModel.handleLocationPermissionCardAction(
                        threadID: threadID,
                        message: message,
                        card: card
                    )
                }
            },
            onWeatherConfigCardOpen: { payload in
                navigationCoordinator.activeWeatherConfigCard = payload
            },
            savingStructuredHealthCardIDs: detailViewModel.savingStructuredHealthCardIDs,
            savingNutritionCardIDs: detailViewModel.savingNutritionCardIDs,
            guideSendingQuestionIDs: stateStore.runs[threadID]?.guideID.map { Set([$0]) } ?? [],
            guideHomeDestinationBuilder: guideHomeDestinationBuilder,
            guideMetricSectionsProvider: { threadID in
                await detailViewModel.loadGuideMetricSections(threadID: threadID)
            },
            onStructuredHealthCardAction: handleStructuredHealthCardAction,
            onStructuredHealthCardOpenPreview: openStructuredHealthCardPreview,
            onNutritionCardAction: handleNutritionCardAction,
            onCaptureAttachmentsPicked: { card, attachments in
                Task {
                    await detailViewModel.submitInlineCaptureCardAttachments(
                        threadID: threadID,
                        message: message,
                        card: card,
                        attachments: attachments
                    )
                }
            },
            onCaptureCancel: { card in
                Task {
                    await detailViewModel.cancelInlineCaptureCard(
                        threadID: threadID,
                        message: message,
                        card: card
                    )
                }
            },
            onSmallTaskCardOpen: { payload in
                navigationCoordinator.activeSmallTaskPayload = payload
            },
            onGuideQuestionTap: { question in
                detailViewModel.delivery.insertGuideQuestion(question, in: threadID)
            },
            onPresentToolPreview: { prompt, renderContext in
                detailViewModel.presentToolDetailPreview(prompt: prompt, renderContext: renderContext)
            },
            fileTransferService: detailViewModel.attachmentFileTransferService,
            medicalQueryAPI: detailViewModel.sparkMedicalQueryAPI,
            cachedMemberCompleteData: detailViewModel.delivery.cachedMemberCompleteData,
            onHealthResourceUnavailableTap: {
                detailViewModel.notifyHealthResourceUnavailable()
            },
            healthResourceDestinationFactory: { reference in
                AnyView(
                    HealthResourceReferenceDestination(
                        reference: reference,
                        medicalQueryAPI: detailViewModel.sparkMedicalQueryAPI,
                        fileTransferService: detailViewModel.attachmentFileTransferService,
                        memberContextStore: memberContextStore,
                        notificationClient: detailViewModel.chatNotificationClient,
                        cachedCompleteData: detailViewModel.delivery.cachedMemberCompleteData,
                        onCompleteDataPatched: { detailViewModel.updateCachedMemberCompleteData($0) },
                        logger: detailViewModel.chatLogger
                    )
                )
            }
        )
    }

    private func handleStructuredHealthCardAction(_ action: ChatStructuredHealthCardAction) {
        Task {
            await detailViewModel.handleStructuredHealthCardAction(
                threadID: threadID,
                message: message,
                action: action
            )
        }
    }

    private func openStructuredHealthCardPreview(
        blockID: UUID,
        item: ChatStructuredHealthCardItem,
        message: ChatMessage
    ) {
        guard ChatStructuredHealthCardPreviewAdapter.supportsPreview(item) else { return }
        navigationCoordinator.activeStructuredHealthPreview = ChatStructuredHealthCardPreviewContext(
            threadID: threadID,
            messageClientID: message.clientMessageID,
            blockID: blockID,
            item: item
        )
    }

    private func handleNutritionCardAction(_ action: ChatNutritionCardAction) {
        Task {
            await detailViewModel.handleNutritionCardAction(
                threadID: threadID,
                message: message,
                action: action
            )
        }
    }



    private func billingEstimate(for message: ChatMessage) -> ChatBillingEstimate? {
        guard message.role == .assistant else { return nil }
        guard let summary = message.usageSummary, summary.totalTokens > 0 || summary.estimatedAmount > 0 else {
            return nil
        }
        return ChatBillingEstimate.make(summary: summary)
    }

    private func toolMeta() -> (name: String, content: String)? {
        if let block = message.blocks.last(where: { $0.kind == .tool }),
           let rawContent = block.text?.trimmingCharacters(in: .whitespacesAndNewlines),
           rawContent.isEmpty == false {
            return (
                ChatToolRuntimeAttachmentBuilder.localizedDisplayName(for: block.toolName),
                rawContent
            )
        }
        let name = ChatMessageMetadata(message: message).toolName ?? ""
        let rawContent = ChatMessageMetadata(message: message).toolContent ?? ""
        guard rawContent.isEmpty == false else { return nil }
        return (ChatToolRuntimeAttachmentBuilder.localizedDisplayName(for: name), rawContent)
    }

    private func operationalMeta() -> (state: String, description: String)? {
        guard message.deliveryState == .sending else { return nil }
        let metadata = ChatMessageMetadata(message: message)
        let storedState = metadata.operationalState ?? ""
        let storedDesc = metadata.operationalDescription ?? ""
        if storedState.isEmpty == false || storedDesc.isEmpty == false {
            return (storedState, storedDesc)
        }
        guard let tool = toolMeta() else { return nil }
        return ChatToolRuntimeAttachmentBuilder.makeOperationalMeta(
            toolName: ChatMessageMetadata(message: message).toolName,
            toolContent: tool.content
        )
    }

    private func knowledgeCards(from message: ChatMessage) -> [ChatKnowledgeCard] {
        let cards = message.blocks.flatMap(\.knowledgeCards)
        return cards.isEmpty ? ChatMessageMetadata(message: message).knowledgeCards : cards
    }

    private func combinedKnowledgeCards(for message: ChatMessage, metadata: ChatMessageMetadata? = nil) -> [ChatKnowledgeCard] {
        let persisted = metadata?.knowledgeCards ?? knowledgeCards(from: message)
        let generated = uiStateStore.knowledgeCards(for: message.id)
        var dedup: Set<String> = []
        var merged: [ChatKnowledgeCard] = []
        for card in persisted + generated {
            let normalizedTitle = card.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let normalizedContent = card.content.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let key = "\(normalizedTitle)|\(normalizedContent)"
            guard dedup.insert(key).inserted else { continue }
            merged.append(card)
        }
        return merged
    }

    private func formatReasoningTime(_ durationMs: Int64?) -> String? {
        guard let durationMs, durationMs > 0 else { return nil }
        let seconds = Double(durationMs) / 1_000
        if seconds < 60 {
            return String(format: "%.1fs", seconds)
        }
        let minutes = Int(seconds) / 60
        let remainSeconds = seconds.truncatingRemainder(dividingBy: 60)
        return String(format: "%dm %.1fs", minutes, remainSeconds)
    }

    private func openNetworkSearch(with text: String) {
        let keyword = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard keyword.isEmpty == false else { return }
        let escaped = keyword.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? keyword
        guard let url = URL(string: "https://www.bing.com/search?q=\(escaped)") else { return }
        UIApplication.shared.open(url)
    }

    private func saveMessageToKnowledge(_ message: ChatMessage) {
        guard uiStateStore.isMessageSaving(message.id) == false else { return }
        guard uiStateStore.isMessageSaved(message.id) == false else { return }
        Task {
            guard await actionState.beginSavingMessage(message.id) else { return }
            await MainActor.run {
                uiStateStore.setMessageSaving(true, for: message.id)
            }
            defer {
                Task {
                    await actionState.endSavingMessage(message.id)
                    await MainActor.run {
                        uiStateStore.setMessageSaving(false, for: message.id)
                    }
                }
            }
            do {
                try await messageActionUseCase.saveMessageToKnowledge(
                    content: messagePlainText(message),
                    detailViewModel: detailViewModel
                )
                await MainActor.run {
                    uiStateStore.setMessageSaved(true, for: message.id)
                }
            } catch {
                logger.error("保存消息到知识库失败：\(error.localizedDescription)", module: .general)
            }
        }
    }

    private func toggleTranslate(_ message: ChatMessage) {
        if uiStateStore.translatedText(for: message.id)?.isEmpty == false {
            uiStateStore.setTranslatedText(nil, for: message.id)
            return
        }
        guard uiStateStore.isTranslating(message.id) == false else { return }
        Task {
            guard await actionState.beginTranslating(message.id) else { return }
            await MainActor.run {
                uiStateStore.setTranslating(true, for: message.id)
            }
            defer {
                Task {
                    await actionState.endTranslating(message.id)
                    await MainActor.run {
                        uiStateStore.setTranslating(false, for: message.id)
                    }
                }
            }
            do {
                let translated = try await messageActionUseCase.translate(messagePlainText(message), detailViewModel: detailViewModel)
                await MainActor.run {
                    uiStateStore.setTranslatedText(translated.trimmingCharacters(in: .whitespacesAndNewlines), for: message.id)
                }
            } catch {
                await MainActor.run {
                    uiStateStore.setTranslatedText(nil, for: message.id)
                }
            }
        }
    }

    private func handleTaskCardAction(_ action: TaskCard.Action) {
        switch action {
        case .confirm(let card):
            confirmTaskCard(card, action: action)
        case .ignore(let card), .setMember(let card, _):
            guard let message = messageContainingTaskCard(cardID: card.id) else { return }
            Task {
                await detailViewModel.handleTaskCardAction(threadID: threadID, message: message, action: action)
            }
        }
    }

    private func openTaskCard(_ card: TaskCard) {
        if card.status == .confirmed, let taskID = resolvedTaskID(for: card) {
            navigationCoordinator.activeTaskDetailMode = .normal(taskID: taskID)
            return
        }
        if card.status == .confirmed {
            navigationCoordinator.activeTaskDetailMode = .preview(TaskCardPreviewContext(
                threadID: threadID,
                messageClientID: message.clientMessageID,
                card: card
            ))
            return
        }
        navigationCoordinator.activeTaskDetailMode = .preview(TaskCardPreviewContext(
            threadID: threadID,
            messageClientID: message.clientMessageID,
            card: card
        ))
    }

    private func resolvedTaskID(for card: TaskCard) -> Int? {
        if let taskID = card.confirmedTask {
            return taskID
        }
        guard !card.businessID.isEmpty, !card.businessType.isEmpty else { return nil }
        return taskManager.tasks.first(where: {
            $0.businessType == card.businessType && $0.businessID == card.businessID
        })?.id
    }

    private func confirmTaskCard(_ card: TaskCard, action: TaskCard.Action) {
        guard uiStateStore.isTaskCardLoading(card.id) == false else { return }
        guard let message = messageContainingTaskCard(cardID: card.id) else { return }
        Task {
            guard await actionState.beginTaskCardLoading(card.id) else { return }
            await MainActor.run {
                uiStateStore.setTaskCardLoading(true, for: card.id)
            }
            defer {
                Task {
                    await actionState.endTaskCardLoading(card.id)
                    await MainActor.run {
                        uiStateStore.setTaskCardLoading(false, for: card.id)
                    }
                }
            }
            await detailViewModel.handleTaskCardAction(
                    threadID: threadID,
                    message: message,
                    action: action
            )
        }
    }

    private func messageContainingTaskCard(cardID: Int) -> ChatMessage? {
        // Card IDs can recur across different messages. Operate on the tapped row only.
        guard let row = stateStore.timeline[threadID].rows.first(where: {
            $0.clientMessageID == baseMessage.clientMessageID
        }), row.deliveryState != .sending else { return nil }
        let cards = row.blocks.flatMap(\.taskCards)
        return cards.contains { $0.id == cardID && $0.status == .pending } ? row : nil
    }

    private func generateKnowledgeCardsPreview(for message: ChatMessage, metadata: ChatMessageMetadata? = nil) {
        guard message.role == .assistant else { return }
        guard combinedKnowledgeCards(for: message).isEmpty else {
            logger.debug("知识卡预览已存在，跳过重新生成，message=\(message.id.uuidString)", module: .general)
            return
        }
        let resolved = metadata ?? ChatMessageMetadata(message: message)
        let card = messageActionUseCase.buildKnowledgePreviewCard(message: message, metadata: resolved)
        uiStateStore.setKnowledgeCards([card], for: message.id)
        logger.info("知识卡预览已生成，message=\(message.id.uuidString), title=\(card.title)", module: .general)
    }

    private func saveKnowledgeCard(_ card: ChatKnowledgeCard, from message: ChatMessage) {
        guard uiStateStore.isKnowledgeCardSaving(card.id) == false else { return }
        guard uiStateStore.isKnowledgeCardSaved(card.id) == false else { return }
        Task {
            guard await actionState.beginSavingKnowledgeCard(card.id) else { return }
            await MainActor.run {
                uiStateStore.setKnowledgeCardSaving(true, for: card.id)
            }
            defer {
                Task {
                    await actionState.endSavingKnowledgeCard(card.id)
                    await MainActor.run {
                        uiStateStore.setKnowledgeCardSaving(false, for: card.id)
                    }
                }
            }
            do {
                try await messageActionUseCase.saveKnowledgeCard(card, detailViewModel: detailViewModel)
                await MainActor.run {
                    uiStateStore.setKnowledgeCardSaved(true, for: card.id)
                }
                logger.info("知识卡保存成功，message=\(message.id.uuidString), card=\(card.id.uuidString)", module: .general)
            } catch {
                logger.error("知识卡保存失败：\(error.localizedDescription)", module: .general)
            }
        }
    }

    private func translatedText(for message: ChatMessage, metadata: ChatMessageMetadata? = nil) -> String? {
        if let local = uiStateStore.translatedText(for: message.id), local.isEmpty == false {
            return local
        }
        if let blockText = message.blocks.last(where: { $0.kind == .translatedText })?.text,
           blockText.isEmpty == false {
            return blockText
        }
        let attachment = metadata?.translatedText ?? ChatMessageMetadata(message: message).translatedText
        return attachment?.isEmpty == false ? attachment : nil
    }

    private func messagePlainText(_ message: ChatMessage) -> String {
        message.blocks
            .filter { $0.kind == .text || $0.kind == .tool || $0.kind == .error || $0.kind == .assistantStatusCard }
            .compactMap(\.text)
            .joined(separator: "\n")
    }


}

struct ChatSelectableTextPayload: Identifiable {
    let id = UUID()
    let title: String
    let text: String
}

/// Only mounted on the latest complete answer. No additional model request,
/// no automatic submission and no replacement of an unfinished draft.
private struct ChatConsultationNextSteps: View {
    let message: ChatMessage
    let stateStore: ChatStateStore
    @ObservedObject var memberContextStore: MemberContextStore
    let api: SparkMedicalQueryAPI
    @State private var recheckMember: Member?
    @State private var savedPlan: RecheckPlan?

    private var member: Member? {
        guard let thread = stateStore.selectedThread, thread.id == message.threadID,
              let id = thread.memberID else { return nil }
        return memberContextStore.context.members.first { $0.id == id }
    }

    private var suggestions: [String] {
        let kinds = Set(message.blocks.map(\.kind))
        if kinds.contains(.sleepVisualization) {
            return ["哪些因素可能影响这次睡眠？", "下周可以如何跟踪变化？"]
        }
        if !kinds.isDisjoint(with: [.nutritionReadVisualization, .nutritionCards, .workoutVisualization, .stepVisualization, .energyVisualization]) {
            return ["如何理解这组数据的变化？", "帮我整理成明天的行动清单"]
        }
        if kinds.contains(.searchSummary) {
            return ["哪些结论有直接的资料支持？", "这些资料有哪些适用限制？"]
        }
        return ["请用简单的话概括重点", "接下来需要留意什么？"]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("继续追问").font(.subheadline.weight(.semibold))
                Spacer()
                Text("点选填入草稿").font(.caption).foregroundStyle(.secondary)
            }
            .padding(.vertical, 8)
            ForEach(suggestions, id: \.self) { text in
                Button {
                    guard stateStore.selectedThreadID == message.threadID, !stateStore.isSending else { return }
                    let original = stateStore.draft(for: message.threadID)
                    guard !original.hasSuffix(text) else { return }
                    stateStore.setDraft(original.isEmpty ? text : original + "\n" + text, for: message.threadID)
                } label: {
                    HStack {
                        Text(text).font(.subheadline).multilineTextAlignment(.leading)
                        Spacer()
                        Image(systemName: "arrow.down.left").font(.caption)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Divider()
            }
            if let member {
                Button {
                    recheckMember = member
                } label: {
                    Group {
                        if let savedPlan, savedPlan.memberId == member.id {
                            Label("\(member.name) · 已保存复查计划 · \(savedPlan.startDate)", systemImage: "checkmark.circle")
                        } else {
                            Label("为\(member.name)安排复查", systemImage: "calendar.badge.plus")
                        }
                    }
                    .font(.subheadline.weight(.medium))
                    .frame(minHeight: 44)
                }
            }
        }
        .task(id: message.clientMessageID) {
            savedPlan = nil
            let thread = message.threadID
            guard let member,
                  let link = stateStore.recheckLinks[thread],
                  link.member == member.id, link.message == message.clientMessageID,
                  let plans = try? await api.rechecks(for: member.id), !Task.isCancelled,
                  stateStore.recheckLinks[thread]?.plan == link.plan else { return }
            savedPlan = plans.first { $0.id == link.plan && $0.next != nil }
            if savedPlan == nil { stateStore.recheckLinks[thread] = nil }
        }
        .sheet(item: $recheckMember) { target in
            NavigationStack {
                RecheckPlanList(
                    memberID: target.id,
                    memberName: target.name,
                    api: api,
                    initialTitle: savedPlan?.memberId == target.id ? "" : "复查",
                    onSaved: { plan in
                        guard plan.memberId == member?.id else { return }
                        savedPlan = plan
                        stateStore.recheckLinks[message.threadID] = (message.clientMessageID, target.id, plan.id)
                    },
                    onStopped: { plan in
                        guard savedPlan?.id == plan.id else { return }
                        savedPlan = nil
                        stateStore.recheckLinks[message.threadID] = nil
                    }
                )
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { recheckMember = nil }
                    }
                }
            }
        }
    }
}
