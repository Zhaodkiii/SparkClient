import SwiftUI

/// 流式回复工具块展示控制视图。
/// 单次 tool call 的 Block.status 是唯一状态源，不与整条助手消息的生成状态绑定。
struct ChatToolBlockStreamedPresentationView: View {
    /// 对应聊天消息中的 `.tool` 块（含 `toolCallID` 等）
    let toolBlock: ChatMessageBlock
    /// 消息渲染上下文（包含消息状态、样式等信息）
    let context: ChatRenderContext
    /// 工具块数据负载（工具名称、内容等）
    let tool: ChatToolBlockPayload
    /// 该工具调用是否已进入终态。
    let wantsResult: Bool

    var body: some View {
        Group {
            // 单个工具完成后立即切换，无需等待整个 Agent 回合结束。
            if wantsResult {
                ChatToolContentBlockView(
                    toolName: ChatToolRuntimeAttachmentBuilder.localizedDisplayName(for: tool.name),
                    toolContent: tool.content,
                    isStreaming: false,
                    onOpenDetail: {
                        guard let prompt = context.message.makeToolPreviewPrompt(forToolBlock: toolBlock) else { return }
                        context.onPresentToolPreview(prompt, context)
                    }
                )
            }
            // 否则 → 展示工具执行/加载中状态
            else {
                let invocationArguments = tool.invocationArguments
                let content: String = {
                    guard let invocationArguments, invocationArguments.isEmpty == false else { return "" }
                    return ToolPreviewPrompt.displayText(for: invocationArguments)
                }()
                // 构建工具执行状态元数据（状态标题 + 描述）
                let operational = ChatToolRuntimeAttachmentBuilder.makeOperationalMeta(
                    toolName: tool.name,
                    toolContent: content
                ) ?? (
                    state: ChatToolRuntimeAttachmentBuilder.localizedDisplayName(for: tool.name),
                    description: content
                )
                // 展示执行状态 UI
                ChatOperationalStatusBlockView(
                    operationalState: operational.state,
                    operationalDescription: operational.description
                )
            }
        }
    }
}
