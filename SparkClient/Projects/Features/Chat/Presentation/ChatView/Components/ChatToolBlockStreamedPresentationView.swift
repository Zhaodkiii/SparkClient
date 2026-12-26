import SwiftUI

/// Show only a localized operation and its own lifecycle. Detailed inputs and
/// results belong in the preview opened by the user.
struct ChatToolBlockStreamedPresentationView: View {
    let toolBlock: ChatMessageBlock
    let context: ChatRenderContext
    let tool: ChatToolBlockPayload
    let wantsResult: Bool

    private var running: Bool {
        context.message.deliveryState == .sending && !wantsResult && toolBlock.status != .failed
    }

    var body: some View {
        Button {
            guard let prompt = context.message.makeToolPreviewPrompt(forToolBlock: toolBlock) else { return }
            context.onPresentToolPreview(prompt, context)
        } label: {
            HStack(spacing: 10) {
                if running {
                    ProgressView().controlSize(.small).frame(width: 18)
                } else {
                    Image(systemName: toolBlock.status == .failed ? "exclamationmark.circle" : "checkmark")
                        .foregroundStyle(toolBlock.status == .failed ? Color.orange : Color.accentColor)
                        .frame(width: 18)
                }
                Text(ChatToolRuntimeAttachmentBuilder.localizedDisplayName(for: tool.name))
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 4)
                if !running {
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .disabled(running)
    }
}
