import Foundation

/// Owns conversation commands across screen navigation. Each command captures
/// its destination and input before any asynchronous work starts.
@MainActor
final class ChatDeliveryController {
    private let stateStore: ChatStateStore
    private let chatRepository: any ChatRepository
    private let sendMessageUseCase: SendChatMessageUseCase
    private let retryFailedMessageUseCase: RetryFailedMessageUseCase
    private let generateTitleUseCase: GenerateChatConversationTitleUseCase
    private let chatSyncSupervisor: ChatSyncSupervisor
    private let toolInteractionCoordinator: ToolInteractionCoordinator
    private let notificationClient: any NotificationClient
    private let aiConfigCenter: AIConfigCenter
    private let guideQuestionClickReporter: (any ChatGuideQuestionClickReporting)?
    private let logger: Logger
    private let timeline: ChatTimelineController

    private var titles: [UUID: (id: UUID, task: Task<Void, Never>)] = [:]
    private var clearing: Set<UUID> = []
    var cachedMemberCompleteData: SparkMedicalSyncAPI.RemoteMemberCompleteData?

    init(
        stateStore: ChatStateStore,
        chatRepository: any ChatRepository,
        sendMessageUseCase: SendChatMessageUseCase,
        retryFailedMessageUseCase: RetryFailedMessageUseCase,
        generateTitleUseCase: GenerateChatConversationTitleUseCase,
        chatSyncSupervisor: ChatSyncSupervisor,
        toolInteractionCoordinator: ToolInteractionCoordinator,
        notificationClient: any NotificationClient,
        aiConfigCenter: AIConfigCenter,
        guideQuestionClickReporter: (any ChatGuideQuestionClickReporting)?,
        logger: Logger,
        timeline: ChatTimelineController
    ) {
        self.stateStore = stateStore
        self.chatRepository = chatRepository
        self.sendMessageUseCase = sendMessageUseCase
        self.retryFailedMessageUseCase = retryFailedMessageUseCase
        self.generateTitleUseCase = generateTitleUseCase
        self.chatSyncSupervisor = chatSyncSupervisor
        self.toolInteractionCoordinator = toolInteractionCoordinator
        self.notificationClient = notificationClient
        self.aiConfigCenter = aiConfigCenter
        self.guideQuestionClickReporter = guideQuestionClickReporter
        self.logger = logger
        self.timeline = timeline
    }

    func reset() {
        cachedMemberCompleteData = nil
        for title in titles.values { title.task.cancel() }
        titles.removeAll()
        clearing.removeAll()
    }

    /// Suggestions follow the same explicit send path as typed text.
    func insertGuideQuestion(_ question: ChatGuideQuestion, in threadID: UUID) {
        guard stateStore.selectedThreadID == threadID, stateStore.runs[threadID] == nil else { return }
        let previous = stateStore.draft(for: threadID)
        let prompt = question.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !previous.hasSuffix(prompt) else { return }
        stateStore.setDraft(previous.isEmpty ? prompt : previous + "\n" + prompt, for: threadID)
        if let id = question.serverQuestionId, let reporter = guideQuestionClickReporter {
            Task { await reporter.reportClick(serverQuestionId: id) }
        }
    }

    func startSendingCurrentDraft(in threadID: UUID, sendsOriginalImagesToAI: Bool) {
        launch(in: threadID, originals: sendsOriginalImagesToAI)
    }

    @discardableResult
    func startSmallTask(_ task: SmallTask, in threadID: UUID, sendsOriginalImagesToAI: Bool = false) -> Bool {
        launch(in: threadID, smallTask: task, originals: sendsOriginalImagesToAI) != nil
    }

    func cancelCurrentGeneration(in threadID: UUID) {
        stateStore.runs[threadID]?.cancel()
    }

