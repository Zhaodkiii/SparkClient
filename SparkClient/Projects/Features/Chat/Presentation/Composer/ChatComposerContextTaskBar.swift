import SwiftUI

struct ChatComposerContextTaskBar: View {
    let boundMemberID: Int?
    let isSending: Bool
    let smallTasks: [SmallTask]
    let healthResourceRefs: [HealthResourceRef]
    let onAskReport: () -> Void
    let onSmallTaskTapped: (SmallTask) -> Void
    let onHealthResourceTapped: (HealthResourceRef) -> Void
    let onRemoveHealthResourceRef: (HealthResourceRef) -> Void
    let onClearHealthResourceRefs: () -> Void

    var mode: ChatConsultationMode? = nil
    var onModeChange: ((ChatConsultationMode?) -> Void)? = nil

    var body: some View {
        if !healthResourceRefs.isEmpty {
            healthResourcePreviewStrip.padding(.horizontal, 12)
        } else if let mode {
            HStack {
                Label(mode.title, systemImage: mode.symbol)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                if mode == .report {
                    Button(boundMemberID == nil ? "选择成员档案" : "从档案选择", action: onAskReport)
                        .font(.footnote)
                        .frame(minHeight: 44)
                        .disabled(isSending)
                }
                Spacer()
                Button { onModeChange?(nil) } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("退出" + mode.title)
            }
            .padding(.leading, 16)
            .padding(.trailing, 8)
        } else if onModeChange != nil || !smallTasks.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    if let onModeChange {
                        modeButton(.symptoms, action: onModeChange)
                        modeButton(.report, action: onModeChange)
                        modeButton(.medicine, action: onModeChange)
                    }
                    ForEach(smallTasks) { task in
                        Button {
                            onSmallTaskTapped(task)
                        } label: {
                            ChatComposerContextPill(
                                icon: iconName(for: task),
                                title: task.name,
                                tint: task.source == .local ? .orange : .blue
                            )
                            .frame(minHeight: 44)
                        }
                        .disabled(isSending)
                    }
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 12)
            }
        }
    }

    private func modeButton(_ item: ChatConsultationMode, action: @escaping (ChatConsultationMode?) -> Void) -> some View {
        Button { action(item) } label: {
            ChatComposerContextPill(
                icon: item.symbol, title: item.title,
                tint: item == .symptoms ? .accentColor : item == .medicine ? .indigo : .teal
            )
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .disabled(isSending)
    }

    private var healthResourcePreviewStrip: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(Array(healthResourceRefs.enumerated()), id: \.element.id) { index, ref in
                        HanlinHealthResourceThumbnail(
                            ref: ref,
                            index: index + 1,
                            total: healthResourceRefs.count,
                            onTap: { onHealthResourceTapped(ref) },
                            onRemove: { onRemoveHealthResourceRef(ref) }
                        )
                    }
                }
                .padding(.horizontal, 2)
            }

            if healthResourceRefs.count > 1 {
                Button(action: onClearHealthResourceRefs) {
                    Text(L10n.text("chat.ask_report.strip.clear_all"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.text("chat.ask_report.strip.clear_all"))
            }
        }
    }

    private func iconName(for task: SmallTask) -> String {
        let trimmed = task.icon.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || UIImage(systemName: trimmed) == nil ? "checklist" : trimmed
    }
}

private struct ChatComposerContextPill: View {
    let icon: String
    let title: String
    let tint: Color

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))

            Text(title)
                .font(.footnote.weight(.medium))
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 12)
        .frame(minHeight: 34)
        .background(
            Capsule()
                .fill(tint.opacity(0.12))
        )
        .overlay(
            Capsule()
                .stroke(tint.opacity(0.18), lineWidth: 1)
        )
    }
}
