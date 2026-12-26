import SwiftUI

struct RecheckPlanList: View {
    let memberID: Int
    let memberName: String
    let api: SparkMedicalQueryAPI
    let initialTitle: String
    var onSaved: ((RecheckPlan) -> Void)? = nil
    var onStopped: ((RecheckPlan) -> Void)? = nil
    @State private var plans: [RecheckPlan] = []
    @State private var ended = false
    @State private var editor = false
    @State private var opened = false
    @State private var loading = true
    @State private var failure = false
    @State private var notice: String?
    @State private var stopping: RecheckPlan?
    @State private var busy = false
    @State private var revision = UUID()

    private var filtered: [RecheckPlan] {
        plans.filter { ($0.next == nil) == ended }
            .sorted { ($0.next ?? .distantFuture) < ($1.next ?? .distantFuture) }
    }

    var body: some View {
        List {
            Section {
                Picker(L10n.text("care.filter"), selection: $ended) {
                    Text(L10n.text("care.active")).tag(false)
                    Text(L10n.text("care.ended")).tag(true)
                }.pickerStyle(.segmented)
            } header: { Text(memberName) }
            if let notice {
                Label(notice, systemImage: "bell").font(.subheadline).foregroundStyle(.secondary)
            }
            if failure {
                Button(L10n.text("care.retry")) { Task { await load() } }
            } else if loading && plans.isEmpty {
                ProgressView()
            } else if filtered.isEmpty {
                ContentUnavailableView(ended ? L10n.text("care.ended.empty") : L10n.text("care.active.empty"),
                    systemImage: "calendar.badge.clock",
                    description: Text(ended ? L10n.text("care.ended.hint") : L10n.text("care.active.hint")))
            } else {
                ForEach(filtered) { plan in
                    Section {
                        VStack(alignment: .leading, spacing: 7) {
                            Text(plan.title).font(.headline)
                            if let next = plan.next {
                                Text(next.formatted(date: .long, time: .omitted)).foregroundStyle(.tint)
                            } else { Text(plan.active ? L10n.text("care.expired") : L10n.text("care.stopped")) }
                            Text([plan.department, plan.frequency, L10n.format("care.start", plan.startDate)]
                                .filter { !$0.isEmpty }.joined(separator: " · ")).font(.subheadline).foregroundStyle(.secondary)
                            if !plan.note.isEmpty { Text(plan.note).font(.callout) }
                        }
                        if plan.next != nil {
                            Button(plan.reminderDays == 0 ? L10n.text("care.reminder.today") : (plan.reminderDays == 1 ? L10n.text("care.reminder.early.one") : L10n.format("care.reminder.early", plan.reminderDays))) {
                                busy = true
                                Task {
                                    notice = await RecheckAlerts.enable(plan)
                                    busy = false
                                }
                            }
                            Button(L10n.text("care.stop.plan"), role: .destructive) { stopping = plan }
                        }
                    }
                }
            }
        }
        .navigationTitle(L10n.text("care.follow"))
        .navigationBarTitleDisplayMode(.inline)
        .disabled(busy)
        .refreshable { await load() }
        .task(id: memberID) {
            if !opened {
                opened = true
                editor = !initialTitle.isEmpty
            }
            await load()
        }
        .safeAreaInset(edge: .bottom) {
            Button { editor = true } label: {
                Label(L10n.text("care.add"), systemImage: "plus").frame(maxWidth: .infinity)
            }.buttonStyle(.borderedProminent).controlSize(.large).padding().background(.bar)
        }
        .sheet(isPresented: $editor) {
            RecheckEditor(memberID: memberID, memberName: memberName, api: api, title: initialTitle) { plan, message in
                update(plan)
                onSaved?(plan)
                notice = message
                ended = false
            }
        }
        .confirmationDialog(L10n.text("care.stop.confirm"), isPresented: Binding(get: { stopping != nil }, set: { if !$0 { stopping = nil } }), titleVisibility: .visible, presenting: stopping) { plan in
            Button(L10n.text("care.stop"), role: .destructive) {
                busy = true
                Task {
                    defer { busy = false }
                    do {
                        let result = try await api.stopRecheck(plan)
                        RecheckAlerts.remove(plan)
                        update(result)
                        onStopped?(result)
                        notice = L10n.text("care.stop.success")
                    } catch { notice = L10n.text("care.stop.error") }
                }
            }
        }
    }

    private func update(_ plan: RecheckPlan) {
        guard plan.memberId == memberID else { return }
        revision = UUID()
        loading = false
        failure = false
        plans.removeAll { $0.id == plan.id }
        plans.insert(plan, at: 0)
    }

