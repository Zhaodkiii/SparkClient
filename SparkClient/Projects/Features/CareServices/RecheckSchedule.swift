import Foundation

nonisolated enum RecheckInterval: String, Codable, CaseIterable {
    case once, day, week, month

    var label: String {
        switch self {
        case .once: "单次"
        case .day: "天"
        case .week: "周"
        case .month: "月"
        }
    }
}

nonisolated struct RecheckSchedule {
    let start: Date
    let unit: RecheckInterval
    let count: Int

    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar
    }

    static var format: Date.ISO8601FormatStyle {
        Date.ISO8601FormatStyle(timeZone: .current).year().month().day()
    }

    /// Always advance from the original day so Jan 31 → Feb 28 → Mar 31.
    func next(from reference: Date = .now, limit: Int = 2) -> [Date] {
        let calendar = Self.calendar
        let first = calendar.startOfDay(for: start)
        let today = calendar.startOfDay(for: reference)
        guard count > 0, limit > 0 else { return [] }
        if unit == .once { return first >= today ? [first] : [] }
        let component: Calendar.Component = unit == .month ? .month : .day
        let step = unit == .week ? count * 7 : count
        let elapsed = calendar.dateComponents([component], from: first, to: today).value(for: component) ?? 0
        let offset = max(0, elapsed / step)
        return (offset...(offset + limit)).compactMap {
            calendar.date(byAdding: component, value: step * $0, to: first)
        }.filter { $0 >= today }.prefix(limit).map { $0 }
    }
}
