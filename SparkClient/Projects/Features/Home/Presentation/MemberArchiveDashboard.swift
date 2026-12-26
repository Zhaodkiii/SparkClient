import SwiftUI

/// Shared archive presentation for the classic and paged home hosts.
struct MemberArchiveDashboard: View {
    @ObservedObject var model: HomeViewModel
    let accountID: Int64
    let handler: IOS26HomeDashboardActionHandler
    let creatingThread: Bool
    let taskManager: TaskManager
    let fitnessDependencies: FitnessFeatureDependencies
    @Environment(\.accessibilityReduceMotion) private var reducedMotion

    private enum Anchor { case drawer }

    private enum SectionTab: String, CaseIterable {
        case data = "home.archive.tab.data"
        case activity = "home.archive.tab.activity"
        case documents = "home.archive.tab.documents"
        case history = "home.archive.tab.history"
    }

    @State private var tab: SectionTab = .data
    @State private var editor: ArchiveMetric?
    @State private var showAddOptions = false
    @State private var concealed = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase

    private var dashboard: HomeDashboard? {
        guard let dashboard = model.dashboard, dashboard.session.accountID == accountID else { return nil }
        return dashboard
    }

    private var member: Member? {
        dashboard?.members.first { $0.id == model.selectedMemberID }
    }

    private var complete: SparkMedicalSyncAPI.RemoteMemberCompleteData? {
        guard let member, let data = dashboard?.medical.completeData,
              data.memberId == member.id, data.member.id == member.id else { return nil }
        return data
    }

    private var profile: SparkMedicalSyncAPI.RemoteMemberMedicalProfile? {
        guard let data = complete, data.memberMedicalProfile?.member == data.memberId else { return nil }
        return data.memberMedicalProfile
    }

