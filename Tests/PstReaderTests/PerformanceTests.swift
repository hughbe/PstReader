import XCTest
import MAPI
@testable import PstReader

final class PerformanceTests: XCTestCase {
    func testPerformance() throws {
        let data = try getData(name: "backup")
        // XCTest's clock, CPU and memory metrics exist only on Apple platforms.
        #if canImport(Darwin)
        guard #available(iOS 13.0, *) else {
            return
        }

        measure(metrics: [XCTClockMetric(), XCTCPUMetric(), XCTMemoryMetric()]) {
            let pst = try! PstFile(data: data)
            let _ = pst.rootFolder?.description
        }
        #else
        measure {
            let pst = try! PstFile(data: data)
            let _ = pst.rootFolder?.description
        }
        #endif
    }
    
    static var allTests = [
        ("testPerformance", testPerformance)
    ]
}