    private func load() async {
        let token = UUID()
        revision = token
        loading = true
        defer { if revision == token { loading = false } }
        do {
            let result = try await api.rechecks(for: memberID)
            guard revision == token, !Task.isCancelled else { return }
            plans = result
            failure = false
            for plan in result where !plan.active { RecheckAlerts.remove(plan) }
        } catch {
            if revision == token && !Task.isCancelled { failure = true }
        }
    }
}

private struct RecheckEditor: View {
    let memberID: Int
    let memberName: String
    let api: SparkMedicalQueryAPI
    @State var title: String
    let saved: (RecheckPlan, String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var department = ""
    @State private var recurring = false
    @State private var single = Date.now
    @State private var start = Date.now
    @State private var unit = RecheckInterval.month
    @State private var count = 1
    @State private var days = 0
    @State private var reminders = false
    @State private var note = ""
    @State private var saving = false
    @State private var failed = false
    @State private var lastDraft: RecheckPlan.Draft?
    private var schedule: RecheckSchedule {
        RecheckSchedule(start: recurring ? start : single, unit: recurring ? unit : .once, count: recurring ? count : 1)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(L10n.format("care.member", memberName)) {
                    TextField(L10n.text("care.title"), text: $title)
                    TextField(L10n.text("care.department"), text: $department)
                }
                Section {
                    Picker(L10n.text("care.type"), selection: $recurring) {
                        Text(L10n.text("care.single")).tag(false)
                        Text(L10n.text("care.recurring")).tag(true)
                    }.pickerStyle(.segmented)
                    if recurring {
                        Picker(L10n.text("care.unit"), selection: $unit) {
                            ForEach([RecheckInterval.day, .week, .month], id: \.self) { Text(L10n.text("care.\($0.rawValue)")) }
                        }
                        Stepper(unit.localizedFrequency(count), value: $count, in: 1...99)
                    } else {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack {
                                ForEach([3, 7, 30, 90, 180], id: \.self) { value in
                                    Button(value < 30 ? L10n.format("care.after.days", value) : (value == 30 ? L10n.text("care.after.month") : L10n.format("care.after.months", value / 30))) {
                                        single = RecheckSchedule.calendar.date(byAdding: value < 30 ? .day : .month,
                                            value: value < 30 ? value : value / 30, to: .now) ?? .now
                                    }.buttonStyle(.bordered)
                                }
                            }
                        }
                    }
                    DatePicker(recurring ? L10n.text("care.first") : L10n.text("care.date"), selection: recurring ? $start : $single,
                               in: RecheckSchedule.calendar.startOfDay(for: .now)..., displayedComponents: .date)
                    ForEach(schedule.next(), id: \.self) { date in
                        Label(date.formatted(date: .long, time: .omitted), systemImage: "calendar")
                    }
                } footer: {
                    if recurring && unit == .month { Text(L10n.text("care.monthly.hint")) }
                }
                Section {
                    Toggle(L10n.text("care.notify"), isOn: $reminders)
                    if reminders {
                        Stepper(days == 0 ? L10n.text("care.notify.today") : (days == 1 ? L10n.text("care.notify.early.one") : L10n.format("care.notify.early", days)), value: $days, in: 0...30)
                    }
                    TextField(L10n.text("care.note"), text: $note, axis: .vertical)
                } footer: {
                    Text(L10n.text("care.notify.hint"))
                }
                if title.count > 128 || department.count > 64 || note.count > 50 {
                    Text(L10n.text("care.limits")).foregroundStyle(.red)
                }
                if failed { Text(L10n.text("care.failure")).foregroundStyle(.red) }
            }
            .disabled(saving)
            .navigationTitle(L10n.text("care.new")).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L10n.text("care.cancel")) { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? L10n.text("care.saving") : L10n.text("care.save")) { save() }
                        .disabled(saving || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                            title.count > 128 || department.count > 64 || note.count > 50)
                }
            }
        }.interactiveDismissDisabled(saving)
    }

    private func save() {
        guard !saving else { return }
        saving = true
        var draft = RecheckPlan.Draft(requestId: lastDraft?.requestId ?? UUID(),
            title: title.trimmingCharacters(in: .whitespacesAndNewlines), department: department,
            startDate: RecheckSchedule.format.format(schedule.start), intervalUnit: schedule.unit,
            intervalCount: schedule.count, reminderDays: reminders ? days : 0, note: note)
        if lastDraft != draft { draft.requestId = UUID() }
        lastDraft = draft
        Task {
            defer { saving = false }
            do {
                let plan = try await api.createRecheck(draft, for: memberID)
                guard plan.memberId == memberID else { failed = true; return }
                let message = reminders ? await RecheckAlerts.enable(plan) : L10n.text("care.notify.off")
                saved(plan, message)
                dismiss()
            } catch { failed = true }
        }
    }
}
