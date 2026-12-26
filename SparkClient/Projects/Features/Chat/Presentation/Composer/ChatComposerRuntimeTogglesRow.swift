import SwiftUI

/// The consultation subject is a navigation choice, never a toggle that
/// silently rebinds an existing conversation.
struct ChatConsultationSubject: View {
    @ObservedObject var memberContextStore: MemberContextStore
    let boundMemberID: Int?
    let onSetMemberBinding: (Int?) -> Void
    @State private var choosing = false

    private var members: [Member] { memberContextStore.context.members }
    private var title: String {
        guard let id = boundMemberID else { return "不结合档案 · 选成员" }
        guard let member = members.first(where: { $0.id == id }) else { return "查看咨询对象" }
        return "为\(member.name)咨询"
    }

    var body: some View {
        Button {
            KeyboardDismissHelper.dismissKeyboard()
            choosing = true
        } label: {
            HStack(spacing: 5) {
                Image(systemName: boundMemberID == nil ? "person.slash" : "person.crop.circle.fill")
                Text(title).lineLimit(1)
                Image(systemName: "chevron.down").font(.caption2.bold())
            }
            .font(.footnote.weight(.medium))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color.accentColor.opacity(0.09), in: Capsule())
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.accentColor)
        .sheet(isPresented: $choosing) {
            ChatConsultationPicker(
                memberContextStore: memberContextStore,
                boundMemberID: boundMemberID,
                purpose: nil,
                onSetMemberBinding: onSetMemberBinding
            )
        }
    }
}

struct ChatConsultationPicker: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var memberContextStore: MemberContextStore
    let boundMemberID: Int?
    let purpose: String?
    let onSetMemberBinding: (Int?) -> Void
    @State private var adding = false

    var body: some View {
        NavigationStack {
            List {
                if let purpose {
                    Text(purpose).font(.subheadline).foregroundStyle(.secondary)
                } else {
                    Section {
                        choice(nil, name: "不结合档案")
                    } footer: {
                        Text("仅使用本次会话和主动发送的内容，可检索公开资料。不会检索家庭档案或个人记忆。")
                    }
                }
                Section {
                    ForEach(memberContextStore.context.members) { member in
                        choice(member.id, name: member.name)
                    }
                    Button { adding = true } label: {
                        Label(L10n.text("home.members.add.title"), systemImage: "plus.circle")
                            .frame(minHeight: 44)
                    }
                } header: {
                    Text("结合家庭档案")
                } footer: {
                    Text("可结合所选成员的健康摘要与个人记忆生成回答。切换对象将新开对话，当前内容和草稿留在原对话。")
                }
            }
            .navigationTitle("为谁咨询")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .sheet(isPresented: $adding) {
                CompatibleNavigationContainer {
                    AddFamilyMemberView(
                        mode: .create,
                        store: memberContextStore,
                        onCreatedMemberCompleted: { member in
                            memberContextStore.upsertAndSelect(member)
                            adding = false
                        }
                    )
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func choice(_ id: Int?, name: String) -> some View {
        Button {
            dismiss()
            if id != boundMemberID { onSetMemberBinding(id) }
        } label: {
            HStack {
                Label(name, systemImage: id == nil ? "person.slash" : "person.crop.circle")
                    .foregroundStyle(.primary)
                Spacer()
                if boundMemberID == id {
                    Image(systemName: "checkmark.circle.fill")
                } else {
                    Text("新建对话").font(.caption)
                }
            }
            .frame(minHeight: 44)
        }
    }
}
