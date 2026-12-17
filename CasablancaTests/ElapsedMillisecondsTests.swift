import XCTest
@testable import Casablanca

final class ElapsedMillisecondsTests: XCTestCase {
    func testWholeMillisecondsBetweenTwoInstants() {
        let start = ContinuousClock.now
        XCTAssertEqual(elapsedMilliseconds(since: start, until: start.advanced(by: .milliseconds(1_500))), 1_500)
        XCTAssertEqual(elapsedMilliseconds(since: start, until: start.advanced(by: .seconds(3))), 3_000)
    }

    func testRoundsToTheNearestMillisecond() {
        let start = ContinuousClock.now
        XCTAssertEqual(elapsedMilliseconds(since: start, until: start.advanced(by: .microseconds(2_400))), 2)
        XCTAssertEqual(elapsedMilliseconds(since: start, until: start.advanced(by: .microseconds(2_600))), 3)
    }

    func testNoTimeIsZero() {
        let start = ContinuousClock.now
        XCTAssertEqual(elapsedMilliseconds(since: start, until: start), 0)
    }

    func testDefaultsToNow() {
        let start = ContinuousClock.now.advanced(by: .seconds(-2))
        let elapsed = elapsedMilliseconds(since: start)
        XCTAssertGreaterThanOrEqual(elapsed, 2_000)
        XCTAssertLessThan(elapsed, 60_000)
    }
}