    private var editable: Bool {
        member?.effectiveBinding.canEdit == true && member?.relationship != "demo"
    }

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 12), count: typeSize.isAccessibilitySize ? 1 : 2)
    }

    private var accent: Color {
        colorScheme == .dark ? .cyan : Color(red: 0.02, green: 0.36, blue: 0.71)
    }

    var body: some View {
        VStack(spacing: 0) {
            memberStrip
            GeometryReader { proxy in
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                            if let member {
                                introduction(member, size: proxy.size, reader: reader)
                                Color.clear.frame(height: 1).id(Anchor.drawer)
                                Section {
                                    archiveContents(member)
                                        .padding(.vertical, 16)
                                        .frame(minHeight: max(360, proxy.size.height - 56), alignment: .top)
                                        .frame(maxWidth: .infinity)
                                        .background(Color(uiColor: .systemGroupedBackground))
                                        .privacySensitive()
                                } header: {
                                    categoryBar(reader: reader)
                                }
                            } else if model.isLoading || (dashboard == nil && model.errorMessage == nil) {
                                ProgressView().padding(.top, 84)
                            } else if model.errorMessage != nil {
                                retry
                            } else {
                                emptyArchive
                            }
                        }
                    }
                }
            }
        }
        .background { sky.ignoresSafeArea() }
        .onChange(of: model.selectedMemberID) { _, _ in editor = nil }
        .sheet(item: $editor) { metric in
            if let member, editable, complete != nil {
                ArchiveMetricEditor(member: member, focusedMetric: metric, profile: profile) { values in
                    try await model.saveArchiveMetrics(values, memberID: member.id, accountID: accountID)
                }
            }
        }
        .confirmationDialog(L10n.text("home.archive.add.title"), isPresented: $showAddOptions, titleVisibility: .visible) {
            Button(L10n.text("home.archive.add.create")) { model.activeSheet = .addMember(.create()) }
            Button(L10n.text("home.archive.add.invites")) { model.activeSheet = .pendingInvites }
            Button(L10n.text("home.archive.cancel"), role: .cancel) {}
        } message: {
            Text(L10n.text("home.archive.add.hint"))
        }
    }

    private var memberStrip: some View {
        HStack(spacing: 8) {
            ScrollViewReader { reader in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(dashboard?.members ?? []) { person in
                            let selected = person.id == model.selectedMemberID
                            Button {
                                if selected {
                                    model.openFamilyArchiveEntry()
                                } else {
                                    model.selectMember(person.id)
                                }
                            } label: {
                                HStack(spacing: 7) {
                                    MemberAvatarView(name: person.name, avatarUrl: person.avatarUrl, size: 25)
                                        .accessibilityHidden(true)
                                    Text(person.name).lineLimit(1)
                                }
                                .font(.subheadline.weight(.semibold))
                                .padding(.leading, 4)
                                .padding(.trailing, 12)
                                .frame(minHeight: 33)
                                .foregroundStyle(selected ? Color.white : .primary)
                                .background(selected ? Color(red: 0.13, green: 0.32, blue: 0.91) : Color(uiColor: .secondarySystemGroupedBackground).opacity(0.68), in: Capsule())
                                .frame(minHeight: 44)
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .id(person.id)
                        }
                    }
                }
                .task(id: model.selectedMemberID) {
                    if let id = model.selectedMemberID { reader.scrollTo(id, anchor: .center) }
                }
            }
            Button { showAddOptions = true } label: {
                Image(systemName: "plus")
                    .frame(width: 32, height: 32)
                    .background(.white.opacity(0.26), in: Circle())
                    .overlay(Circle().stroke(.white.opacity(0.5)))
                    .frame(width: 44, height: 44)
                    .overlay(alignment: .topTrailing) {
                        if model.pendingInviteCount > 0 {
                            Circle().fill(.red).frame(width: 9, height: 9).padding(6)
                        }
                    }
            }
            .accessibilityLabel(L10n.text("home.archive.add.accessibility"))
            if let member {
                Menu {
                    Button(L10n.text("home.archive.member"), systemImage: "person.text.rectangle") { model.openFamilyArchiveEntry() }
                    if editable {
                        Button(L10n.text("home.archive.settings"), systemImage: "slider.horizontal.3") {
                            model.activeSheet = .memberModuleSetup(member)
                        }
                    }
                    if member.effectiveBinding.canShare {
                        Button(L10n.text("home.archive.share"), systemImage: "person.2") { model.activeSheet = .share(member) }
                    }
                    Button(concealed ? L10n.text("home.archive.show") : L10n.text("home.archive.hide"), systemImage: concealed ? "eye" : "eye.slash") {
                        concealed.toggle()
                    }
                } label: {
                    Image(systemName: "square.grid.2x2").frame(width: 44, height: 44)
                }
                .accessibilityLabel(L10n.text("home.archive.menu"))
            }
        }
        .foregroundStyle(accent)
        .padding(.horizontal, 16)
        .padding(.vertical, 5)
    }

    private var sky: some View {
        LinearGradient(
            stops: colorScheme == .dark
                ? [.init(color: Color(red: 0.08, green: 0.25, blue: 0.42), location: 0),
                   .init(color: Color(red: 0.08, green: 0.19, blue: 0.27), location: 0.52),
                   .init(color: Color(uiColor: .systemGroupedBackground), location: 1)]
                : [.init(color: Color(red: 0.4, green: 0.75, blue: 1), location: 0),
                   .init(color: Color(red: 0.72, green: 0.95, blue: 1), location: 0.36),
                   .init(color: Color(red: 0.97, green: 0.99, blue: 1), location: 0.66),
                   .init(color: Color(red: 0.92, green: 0.96, blue: 0.99), location: 1)],
            startPoint: .top, endPoint: .bottom
        )
    }

    private func introduction(_ member: Member, size: CGSize, reader: ScrollViewProxy) -> some View {
        let large = typeSize >= .xxLarge || size.width < 335
        let layout = large ? AnyLayout(VStackLayout(spacing: 14)) : AnyLayout(HStackLayout(spacing: 4))
        let height = min(680, max(350, size.height - 66))
        let width = min(254, size.width * 0.44)
        return layout {
            ArchiveDoctorView(member: member, accountID: accountID)
                .frame(width: width, height: large ? 270 : height * 0.90)
                .background {
                    ZStack {
                        Circle().fill(.white.opacity(0.15))
                        Circle().stroke(.white.opacity(0.28), lineWidth: 1)
                    }
                    .scaleEffect(1.45)
                    .allowsHitTesting(false)
                }
            VStack(alignment: .leading, spacing: 14) {
                Text(L10n.text(editable ? "home.archive.tip" : "home.archive.readonly"))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(colorScheme == .dark ? Color.white : Color(red: 0.04, green: 0.23, blue: 0.38))
                    .padding(13)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.white.opacity(colorScheme == .dark ? 0.16 : 0.47),
                                in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 18).stroke(.white.opacity(0.40), lineWidth: 1)
                    }
                    .padding(.bottom, large ? 0 : min(46, height * 0.07))
                heroAction(
                    L10n.text(editable ? "home.archive.edit" : "home.archive.view"),
                    subtitle: L10n.text(editable ? "home.archive.edit.hint" : "home.archive.view.hint"),
                    symbol: "folder.fill", primary: false
                ) {
                    if editable {
                        model.activeSheet = .memberModuleSetup(member)
                    } else {
                        model.openFamilyArchiveEntry()
                    }
                }
                if editable {
                    heroAction(L10n.text("home.archive.upload"), subtitle: L10n.text("home.archive.upload.hint"),
                               symbol: "doc.text.fill", primary: true) {
                        handler.handle(.reportUpload)
                    }
                } else {
                    heroAction(L10n.text("home.archive.tab.documents"), subtitle: L10n.text("home.archive.upload.hint"),
                               symbol: "doc.text.fill", primary: true, opensDocuments: true) {
                        showCategory(.documents, reader: reader)
                    }
                }
            }
            .frame(maxWidth: 360)
            .padding(.trailing, large ? 0 : 16)
        }
        .padding(.horizontal, large ? 16 : 0)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, minHeight: large ? nil : height)
    }

    private func heroAction(_ title: String, subtitle: String, symbol: String, primary: Bool,
                            opensDocuments: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.headline)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(primary ? Color.white.opacity(0.95) : .secondary)
                HStack(spacing: 5) {
                    Text(L10n.text(primary && !opensDocuments ? "home.archive.upload.button" : "home.archive.open"))
                        .font(.caption.bold())
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .foregroundStyle(primary ? Color.blue : .white)
                        .background(primary ? Color.white : .black.opacity(0.84), in: Capsule())
                    Spacer(minLength: 0)
                    Image(systemName: symbol)
                        .font(.system(size: 31, weight: .medium))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(primary ? Color.white : .cyan, primary ? Color.cyan : .orange)
                        .rotationEffect(.degrees(-8))
                        .accessibilityHidden(true)
                }
                .padding(.top, 4)
            }
            .foregroundStyle(primary ? Color.white : .primary)
            .frame(maxWidth: .infinity, minHeight: 88, alignment: .leading)
            .padding(.horizontal, 15)
            .padding(.vertical, 12)
            .background {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(primary ? LinearGradient(colors: [Color(red: 0.15, green: 0.33, blue: 0.94), .blue],
                                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                          : LinearGradient(colors: [Color(uiColor: .secondarySystemGroupedBackground)],
                                           startPoint: .top, endPoint: .bottom))
                    .shadow(color: Color.blue.opacity(0.12), radius: 10, y: 6)
            }
        }
        .buttonStyle(.plain)
    }

    private func categoryBar(reader: ScrollViewProxy) -> some View {
        VStack(spacing: 0) {
            Capsule().fill(.secondary.opacity(0.25)).frame(width: 36, height: 5).padding(.top, 9)
            if typeSize >= .xxLarge {
                ScrollView(.horizontal, showsIndicators: false) {
                    categories(reader: reader)
                }
            } else {
                categories(reader: reader)
            }
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 4)
        .background(Color(uiColor: .secondarySystemGroupedBackground),
                    in: UnevenRoundedRectangle(topLeadingRadius: 21, topTrailingRadius: 21))
    }

    private func showCategory(_ item: SectionTab, reader: ScrollViewProxy) {
        tab = item
        withAnimation(reducedMotion ? nil : .easeOut(duration: 0.24)) {
            reader.scrollTo(Anchor.drawer, anchor: .top)
        }
    }

    private func categories(reader: ScrollViewProxy) -> some View {
        HStack(spacing: 4) {
            ForEach(SectionTab.allCases, id: \.self) { item in
                Button {
                    showCategory(item, reader: reader)
                } label: {
                    Text(L10n.text(item.rawValue))
                        .font(.subheadline.weight(tab == item ? .bold : .medium))
                        .foregroundStyle(tab == item ? Color.primary : .secondary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .overlay(alignment: .bottom) {
                            if tab == item { Capsule().fill(accent).frame(width: 18, height: 3) }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(item == tab ? .isSelected : [])
            }
        }
    }

    @ViewBuilder
    private func archiveContents(_ member: Member) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if concealed || scenePhase != .active {
                Button(L10n.text("home.archive.hidden"), systemImage: "eye.slash") { concealed = false }
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else if complete == nil {
                if model.isLoading {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 120)
                } else {
                    retry
                }
            } else {
                switch tab {
                case .data:
                    measurements
                    Button { model.activeSheet = .taskCenter } label: {
                        tile(L10n.text("home.archive.tasks"), symbol: "checklist",
                             detail: L10n.text("home.archive.pending"), color: .orange)
                    }
                    .buttonStyle(.plain)
                case .activity:
                    Button { editor = .sleep } label: { metricTile(.sleep) }
                        .buttonStyle(.plain)
                        .disabled(!editable)
                    MainNavigationLink {
                        FitnessHomeView(dependencies: fitnessDependencies)
                    } label: {
                        tile(L10n.text("care.activity"), symbol: "figure.run",
                             detail: L10n.text("care.activity.hint"), color: .pink)
                    }
                    .buttonStyle(.plain)
                case .documents:
                    documents
                case .history:
                    healthInfo(member)
                }
                actions
                ArchivePendingTasks(taskManager: taskManager, memberID: member.id) {
                    model.activeSheet = .taskCenter
                }
            }
        }
        .padding(.horizontal, 16)
    }

    private var measurements: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L10n.text("home.archive.measurements")).font(.headline)
                Spacer()
                if let date = profile?.updatedAt {
                    Text(L10n.format("home.archive.updated", date.formatted(date: .abbreviated, time: .omitted)))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach([ArchiveMetric.weight, .height]) { metric in
                    Button {
                        editor = metric
                    } label: {
                        metricTile(metric)
                    }
                    .buttonStyle(.plain)
                    .disabled(!editable)
                }
            }
        }
        .padding(14)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))
    }

    private func metricTile(_ metric: ArchiveMetric) -> some View {
        let value = metric.read(profile)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 4) {
                Text(metric.title).font(.subheadline.weight(.medium))
                Spacer(minLength: 0)
                Image(systemName: editable ? (value == nil ? "plus" : "pencil") : "lock")
                    .font(.caption.bold())
                    .frame(width: 26, height: 26)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: Circle())
            }
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(value?.formatted(.number.precision(.fractionLength(0...2))) ?? "—")
                    .font(.title2.weight(.semibold)).monospacedDigit()
                Text(metric.unit).font(.caption)
            }
            if value == nil {
                Text(L10n.text("home.archive.none")).font(.caption).foregroundStyle(.secondary)
            } else {
                Image(systemName: metric.symbol).font(.caption).foregroundStyle(metric.color)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 82, alignment: .topLeading)
        .padding(12)
        .background(Color(uiColor: .tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .combine)
    }

    private var documents: some View {
        LazyVGrid(columns: columns, spacing: 12) {
            ForEach(dashboard?.medical.cards ?? []) { card in
                Button {
                    if card.id == .familyMedicineCabinet {
                        handler.handle(.familyMedicineCabinet)
                    } else {
                        model.logMedicalListNavigation(kind: card.id)
                        handler.routeStore.route(to: .homeMedicalList(card.id.homeMedicalListRoute, nil))
                    }
                } label: {
                    tile(card.title, symbol: card.symbol, detail: card.detail, color: accent)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func healthInfo(_ member: Member) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(profile?.guidanceSections ?? []) { item in
                VStack(alignment: .leading, spacing: 5) {
                    Text(item.title).font(.headline)
                    Text(item.summary.isEmpty ? L10n.text("home.archive.blank") : item.summary).font(.subheadline).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
            }
            if profile?.guidanceSections?.isEmpty != false {
                tile(L10n.text("home.archive.allergies"), symbol: "allergens", detail: history(profile?.allergies ?? member.allergies), color: .orange, accessory: nil)
                tile(L10n.text("home.archive.conditions"), symbol: "heart.text.square", detail: history(profile?.chronicConditions ?? member.chronicConditions), color: .pink, accessory: nil)
            }
            if editable {
                Button(L10n.text("home.archive.manage"), systemImage: "square.and.pencil") {
                    model.activeSheet = .memberModuleSetup(member)
                }
                .frame(minHeight: 44)
            }
        }
    }

    private func history(_ values: [String]) -> String {
        values.isEmpty ? L10n.text("home.archive.none") : values.joined(separator: "、")
    }

    private func tile(_ title: String, symbol: String, detail: String, color: Color, accessory: String? = "chevron.right") -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: symbol).foregroundStyle(color)
                Text(title).font(.subheadline.weight(.medium))
                Spacer(minLength: 0)
                if let accessory { Image(systemName: accessory).font(.footnote).foregroundStyle(.secondary) }
            }
            Text(detail).font(.headline)
        }
        .frame(maxWidth: .infinity, minHeight: 68, alignment: .leading)
        .padding(14)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))
        .accessibilityElement(children: .combine)
    }

    private var actions: some View {
        LazyVGrid(columns: columns, spacing: 12) {
            Button(L10n.text("home.archive.interpret"), systemImage: "doc.text.magnifyingglass") { handler.handle(.reportInterpretation) }
            Button(L10n.text("home.archive.plan"), systemImage: "calendar.badge.plus") { handler.handle(.checkupPlan) }
        }
        .frame(minHeight: 48)
        .font(.subheadline.weight(.medium))
        .disabled(creatingThread)
    }

    private var emptyArchive: some View {
        VStack(spacing: 18) {
            ArchiveDoctorView(member: nil, accountID: accountID).frame(width: 136, height: 210)
            Text(L10n.text("home.archive.empty.title")).font(.title2.bold())
            Text(L10n.text("home.archive.empty.hint"))
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button(L10n.text("home.archive.empty.add")) { showAddOptions = true }.buttonStyle(.borderedProminent)
        }
        .padding(24)
    }

    private var retry: some View {
        VStack(spacing: 12) {
            Text(L10n.text("home.archive.error")).font(.headline)
            Button(L10n.text("home.archive.retry"), systemImage: "arrow.clockwise") { Task { await model.refresh() } }
                .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity, minHeight: 140)
    }
}

