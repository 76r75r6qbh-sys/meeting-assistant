import XCTest
@testable import Casablanca

/// The pure decisions behind `SummarizationService`'s pending queue: what a
/// new request does, and whether a pending one may still start.
final class SummaryQueueTests: XCTestCase {
    private let a = UUID()
    private let b = UUID()

    // MARK: - Admission

    func testARequestWhileIdleStarts() {
        XCTAssertEqual(
            SummaryRequestAdmission.decide(meetingID: a, runningMeetingID: nil, runningIsCancelled: false, pending: []),
            .start
        )
    }

    func testARequestForAnotherMeetingWhileOneRunsIsKept() {
        XCTAssertEqual(
            SummaryRequestAdmission.decide(meetingID: b, runningMeetingID: a, runningIsCancelled: false, pending: []),
            .enqueue
        )
    }

    func testARequestForTheRunningMeetingIsIgnored() {
        XCTAssertEqual(
            SummaryRequestAdmission.decide(meetingID: a, runningMeetingID: a, runningIsCancelled: false, pending: []),
            .ignore(.alreadyRunning)
        )
    }

    func testARequestForAPendingMeetingIsIgnored() {
        XCTAssertEqual(
            SummaryRequestAdmission.decide(meetingID: b, runningMeetingID: a, runningIsCancelled: false, pending: [b]),
            .ignore(.alreadyPending)
        )
    }

    /// A cancelled run is leaving: asking again for the same meeting (Retry
    /// right after Cancel) waits for it instead of being lost.
    func testARequestForTheCancelledRunningMeetingIsKept() {
        XCTAssertEqual(
            SummaryRequestAdmission.decide(meetingID: a, runningMeetingID: a, runningIsCancelled: true, pending: []),
            .enqueue
        )
    }

    // MARK: - Pending check

    func testAPendingRequestForADeletedMeetingIsDropped() {
        XCTAssertEqual(
            PendingSummaryCheck.verdict(meetingExists: false, isAutomatic: false, stillTriggersAutomatically: true),
            .drop(.meetingDeleted)
        )
    }

    func testAnAutomaticRequestThatNoLongerTriggersIsDropped() {
        XCTAssertEqual(
            PendingSummaryCheck.verdict(meetingExists: true, isAutomatic: true, stillTriggersAutomatically: false),
            .drop(.noLongerNeeded)
        )
        XCTAssertEqual(
            PendingSummaryCheck.verdict(meetingExists: true, isAutomatic: true, stillTriggersAutomatically: true),
            .start
        )
    }

    /// Retry and Regenerate are the user's own choice: not re-checked.
    func testAnExplicitRequestIsNotRecheckedAgainstTheAutomaticRule() {
        XCTAssertEqual(
            PendingSummaryCheck.verdict(meetingExists: true, isAutomatic: false, stillTriggersAutomatically: false),
            .start
        )
    }
}
