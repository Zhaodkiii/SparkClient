import Foundation
import UserNotifications

nonisolated struct RecheckPlan: Decodable, Identifiable, Sendable {
    let id: Int
    let memberId: Int
    let title: String
    let department: String
    let startDate: String
    let intervalUnit: RecheckInterval
    let intervalCount: Int
    let reminderDays: Int
    let note: String
    let active: Bool

    var schedule: RecheckSchedule? {
        guard let date = try? RecheckSchedule.format.parse(startDate) else { return nil }
        return RecheckSchedule(start: date, unit: intervalUnit, count: intervalCount)
    }

    var next: Date? { active ? schedule?.next().first : nil }
    var frequency: String { intervalUnit.localizedFrequency(intervalCount) }

    nonisolated struct Draft: Encodable, Sendable, Equatable {
        var requestId = UUID()
        var title: String
        var department: String
        var startDate: String
        var intervalUnit: RecheckInterval
        var intervalCount: Int
        var reminderDays: Int
        var note: String
    }
}

extension SparkMedicalQueryAPI {
    private struct Plans: Decodable { let items: [RecheckPlan] }
    nonisolated private struct Status: Encodable, Sendable { let active: Bool }
    private func plansPath(_ member: Int) -> String {
        "/api/v1/medical/members/\(member)/recheck-plans/"
    }

    func rechecks(for member: Int) async throws -> [RecheckPlan] {
        let result = try await request(path: plansPath(member), responseType: Plans.self, etagTTL: 0)
        return result.items.filter { $0.memberId == member }
    }

    func createRecheck(_ draft: RecheckPlan.Draft, for member: Int) async throws -> RecheckPlan {
        try await write(method: .post, path: plansPath(member), body: draft,
                        responseType: RecheckPlan.self, serialKey: "recheck.create.\(draft.requestId)")
    }

    func stopRecheck(_ plan: RecheckPlan) async throws -> RecheckPlan {
        try await write(method: .patch, path: plansPath(plan.memberId) + "\(plan.id)/",
                        body: Status(active: false), responseType: RecheckPlan.self,
                        serialKey: "recheck.stop.\(plan.id)")
    }
}

/// Local reminders are opt-in on this device. No names, notes or medical terms on the lock screen.
enum RecheckAlerts {
    private static let center = UNUserNotificationCenter.current()
    private static func identifiers(_ plan: RecheckPlan) -> [String] {
        (0..<4).map { "recheck.\(plan.memberId).\(plan.id).\($0)" }
    }

    static func clearForSignOut() async {
        let ids = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix("recheck.") }
        center.removePendingNotificationRequests(withIdentifiers: ids)
    }

    static func remove(_ plan: RecheckPlan) {
        center.removePendingNotificationRequests(withIdentifiers: identifiers(plan))
    }

    static func enable(_ plan: RecheckPlan) async -> String {
        let cal = RecheckSchedule.calendar
        let first = cal.date(byAdding: .day, value: plan.reminderDays, to: Date.now) ?? .now
        let dates = (plan.schedule?.next(from: first, limit: 5) ?? []).compactMap { date -> Date? in
            guard let day = cal.date(byAdding: .day, value: -plan.reminderDays, to: date) else { return nil }
            return cal.date(bySettingHour: 9, minute: 0, second: 0, of: day)
        }.filter { $0 > .now }.prefix(4)
        guard let last = dates.last else { return L10n.text("care.notify.past") }
        do {
            guard try await center.requestAuthorization(options: [.alert, .sound]) else {
                return L10n.text("care.notify.denied")
            }
            remove(plan)
            for (id, date) in zip(identifiers(plan), dates) {
                let content = UNMutableNotificationContent()
                content.title = L10n.text("care.notify.title")
                content.body = L10n.text("care.notify.body")
                content.sound = .default
                let parts = cal.dateComponents([.year, .month, .day, .hour, .minute], from: date)
                try await center.add(UNNotificationRequest(identifier: id, content: content,
                    trigger: UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)))
            }
            return L10n.format("care.notify.enabled", dates.count, last.formatted(date: .abbreviated, time: .shortened))
        } catch {
            remove(plan)
            return L10n.text("care.notify.error")
        }
    }
}


extension RecheckInterval {
    nonisolated func localizedFrequency(_ count: Int) -> String {
        guard self != .once else { return L10n.text("care.once") }
        let key = "care.every.\(rawValue)"
        return count == 1 ? L10n.text(key + ".one") : L10n.format(key, count)
    }
}
