import Foundation
@testable import SparkClient

/// Synthetic payloads only. No tool registration, permission requests or network calls.
@MainActor
enum InteractionCardFixtures {
    static func make() -> [ChatMessageBlock] {
        let date = Date(timeIntervalSince1970: 1_735_689_600)
        let tool = SparkToolName.fetchStepDetails.rawValue
        let arguments = ["date": "2025-01-01"]
        let result = "当日步数 6,240 步"
        let question = ToolQuestionPrompt(questions: [
            .init(id: "range", question: "想查看哪段时间的记录？", options: [
                .init(id: "today", text: "今天"), .init(id: "week", text: "最近一周")
            ], allowsOther: true, selectionMode: .single)
        ])
        let member = ToolMemberSelectionPrompt(
            id: UUID(), toolName: tool, reason: "选择要查看的家庭成员", arguments: arguments
        )
        let reports = HealthResourceToolCandidatePrompt(threadID: UUID(), candidates: [
            .init(resourceType: "examination_report", resourceId: 42, memberId: 7, title: "年度体检报告",
                  occurredAt: "2025-01-01", institution: "示例医院", matchedFields: ["title"],
                  matchReason: "报告标题匹配", confidence: 0.95)
        ], maxSelectable: 1)
        let consent = ExternalToolDataSharePrompt(
            id: UUID(), providerCompany: "示例服务商", endpointLine: "https://example.invalid",
            modelLine: "测试模型", dataLines: [result], payloadBlocks: [
                .init(id: UUID(), toolAPIName: tool, friendlyTitle: "步数详情",
                      argumentsText: "2025-01-01", resultText: result, fullResultCharCount: result.count)
            ], privacyPolicyURL: URL(string: "https://example.invalid/privacy")
        )
        let task = TaskCard(
            id: 12, member: 7, creator: nil, title: "晚间散步", description: "记录今天的散步时间",
            type: .exercise, startTime: date, dueTime: date.addingTimeInterval(1800), repeatType: .daily,
            priority: .medium, businessType: "exercise", businessId: "12", source: .ai, status: .pending,
            extractPayload: [:], taskPayload: ["duration": "30"], similarityPayload: [:], ignoredReason: "",
            confirmedTask: nil, createdAt: date, updatedAt: date, localState: nil
        )
        let smallTask = SmallTask.createLocalTask(
            id: 13, name: "步数小结", brief: "汇总当天的步数记录", prompt: "汇总当天的步数",
            icon: "figure.walk", toolList: [tool]
        )
        return [
            .init(kind: .tool, text: result, toolName: tool, toolInvocationArguments: arguments,
                  toolCallID: "fixture-steps", orderKey: 1, createdAt: date, updatedAt: date),
            .init(kind: .deepThought, deepThoughtCard: .init(
                reasoningContent: "已整理当天的步数记录。", reasoningDurationMs: 1240,
                reasoningExpanded: false, reasoningVisibility: .summary
            ), orderKey: 2, createdAt: date, updatedAt: date),
            .init(kind: .pendingMemberToolCards, pendingMemberToolCards: [
                .init(toolName: tool, arguments: arguments, toolCallID: "fixture-member",
                      resumeMessages: [.init(role: .user, contentParts: [.imagePart(url: "https://example.invalid/test.png")]),
                                       .init(role: .tool, content: "ready", toolCallID: "fixture-member")], reason: member.reason, createdAt: date, updatedAt: date)
            ], orderKey: 3, createdAt: date, updatedAt: date),
            .init(kind: .toolQuestionCards, toolQuestionCards: [
                .init(completionID: UUID(), prompt: question, answers: [.init(questionID: "range", selectedOptionIDs: ["today"], otherText: nil)], status: .submitted, createdAt: date, updatedAt: date)
            ], orderKey: 4, createdAt: date, updatedAt: date),
            .init(kind: .toolMemberSelectionCards, toolMemberSelectionCards: [
                .init(completionID: UUID(), prompt: member, createdAt: date, updatedAt: date)
            ], orderKey: 5, createdAt: date, updatedAt: date),
            .init(kind: .healthResourceCandidateCards, healthResourceCandidateCards: [
                .init(completionID: UUID(), prompt: reports, createdAt: date, updatedAt: date)
            ], orderKey: 6, createdAt: date, updatedAt: date),
            .init(kind: .toolConsentCards, toolConsentCards: [
                .init(completionID: UUID(), prompt: consent, createdAt: date, updatedAt: date)
            ], orderKey: 7, createdAt: date, updatedAt: date),
            .init(kind: .locationPermissionCards, locationPermissionCards: [
                .init(completionID: UUID(), mode: .requestPermission, createdAt: date, updatedAt: date)
            ], orderKey: 8, createdAt: date, updatedAt: date),
            .init(kind: .weatherConfigCard, weatherConfigCard: .init(
                reason: .missingProvider, title: "配置天气服务", message: "请选择天气数据来源。"
            ), orderKey: 9, createdAt: date, updatedAt: date),
            .init(kind: .searchSummary, searchSummary: .init(
                providerName: "示例搜索", query: "记录步数", keywords: ["运动", "步数"],
                references: [.init(title: "如何查看步数记录", url: "https://example.invalid/steps",
                                  snippet: "按日期查看活动记录。", sourceName: "示例资料库", publishedAt: date)],
                totalEstimatedMatches: 1
            ), orderKey: 10, createdAt: date, updatedAt: date),
            .init(kind: .taskCards, taskCards: [task], orderKey: 11, createdAt: date, updatedAt: date),
            .init(kind: .smallTaskCard, smallTaskCard: .init(task: smallTask), orderKey: 12, createdAt: date, updatedAt: date),
            .init(kind: .assistantStatusCard, assistantStatusCard: .init(
                type: .interrupted, message: "回答已中断，可以重新生成。"
            ), orderKey: 13, createdAt: date, updatedAt: date),
            .init(kind: .chatGuideCard, chatGuideCard: .init(
                schemaVersion: 2, generatedAt: date, memberId: 7, metricSections: [],
                questions: [.init(id: "steps", title: "这周走了多少步？", prompt: "汇总一周步数", category: "movement")],
                questionGeneration: .init(state: .preset, memberId: 7)
            ), orderKey: 14, createdAt: date, updatedAt: date)
        ]
    }
}
