import SwiftUI

extension ArchiveMetric {
    var title: String {
        switch self {
        case .weight: L10n.text("home.archive.weight")
        case .height: L10n.text("home.archive.height")
        case .sleep: L10n.text("home.archive.sleep")
        }
    }

    var unit: String {
        switch self {
        case .weight: "kg"
        case .height: "cm"
        case .sleep: L10n.text("home.archive.hours")
        }
    }

    var symbol: String {
        switch self {
        case .weight: "scalemass.fill"
        case .height: "ruler.fill"
        case .sleep: "moon.stars.fill"
        }
    }

    var color: Color {
        switch self {
        case .weight: .teal
        case .height: .blue
        case .sleep: .indigo
        }
    }

    func read(_ profile: SparkMedicalSyncAPI.RemoteMemberMedicalProfile?) -> Double? {
        if self == .sleep { return profile?.sleepHours }
        guard let value = profile?.extra?[rawValue], let number = Double(value), range.contains(number) else { return nil }
        return number
    }
}

struct ArchiveMetricEditor: View {
    let member: Member
    let focusedMetric: ArchiveMetric
    let profile: SparkMedicalSyncAPI.RemoteMemberMedicalProfile?
    let save: ([String: Double]) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focus: ArchiveMetric?
    @State private var drafts: [ArchiveMetric: String] = [:]
    @State private var isSaving = false
    @State private var error: String?

    private var changes: [String: Double]? {
        var values: [String: Double] = [:]
        for (metric, input) in drafts where !input.isEmpty {
            guard let value = metric.parse(input) else { return nil }
            values[metric.rawValue] = value
        }
        return values.isEmpty ? nil : values
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(ArchiveMetric.allCases) { metric in
                        field(metric)
                    }
                } header: {
                    Label(member.name, systemImage: "person.crop.circle")
                } footer: {
                    Text(L10n.text("home.archive.metrics.hint"))
                }

                if let error {
                    Text(error).foregroundStyle(.red)
                }
            }
            .disabled(isSaving)
            .navigationTitle(L10n.text("home.archive.metrics.edit"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.text("home.archive.cancel")) { dismiss() }.disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView()
                    } else {
                        Button(L10n.text("home.archive.save")) { submit() }.disabled(changes == nil)
                    }
                }
            }
        }
        .interactiveDismissDisabled(isSaving)
        .task { focus = focusedMetric }
        .presentationDetents([.large])
    }

    private func field(_ metric: ArchiveMetric) -> some View {
        let text = drafts[metric] ?? ""
        let previous = metric.read(profile)?.formatted(.number.precision(.fractionLength(0...2))) ?? L10n.text("home.archive.none")
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(metric.title, systemImage: metric.symbol)
                TextField(previous, text: Binding(get: { drafts[metric] ?? "" }, set: { drafts[metric] = $0 }))
                    .keyboardType(.decimalPad)
                    .focused($focus, equals: metric)
                    .multilineTextAlignment(.trailing)
                    .accessibilityLabel(metric.title)
                Text(metric.unit).foregroundStyle(.secondary)
            }
            if !text.isEmpty && metric.parse(text) == nil {
                Text(L10n.format("home.archive.metrics.range", metric.range.lowerBound.formatted(), metric.range.upperBound.formatted()))
                    .font(.caption).foregroundStyle(.red)
            }
        }
    }

    private func submit() {
        guard let changes, !isSaving else { return }
        isSaving = true
        error = nil
        focus = nil
        Task {
            defer { isSaving = false }
            do {
                try await save(changes)
                dismiss()
            } catch {
                self.error = L10n.text("home.archive.metrics.failure")
            }
        }
    }
}
