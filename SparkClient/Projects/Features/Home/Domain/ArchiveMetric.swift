import Foundation

/// The medical profile owns these values. Nutrition goals are not measurements.
nonisolated enum ArchiveMetric: String, CaseIterable, Identifiable, Sendable {
    case weight = "weight_kg"
    case height = "height_cm"
    case sleep = "sleep_hours"

    var id: String { rawValue }

    var range: ClosedRange<Double> {
        switch self {
        case .weight: 0.1...1000
        case .height: 0.1...350
        case .sleep: 0...24
        }
    }

    /// Accept decimal keyboards using either separator, never grouping or exponent notation.
    func parse(_ input: String) -> Double? {
        let normalized = input.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        let parts = normalized.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 1 || (parts.count == 2 && (1...2).contains(parts[1].count)),
              parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              let number = Double(normalized), range.contains(number) else { return nil }
        return number
    }
}
