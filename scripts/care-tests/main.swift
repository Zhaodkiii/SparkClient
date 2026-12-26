import Foundation

let format = RecheckSchedule.format
func day(_ text: String) -> Date { try! format.parse(text) }

func check(_ start: String, _ unit: RecheckInterval, _ step: Int, _ from: String, _ expected: [String]) {
    let plan = RecheckSchedule(start: day(start), unit: unit, count: step)
    let actual = plan.next(from: day(from)).map(format.format)
    precondition(actual == expected, "\(start) \(unit) \(from) -> \(actual)")
}

check("2028-01-31", .month, 1, "2028-02-02", ["2028-02-29", "2028-03-31"])
check("2028-01-31", .month, 1, "2028-03-31", ["2028-03-31", "2028-04-30"])
check("2027-01-31", .month, 1, "2027-02-28", ["2027-02-28", "2027-03-31"])
check("2027-03-13", .day, 1, "2027-03-14", ["2027-03-14", "2027-03-15"])
check("2027-03-01", .week, 2, "2027-03-04", ["2027-03-15", "2027-03-29"])
check("2028-02-02", .once, 1, "2028-02-03", [])
check("2028-02-02", .once, 1, "2028-02-02", ["2028-02-02"])
print("7 schedule checks passed in", TimeZone.current.identifier)
