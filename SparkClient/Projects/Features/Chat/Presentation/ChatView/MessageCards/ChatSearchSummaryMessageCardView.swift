import SwiftUI

struct ChatSearchSummaryMessageCardView: View {
    let payload: ChatSearchSummaryCardPayload
    @Environment(\.pauseChatFollowing) private var pauseChatFollowing
    @State private var isExpanded = false
    @State private var activeWebURL: IdentifiableURL?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                pauseChatFollowing()
                isExpanded.toggle()
            } label: {
                HStack {
                    Label(payload.references.isEmpty ? "未检索到参考资料" : "检索到 \(payload.references.count) 条资料", systemImage: "books.vertical")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption.bold())
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .accessibilityValue(isExpanded ? "已展开" : "已收起")

            ForEach(payload.references.prefix(isExpanded ? payload.references.count : 2)) { reference in
                referenceRow(reference)
            }

            if isExpanded {
                let terms = payload.keywords.joined(separator: " · ")
                if !terms.isEmpty {
                    Text(terms).font(.footnote).foregroundStyle(.secondary)
                }
                if !payload.providerName.isEmpty {
                    Text(payload.providerName).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .background(Color.accentColor.opacity(0.055), in: RoundedRectangle(cornerRadius: 14))
        .sheet(item: $activeWebURL) { item in
            SafariWebViewSheet(url: item.url).ignoresSafeArea()
        }
    }

    private func referenceRow(_ reference: ChatSearchSummaryReference) -> some View {
        let url = URL(string: reference.url)
        let canOpen = ["https", "http"].contains(url?.scheme?.lowercased() ?? "") && url?.host != nil
        return Button {
            if let url, canOpen { activeWebURL = IdentifiableURL(url: url) }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(reference.title.isEmpty ? reference.url : reference.title)
                        .font(.footnote.weight(.medium))
                        .lineLimit(isExpanded ? nil : 1)
                    HStack {
                        Text(reference.sourceName ?? url?.host ?? "").lineLimit(1)
                        if let date = reference.publishedAt {
                            Text(date, style: .date)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    if isExpanded, let snippet = reference.snippet, !snippet.isEmpty {
                        Text(snippet).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 4)
                Image(systemName: canOpen ? "arrow.up.right" : "link.badge.plus")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .opacity(canOpen ? 1 : 0)
            }
            .multilineTextAlignment(.leading)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .disabled(!canOpen)
    }
}
