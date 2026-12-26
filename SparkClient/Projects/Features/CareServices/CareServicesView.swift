import SwiftUI

struct CareServicesView: View {
    @ObservedObject var home: HomeViewModel
    @ObservedObject var members: MemberContextStore
    let dependencies: HomeFeatureDependencies
    let session: UserSession
    let openConsultation: (ChatQuickStartMode) async -> Void
    @State private var startingConsultation = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var summary: RecheckPlan?
    @State private var loadFailed = false
    @State private var fetching = true

    private var member: Member? {
        guard members.activeAccountID == session.accountID else { return nil }
        return members.context.members.first { $0.id == home.selectedMemberID }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if let member {
                    MainNavigationLink {
                        RecheckPlanList(memberID: member.id, memberName: member.name,
                                        api: dependencies.medicalQueryAPI, initialTitle: "")
                    } label: { nextVisit(member) }
                    .buttonStyle(.plain)
                } else {
                    Button { dependencies.routeStore.route(to: .home) } label: {
                        Label(L10n.text("care.choose"), systemImage: "person.crop.circle.badge.plus")
                            .frame(maxWidth: .infinity, minHeight: 56)
                    }.buttonStyle(.bordered)
                }
                group(L10n.text("care.medical")) {
                    Button { start(.reportInterpretation) } label: {
                        tile(L10n.text("care.reports"), L10n.text("care.reports.hint"), "doc.text.magnifyingglass", .blue)
                    }
                    Button { start(.checkupPlan) } label: {
                        tile(L10n.text("care.checkup"), L10n.text("care.checkup.hint"), "list.clipboard.fill", .indigo)
                    }
                    if let query = L10n.text("care.hospital.query").addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                       let url = URL(string: "https://maps.apple.com/?q=\(query)") {
                        Link(destination: url) { tile(L10n.text("care.hospital"), L10n.text("care.hospital.hint"), "cross.case.fill", .teal) }
                    }
                    Button { dependencies.routeStore.route(to: .chatList) } label: {
                        tile(L10n.text("care.chat"), L10n.text("care.chat.hint"), "bubble.left.and.text.bubble.right.fill", .cyan)
                    }
                }
                if let member {
                    group(L10n.text("care.meds")) {
                        medical(.medication, L10n.text("care.meds.today"), L10n.text("care.meds.today.hint"), "pills.fill", .orange)
                        medical(.medicationPlans, L10n.text("care.meds.plan"), L10n.text("care.meds.plan.hint"), "calendar.badge.clock", .purple)
                        MainNavigationLink {
                            HomeMedicalRouteSupport.familyMedicineCabinetView(
                                memberID: member.id, homeViewModel: home, dependencies: dependencies)
                        } label: {
                            tile(L10n.text("care.meds.cabinet"), L10n.text("care.meds.cabinet.hint"), "shippingbox.fill", .brown)
                        }
                        MainNavigationLink {
                            RecheckPlanList(memberID: member.id, memberName: member.name,
                                api: dependencies.medicalQueryAPI, initialTitle: "")
                        } label: { tile(L10n.text("care.follow"), L10n.text("care.follow.hint"), "calendar", .blue) }
                    }
                    group(L10n.text("care.daily")) {
                        MainNavigationLink {
                            NutritionHomeView(dependencies: dependencies.nutritionDependencies)
                        } label: { tile(L10n.text("care.nutrition"), L10n.text("care.nutrition.hint"), "fork.knife", .green) }
                        MainNavigationLink {
                            FitnessHomeView(dependencies: dependencies.fitnessDependencies)
                        } label: { tile(L10n.text("care.activity"), L10n.text("care.activity.hint"), "figure.run", .pink) }
                    }
                }
            }
            .padding(18)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .task { await home.loadInitialIfNeeded() }
        .task(id: member?.id) { await refresh() }
        .refreshable { await refresh() }
    }

    private func start(_ mode: ChatQuickStartMode) {
        guard !startingConsultation else { return }
        startingConsultation = true
        Task {
            defer { startingConsultation = false }
            await openConsultation(mode)
        }
    }

    private func refresh() async {
        guard let id = member?.id else { summary = nil; return }
        fetching = true
        loadFailed = false
        defer { if !Task.isCancelled && member?.id == id { fetching = false } }
        do {
            let plans = try await dependencies.medicalQueryAPI.rechecks(for: id)
            guard member?.id == id, !Task.isCancelled else { return }
            summary = plans.filter { $0.next != nil }.min { ($0.next ?? .distantFuture) < ($1.next ?? .distantFuture) }
        } catch {
            if member?.id == id && !Task.isCancelled { summary = nil; loadFailed = true }
        }
    }

    private func nextVisit(_ member: Member) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(L10n.format("care.schedule", member.name), systemImage: "calendar")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Image(systemName: "chevron.right")
            }
            if let summary, summary.memberId == member.id, let date = summary.next {
                Text(summary.title).font(.title2.bold())
                Text(date.formatted(date: .long, time: .omitted) + " · " + summary.frequency)
            } else if fetching {
                ProgressView().tint(.white).frame(height: 50)
            } else {
                Text(loadFailed ? L10n.text("care.sync") : L10n.text("care.next")).font(.title2.bold())
                Text(loadFailed ? L10n.text("care.sync.hint") : L10n.text("care.next.hint")).font(.subheadline)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).foregroundStyle(.white).padding(20)
        .background(LinearGradient(colors: [Color(red: 0.09, green: 0.29, blue: 0.72),
                                           Color(red: 0, green: 0.46, blue: 0.55)],
                                  startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 24))
        .privacySensitive()
    }

    private func group<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.title3.bold())
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12),
                                     count: typeSize.isAccessibilitySize ? 1 : 2), spacing: 12) { content() }
                .buttonStyle(.plain)
        }
    }

    private func medical(_ route: HomeMedicalListRoute, _ title: String, _ detail: String,
                         _ icon: String, _ color: Color) -> some View {
        MainNavigationLink {
            HomeMedicalRouteSupport.medicalListView(route: route, medicationFocus: nil,
                homeViewModel: home, dependencies: dependencies, session: session)
        } label: { tile(title, detail, icon, color) }
    }

    private func tile(_ name: String, _ detail: String, _ icon: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: icon).foregroundStyle(color).font(.title2).frame(height: 30)
            Text(name).font(.headline)
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(15)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 19))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