    /// Capture the composer and the destination before the first suspension.
    @discardableResult
    private func launch(
        in thread: UUID, smallTask: SmallTask? = nil,
        originals: Bool = false, regenerate: Bool = false, retryBefore: ChatMessage? = nil
    ) -> ChatGeneration? {
        guard !clearing.contains(thread), stateStore.runs[thread] == nil else { return nil }
        let draft = stateStore.composerDraft(for: thread)
        let consume = !regenerate
        let refs = consume ? draft.pendingHealthResourceRefs : []
        let member = stateStore.threadItems.first { $0.id == thread }?.thread.memberID
        if consume {
            guard draft.hasVisualContent || smallTask != nil,
                  !stateStore.hasBlockingPreparedAttachmentWork(for: thread) else { return nil }
            do {
                try HealthResourceSendValidator.validate(refs: refs, threadMemberID: member)
            } catch {
                notificationClient.info(error.localizedDescription, title: nil, source: "chat.ask_report.send")
                return nil
            }
        }
        let run = ChatGeneration(thread)
        if let retryBefore, !retryBefore.blocks.isEmpty,
           retryBefore.blocks.allSatisfy({ $0.kind == .error || $0.kind == .assistantStatusCard }) {
            run.replacingFailureID = retryBefore.clientMessageID
        }
        let prepared = consume ? stateStore.preparedAttachments(for: thread) : []
        let mode = consume && smallTask == nil && refs.isEmpty ? draft.consultationMode : nil
        let question = mode?.question(draft.trimmedText) ?? draft.text
        let flags = draft.runtimeFlags
        let cache = cachedMemberCompleteData
        let interaction = toolInteractionCoordinator
        let runID = run.id
        run.cancelInteraction = { [weak interaction] in interaction?.cancelRun(runID) }
        timeline.prepareToSend(thread)
        stateStore.begin(run)
        if !regenerate {
            let text = smallTask?.name ?? question
            if !text.isEmpty {
                stateStore.showPending(ChatMessage(
                    id: run.userID, threadID: thread, role: .user,
                    blocks: [ChatMessageBlock(kind: .text, text: text)],
                    clientMessageID: run.userID, deliveryState: .pending, modelName: "user"
                ))
            }
            if consume { stateStore.consumeDraft(for: thread) }
        }
        stateStore.requestScrollToBottom(for: thread)
        let inference = ChatOrchestratorInferenceOptions(
            useTools: flags.useTools, useKnowledgeBag: flags.useKnowledgeBag,
            useWebSearch: flags.useWebSearch, reasoningEnabled: flags.reasoningEnabled,
            reasoningEffortTier: flags.reasoningEffortTier
        )
        let store = stateStore
        let started: @MainActor @Sendable (ChatMessage) -> Void = { [weak store, weak run] message in
            guard let run, let store, store.runs[thread] === run else { return }
            store.integrate([message], threadID: thread)
        }
        let sink: ChatLiveSink = { [weak store, weak run] blocks in
            guard let run else { return }
            store?.renderLive(blocks, for: run)
        }
        run.task = Task { [self] in
            defer {
                if store.runs[thread] === run {
                    store.reconcilePending(threadID: thread, saved: run.userPersisted)
                    if consume && !run.userPersisted { store.restoreUnsent(draft, for: thread) }
                    store.finish(run)
                }
                run.task = nil
            }
            do {
                try run.token.checkCancellation()
                let result = try await ChatRunScope.$id.withValue(run.id) {
                    try await ChatRunScope.$sink.withValue(sink) {
                        await aiConfigCenter.clearRuntimeOverride(for: .chat)
                        let reasoning = (try? await aiConfigCenter.effectiveScenarioBundles())?
                            .chatReasoningContext(selectedModelName: flags.selectedChatModelName) ?? .unknown
                        try run.token.checkCancellation()
                        if regenerate {
                            return try await sendMessageUseCase.executeRegenerateReply(
                                threadID: thread, retryBefore: retryBefore, memberID: member, selectedChatModelName: flags.selectedChatModelName,
                                assistantClientMessageID: run.id, inference: inference, modelReasoning: reasoning,
                                cancellationToken: run.token, onAssistantStarted: started, cachedMemberCompleteData: cache
                            )
                        }
                        return try await sendMessageUseCase.execute(
                            threadID: thread, memberID: member, userInput: question,
                            composerAttachments: consume ? draft.attachments : [], preparedAttachments: prepared,
                            healthResourceRefs: refs, selectedChatModelName: flags.selectedChatModelName,
                            userClientMessageID: run.userID, assistantClientMessageID: run.id,
                            inference: inference, modelReasoning: reasoning, smallTask: smallTask,
                            sendsOriginalImagesToAI: originals, cancellationToken: run.token,
                            onUserMessagePersisted: { saved in
                                await MainActor.run {
                                    guard store.runs[thread] === run else { return }
                                    run.userPersisted = true
                                    store.reconcilePending(threadID: thread, saved: true)
                                    store.integrate([saved], threadID: thread)
                                    if consume { store.releasePreparedAttachments(draft) }
                                }
                            }, onAssistantStarted: started, cachedMemberCompleteData: cache
                        )
                    }
                }
                guard store.runs[thread] === run else { return }
                guard let result else { return }
                store.integrate([result], threadID: thread)
                if let retryBefore, run.replacingFailureID != nil {
                    await deleteMessage(retryBefore)
                }
                maybeGenerateConversationTitle(threadID: thread, isRegenerate: regenerate)
            } catch {
                guard store.runs[thread] === run else { return }
                let stopped = error is CancellationError || run.token.isCancelled
                let message = stopped ? L10n.text("chat.generation.interrupted") : error.localizedDescription
                let status = ChatAssistantStatusCardPayload(type: stopped ? .interrupted : .sendFailed, message: message)
                let finalized = await sendMessageUseCase.finalizeInterruptedAssistantMessage(
                    statusCard: status, assistantClientMessageID: run.id
                )
                guard store.runs[thread] === run else { return }
                if finalized {
                    let rows = await chatRepository.loadMessages(clientMessageIDs: [run.id])
                    if store.runs[thread] === run {
                        store.integrate(rows, threadID: thread)
                        if !stopped, !rows.isEmpty, let retryBefore, run.replacingFailureID != nil {
                            await deleteMessage(retryBefore)
                        }
                    }
                } else if !stopped {
                    if store.selectedThreadID == thread {
                        notificationClient.error(message, title: L10n.text("common.error"), source: "chat.send")
                    }
                }
            }
            if let row = await chatRepository.loadThreadListItem(threadID: thread), store.runs[thread] === run {
                store.upsertThreadListItem(row)
            }
        }
        return run
    }

