#if canImport(XCTest)
import XCTest

final class ArchiveMetricTests: XCTestCase {
    func testPatchNames() {
        XCTAssertEqual(ArchiveMetric.allCases.map(\.rawValue), ["weight_kg", "height_cm", "sleep_hours"])
    }

    func testDecimalInputAndRangeLimits() {
        XCTAssertEqual(ArchiveMetric.weight.parse(" 56,75 "), 56.75)
        XCTAssertEqual(ArchiveMetric.weight.parse("0.1"), 0.1)
        XCTAssertEqual(ArchiveMetric.weight.parse("1000"), 1000)
        XCTAssertEqual(ArchiveMetric.height.parse("350"), 350)
        XCTAssertEqual(ArchiveMetric.sleep.parse("0"), 0)
        XCTAssertEqual(ArchiveMetric.sleep.parse("24.00"), 24)
        XCTAssertNil(ArchiveMetric.weight.parse("0"))
        XCTAssertNil(ArchiveMetric.weight.parse("1000.01"))
        XCTAssertNil(ArchiveMetric.height.parse("350.1"))
        XCTAssertNil(ArchiveMetric.sleep.parse("24.01"))
    }

    func testNeverSendsAmbiguousOrIncompleteInput() {
        for input in ["", "  ", "24.", "1,000", "-1", "3.141", "1e2", "NaN", "1 0", "1.,2", "0..1"] {
            for metric in ArchiveMetric.allCases {
                XCTAssertNil(metric.parse(input), "\(metric.rawValue) \(input)")
            }
        }
    }
}
#endif