private extension HomeDashboard.MedicalCard {
    var title: String {
        switch id {
        case .medicalCases: L10n.text("home.archive.cases")
        case .healthExamReports: L10n.text("home.archive.exams")
        case .medicalReports: L10n.text("home.archive.lab")
        case .medication: L10n.text("home.archive.medication")
        case .medicationPlans: L10n.text("home.archive.prescriptions")
        case .familyMedicineCabinet: L10n.text("home.archive.medicine")
        }
    }

    var detail: String {
        switch id {
        case .familyMedicineCabinet: L10n.text("home.archive.medicine.view")
        case .medication: L10n.format("home.archive.doses", count)
        case .medicationPlans: L10n.format("home.archive.active", count)
        default: L10n.format("home.archive.total", count)
        }
    }
}

private struct ArchivePendingTasks: View {
    @ObservedObject var taskManager: TaskManager
    let memberID: Int
    let open: () -> Void

    var body: some View {
        let summary = IOS26HomeTaskSummaryBuilder.makeHomeTaskSummary(
            tasks: taskManager.tasks.filter { $0.member == memberID },
            lastSyncTime: taskManager.lastSyncTime, isLoading: taskManager.isSyncing,
            errorMessage: taskManager.lastSyncError
        )
        if summary.pendingCount > 0 {
            IOS26HomeTaskSummaryView(
                summary: summary,
                onOpenTaskCenter: open,
                onOpenTaskItem: { _ in open() },
                onRetrySync: { Task { await taskManager.syncIncremental(memberID: memberID) } }
            )
        }
    }
}