    func retryFailedMessage(clientMessageID: UUID) async {
        logger.info("重试失败消息开始，clientMessageID=\(shortID(clientMessageID))", module: .general)
        do {
            try await retryFailedMessageUseCase.execute(clientMessageID: clientMessageID)
            try await chatSyncSupervisor.syncNow()
            if let threadID = stateStore.selectedThreadID {
                let messages = await chatRepository.loadMessages(clientMessageIDs: [clientMessageID])
                stateStore.updateMessages(messages, for: threadID)
            }
            logger.info("重试失败消息完成，clientMessageID=\(shortID(clientMessageID))", module: .general)
        } catch {
            logger.error("重试失败消息失败：\(error.localizedDescription)", module: .general)
            notificationClient.error(error.localizedDescription, title: L10n.text("common.error"), source: "chat.retry")
        }
    }

    func retryLatestConversationFailure(for threadID: UUID, preferredClientMessageID: UUID? = nil) async {
        guard stateStore.runs[threadID] == nil else { return }
        let messages = stateStore.persistedMessages(for: threadID)
        if let preferredClientMessageID,
           messages.contains(where: { $0.clientMessageID == preferredClientMessageID && $0.deliveryState == .failed && $0.role == .user }) {
            await retryFailedMessage(clientMessageID: preferredClientMessageID)
            return
        }
        let target = messages.last { row in
            row.role == .assistant && row.deliveryState == .failed &&
                (preferredClientMessageID == nil || preferredClientMessageID == row.clientMessageID)
        }
        if let target {
            let run = launch(in: threadID, regenerate: true, retryBefore: target)
            await run?.task?.value
        } else if preferredClientMessageID == nil,
                  let failed = messages.last(where: { $0.deliveryState == .failed && $0.role == .user }) {
            await retryFailedMessage(clientMessageID: failed.clientMessageID)
        } else if preferredClientMessageID == nil {
            await regenerateLatestAssistantReply(for: threadID)
        }
    }

