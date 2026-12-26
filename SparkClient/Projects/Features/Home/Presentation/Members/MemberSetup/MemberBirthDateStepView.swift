import SwiftUI

struct MemberBirthDateStepView: View {
    @Binding var draft: MemberSetupDraft
    @State private var selection: Date?
    let onNext: () -> Void
    let onSkip: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                MemberSetupHeroView(
                    systemImage: "calendar.badge.clock",
                    accentColor: .systemGreen
                )

                MemberSetupStepperCard(
                    title: L10n.text("home.members.field.birth_date"),
                    subtitle: L10n.text("home.members.birth_date.subtitle", fallback: "年龄会影响健康建议与模块推荐"),
                    systemImage: "calendar"
                ) {
                    VStack(spacing: 16) {
                        DatePicker(
                            L10n.text("home.members.field.birth_date"),
                            selection: birthDateBinding,
                            in: ...Date(),
                            displayedComponents: .date
                        )
                        .datePickerStyle(.graphical)
                        .labelsHidden()

                        if let ageYears {
                            Label("年龄：\(ageYears) 岁", systemImage: "clock.badge.checkmark")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .symbolRenderingMode(.hierarchical)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 120)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle(L10n.text("home.members.field.birth_date"))
        .navigationBarTitleDisplayMode(.inline)
        .memberSetupBottomBar(
            primaryTitle: L10n.text("common.confirm") + " " + displayedDate.formatted(date: .abbreviated, time: .omitted),
            primaryEnabled: true,
            onPrimary: {
                draft.birthDate = displayedDate
                onNext()
            },
            secondaryTitle: L10n.text("common.skip", fallback: "跳过"),
            onSecondary: {
                draft.birthDate = nil
                selection = nil
                onSkip()
            }
        )
    }

    private var birthDateBinding: Binding<Date> {
        Binding(
            get: { displayedDate },
            set: { selection = $0 }
        )
    }

    private var displayedDate: Date {
        selection ?? draft.birthDate ?? Calendar.current.date(byAdding: .year, value: -24, to: Date()) ?? Date()
    }

    private var ageYears: Int? {
        guard let birthDate = selection ?? draft.birthDate else { return nil }
        return Calendar.current.dateComponents([.year], from: birthDate, to: Date()).year
    }
}