    /// 清空指定会话的所有历史消息，保留会话本身与参数配置。
    func clearMessages(for threadID: UUID) async {
        guard clearing.insert(threadID).inserted else { return }
        let epoch = stateStore.sessionEpoch
        defer { if epoch == stateStore.sessionEpoch { clearing.remove(threadID) } }
        titles.removeValue(forKey: threadID)?.task.cancel()
        if let run = stateStore.runs[threadID] {
            run.cancel()
            await run.task?.value
        }
        do {
            guard epoch == stateStore.sessionEpoch else { return }
            try await chatSyncSupervisor.clearHistory(threadID: threadID)
            guard epoch == stateStore.sessionEpoch else { return }
            await timeline.didClear(threadID)
            guard epoch == stateStore.sessionEpoch else { return }
            stateStore.clearDraft(for: threadID)
            if let row = await chatRepository.loadThreadListItem(threadID: threadID), epoch == stateStore.sessionEpoch {
                stateStore.upsertThreadListItem(row)
            }
        } catch {
            if epoch == stateStore.sessionEpoch {
                notificationClient.error(error.localizedDescription, title: nil, source: "chat.clear")
            }
        }
    }

    func regenerateLatestAssistantReply(for threadID: UUID) async {
        let run = launch(in: threadID, regenerate: true)
        await run?.task?.value
    }

    func deleteMessage(_ message: ChatMessage) async {
        let id = message.threadID
        let epoch = stateStore.sessionEpoch
        if let run = stateStore.runs[id], run.id == message.clientMessageID || run.userID == message.clientMessageID {
            run.cancel()
            await run.task?.value
        }
        guard stateStore.sessionEpoch == epoch else { return }
        do {
            try await chatRepository.softDeleteMessage(clientMessageID: message.clientMessageID)
            guard stateStore.sessionEpoch == epoch else { return }
            stateStore.removeMessage(message.clientMessageID, from: id)
        } catch {
            notificationClient.error(error.localizedDescription, title: nil, source: "chat.deleteMessage")
        }
    }

    private func maybeGenerateConversationTitle(threadID: UUID, isRegenerate: Bool) {
        guard !isRegenerate else { return }
        titles[threadID]?.task.cancel()
        let generation = UUID()
        let cachedThread = stateStore.threadItems.first(where: { $0.id == threadID })?.thread
        let cachedMessages = Array(stateStore.persistedMessages(for: threadID).prefix(32))
        let selectedModelName = stateStore.composerDraft(for: threadID).runtimeFlags.selectedChatModelName

        let task = Task { @MainActor in
            defer {
                if titles[threadID]?.id == generation { titles.removeValue(forKey: threadID) }
            }
            do {
                let thread = await chatRepository.loadThread(id: threadID) ?? cachedThread
                let currentTitle = thread?.title ?? ChatSessionTitle.defaultSentinel
                let preferredModel = selectedModelName ?? thread?.currentModelName
                let request = GenerateChatConversationTitleUseCase.Request(
                    threadID: threadID,
                    messages: cachedMessages,
                    currentTitle: currentTitle,
                    isRegenerate: isRegenerate,
                    preferredModelName: preferredModel,
                    languageCode: Locale.current.language.languageCode?.identifier
                )
                guard let result = try await generateTitleUseCase(request) else { return }
                guard titles[threadID]?.id == generation, !Task.isCancelled else {
                    logger.debug(
                        "Chat 会话标题忽略过期结果，thread=\(shortID(threadID)), generation=\(generation)",
                        module: .general
                    )
                    return
                }
                if let listItem = await chatRepository.loadThreadListItem(threadID: result.thread.id),
                   titles[threadID]?.id == generation, !Task.isCancelled {
                    stateStore.upsertThreadListItem(listItem)
                }
            } catch {
                logger.warning(
                    "Chat 会话标题生成失败，thread=\(shortID(threadID)), error=\(error.localizedDescription)",
                    module: .general
                )
            }
        }
        titles[threadID] = (generation, task)
    }

    private func shortID(_ value: UUID?) -> String {
        guard let value else { return "-" }
        return String(value.uuidString.prefix(8))
    }
}
