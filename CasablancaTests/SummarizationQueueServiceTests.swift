import SwiftData
import XCTest
@testable import Casablanca

/// `SummarizationService` keeps a summary requested while another runs and
/// starts it afterwards, scopes errors and warnings to their meeting, exports
/// after every saved summary and holds an idle-sleep assertion while it works.
@MainActor
final class SummarizationQueueServiceTests: XCTestCase {

    private let summaryReply = SummaryFixtures.withFacts("# Samenvatting\nKorte meeting.")

    // MARK: - Pending instead of dropped

    func testASecondMeetingsSummaryIsKeptAndRunsAfterTheFirst() async throws {
        let context = try makeContext()
        let first = makeMeeting("First", in: context)
        let second = makeMeeting("Second", in: context)
        let probe = Probe()
        let harness = makeService(probe: probe, outcomes: [.success(summaryReply)]) {
            probe.runningAtGenerate.append(probe.service?.summarizingMeetingID)
            probe.pendingAtGenerate.append(probe.service?.pendingMeetingIDs ?? [])
            // While the first one runs: the second meeting is asked for twice,
            // the running one once more.
            guard probe.runningAtGenerate.count == 1, let service = probe.service else { return }
            service.summarizeInBackground(meeting: second, modelContext: context)
            service.summarizeInBackground(meeting: second, modelContext: context)
            service.summarizeInBackground(meeting: first, modelContext: context)
        }

        harness.service.summarizeInBackground(meeting: first, modelContext: context)
        try await waitUntilIdle(harness.service)

        XCTAssertEqual(probe.runningAtGenerate, [first.id, second.id], "the second runs after the first, once")
        XCTAssertEqual(probe.pendingAtGenerate.last, [], "nothing is left waiting behind the second")
        XCTAssertEqual(harness.stub.calls.count, 2, "no duplicate run for either meeting")
        XCTAssertNotNil(first.summary)
        XCTAssertNotNil(second.summary)
        XCTAssertEqual(harness.service.pendingMeetingIDs, [])
        XCTAssertFalse(harness.service.isPending(second.id))
    }

    func testPendingStateIsVisiblePerMeeting() async throws {
        let context = try makeContext()
        let first = makeMeeting("First", in: context)
        let second = makeMeeting("Second", in: context)
        let probe = Probe()
        var observed: [(Bool, Bool, Bool, Bool)] = []
        let harness = makeService(probe: probe, outcomes: [.success(summaryReply)]) {
            guard let service = probe.service, service.summarizingMeetingID == first.id else { return }
            service.summarizeInBackground(meeting: second, modelContext: context)
            probe.flags.append([
                service.isSummarizing(first.id), service.isSummarizing(second.id),
                service.isPending(first.id), service.isPending(second.id),
            ])
        }

        harness.service.summarizeInBackground(meeting: first, modelContext: context)
        try await waitUntilIdle(harness.service)
        observed = probe.flags.map { ($0[0], $0[1], $0[2], $0[3]) }

        XCTAssertEqual(observed.count, 1)
        XCTAssertEqual(observed.first?.0, true, "the first is summarizing")
        XCTAssertEqual(observed.first?.1, false, "the second is not summarizing yet")
        XCTAssertEqual(observed.first?.2, false)
        XCTAssertEqual(observed.first?.3, true, "the second is pending")
    }

    /// An automatic request whose meeting got a summary meanwhile is dropped
    /// when its turn comes; an explicit one (Regenerate) is not re-checked.
    func testAPendingAutomaticRequestThatNoLongerAppliesIsDropped() async throws {
        for explicit in [false, true] {
            let context = try makeContext()
            let first = makeMeeting("First", in: context)
            let second = makeMeeting("Second", in: context)
            let probe = Probe()
            let harness = makeService(probe: probe, outcomes: [.success(summaryReply)]) {
                guard let service = probe.service, service.summarizingMeetingID == first.id else { return }
                if explicit {
                    service.summarizeInBackground(meeting: second, modelContext: context)
                } else {
                    service.requestAutomaticSummary(meeting: second, modelContext: context)
                }
                second.summary = "# Written meanwhile"
            }
            harness.defaults.set(true, forKey: AppPreferenceKey.autoSummarizeAfterTranscription)

            harness.service.summarizeInBackground(meeting: first, modelContext: context)
            try await waitUntilIdle(harness.service)

            XCTAssertEqual(harness.stub.calls.count, explicit ? 2 : 1)
            if explicit {
                XCTAssertNotEqual(second.summary, "# Written meanwhile", "Regenerate replaces the summary")
            } else {
                XCTAssertEqual(second.summary, "# Written meanwhile", "the automatic request is dropped")
            }
            XCTAssertEqual(harness.preventer.active, 0)
        }
    }

    /// Summarize, a template pick, Regenerate or Retry for a meeting whose
    /// automatic summary waits makes that entry the user's own: it is no
    /// longer re-checked (so not dropped as "no longer needed") and runs with
    /// the chosen template. An automatic request never downgrades an explicit one.
    func testAnExplicitRequestUpgradesAPendingAutomaticOne() async throws {
        for automaticFirst in [true, false] {
            let context = try makeContext()
            let first = makeMeeting("First", in: context)
            let second = makeMeeting("Second", in: context)
            let probe = Probe()
            let harness = makeService(probe: probe, outcomes: [.success(summaryReply)]) {
                guard let service = probe.service, service.summarizingMeetingID == first.id else { return }
                if automaticFirst {
                    service.requestAutomaticSummary(meeting: second, modelContext: context)
                    service.summarizeInBackground(meeting: second, modelContext: context, templateID: "workshop")
                } else {
                    service.summarizeInBackground(meeting: second, modelContext: context, templateID: "workshop")
                    service.requestAutomaticSummary(meeting: second, modelContext: context)
                }
                probe.pendingAtGenerate.append(service.pendingMeetingIDs)
                // Would make a still-automatic entry "no longer needed".
                second.summary = "# Written meanwhile"
            }
            harness.defaults.set(true, forKey: AppPreferenceKey.autoSummarizeAfterTranscription)

            harness.service.summarizeInBackground(meeting: first, modelContext: context)
            try await waitUntilIdle(harness.service)

            XCTAssertEqual(probe.pendingAtGenerate.first, [second.id], "still one entry for the meeting")
            XCTAssertEqual(harness.stub.calls.count, 2, "the explicit request is not dropped (automaticFirst: \(automaticFirst))")
            XCTAssertNotEqual(second.summary, "# Written meanwhile")
            XCTAssertEqual(second.summaryTemplateID, "workshop", "it runs with the chosen template")
            XCTAssertEqual(harness.preventer.active, 0)
        }
    }

    /// Cancel, Retry while the cancelled run unwinds, Cancel again: the retry
    /// waiting behind the unwinding run is cancelled too.
    func testCancelAfterRetryAfterCancelAlsoDropsTheQueuedRetry() async throws {
        let context = try makeContext()
        let meeting = makeMeeting("Twice cancelled", in: context)
        let probe = Probe()
        let harness = makeService(
            probe: probe,
            outcomes: [.failure(CancellationError()), .success(summaryReply)]
        ) {
            guard let service = probe.service, probe.runningAtGenerate.isEmpty else { return }
            probe.runningAtGenerate.append(service.summarizingMeetingID)
            service.cancel(meetingID: meeting.id)
            service.summarizeInBackground(meeting: meeting, modelContext: context)
            probe.flags.append([service.isPending(meeting.id)])
            service.cancel(meetingID: meeting.id)
            probe.flags.append([service.isPending(meeting.id)])
        }

        harness.service.summarizeInBackground(meeting: meeting, modelContext: context)
        try await waitUntilIdle(harness.service)

        XCTAssertEqual(probe.flags, [[true], [false]], "the retry waited, then the second cancel removed it")
        XCTAssertEqual(harness.stub.calls.count, 1, "the cancelled retry never reaches the provider")
        XCTAssertNil(meeting.summary)
        XCTAssertEqual(harness.preventer.active, 0)
    }

    func testAPendingRequestForADeletedMeetingIsDropped() async throws {
        let context = try makeContext()
        let first = makeMeeting("First", in: context)
        let second = makeMeeting("Second", in: context)
        let probe = Probe()
        let harness = makeService(probe: probe, outcomes: [.success(summaryReply)]) {
            guard let service = probe.service, service.summarizingMeetingID == first.id else { return }
            service.summarizeInBackground(meeting: second, modelContext: context)
            context.delete(second)
            try? context.save()
        }

        harness.service.summarizeInBackground(meeting: first, modelContext: context)
        try await waitUntilIdle(harness.service)

        XCTAssertEqual(harness.stub.calls.count, 1)
        XCTAssertEqual(harness.preventer.active, 0)
    }

    /// Cancelling the running summary does not block the one waiting behind it.
    func testCancellingTheRunningSummaryStartsTheNextPendingOne() async throws {
        let context = try makeContext()
        let first = makeMeeting("First", in: context)
        let second = makeMeeting("Second", in: context)
        let probe = Probe()
        let harness = makeService(
            probe: probe,
            outcomes: [.failure(CancellationError()), .success(summaryReply)]
        ) {
            guard let service = probe.service, service.summarizingMeetingID == first.id else { return }
            service.summarizeInBackground(meeting: second, modelContext: context)
            service.cancel(meetingID: first.id)
        }

        harness.service.summarizeInBackground(meeting: first, modelContext: context)
        try await waitUntilIdle(harness.service)

        XCTAssertNil(first.summary)
        XCTAssertNil(harness.service.error(for: first.id), "a cancel is not an error")
        XCTAssertNotNil(second.summary, "the pending one still ran")
        XCTAssertEqual(harness.preventer.active, 0)
    }

    func testCancellingAPendingSummaryRemovesItOnly() async throws {
        let context = try makeContext()
        let first = makeMeeting("First", in: context)
        let second = makeMeeting("Second", in: context)
        let probe = Probe()
        let harness = makeService(probe: probe, outcomes: [.success(summaryReply)]) {
            guard let service = probe.service, service.summarizingMeetingID == first.id else { return }
            service.summarizeInBackground(meeting: second, modelContext: context)
            service.cancel(meetingID: second.id)
        }

        harness.service.summarizeInBackground(meeting: first, modelContext: context)
        try await waitUntilIdle(harness.service)

        XCTAssertNotNil(first.summary)
        XCTAssertNil(second.summary)
        XCTAssertEqual(harness.stub.calls.count, 1)
    }

    // MARK: - Scoped state

    func testAnErrorForOneMeetingIsNotReportedForAnother() async throws {
        let context = try makeContext()
        // No transcript and no notes: fails before any provider call.
        let failing = Meeting(title: "Empty", date: SummaryFixtures.meetingDate, status: .completed)
        context.insert(failing)
        let succeeding = makeMeeting("Second", in: context)
        let harness = makeService(probe: Probe(), outcomes: [.success(summaryReply)])

        harness.service.summarizeInBackground(meeting: failing, modelContext: context)
        harness.service.summarizeInBackground(meeting: succeeding, modelContext: context)
        try await waitUntilIdle(harness.service)

        XCTAssertEqual(harness.service.error(for: failing.id), SummarizationError.missingSourceMaterial.localizedDescription)
        XCTAssertNil(harness.service.error(for: succeeding.id), "meeting A's error is not reported for meeting B")
        XCTAssertNotNil(succeeding.summary, "a failed summary does not block the one behind it")
        XCTAssertEqual(harness.preventer.active, 0)

        harness.service.clearError(for: succeeding.id)
        XCTAssertNotNil(harness.service.error(for: failing.id), "clearing B leaves A's error")
        harness.service.clearError(for: failing.id)
        XCTAssertNil(harness.service.error(for: failing.id))
    }

    func testAWarningBelongsToTheMeetingItCameFrom() async throws {
        let context = try makeContext()
        let truncated = makeMeeting("Truncated", in: context)
        let clean = makeMeeting("Clean", in: context)
        let harness = makeService(
            probe: Probe(),
            outcomes: [.success(summaryReply)],
            truncatedFlags: [true, false]
        )

        harness.service.summarizeInBackground(meeting: truncated, modelContext: context)
        harness.service.summarizeInBackground(meeting: clean, modelContext: context)
        try await waitUntilIdle(harness.service)

        XCTAssertNotNil(harness.service.warning(for: truncated.id))
        XCTAssertNil(harness.service.warning(for: clean.id), "the next run does not inherit or clear another meeting's warning")
        harness.service.clearWarning(for: truncated.id)
        XCTAssertNil(harness.service.warning(for: truncated.id))
    }

    // MARK: - Export

    func testASavedSummarySchedulesOneExport() async throws {
        let context = try makeContext()
        let meeting = makeMeeting("Export", in: context)
        let harness = makeService(probe: Probe(), outcomes: [.success(summaryReply)])
        let reporter = ExportStatusCenter()
        harness.service.exportReporter = reporter

        harness.service.summarizeInBackground(meeting: meeting, modelContext: context)
        try await waitUntilIdle(harness.service)
        await harness.coalescer.waitUntilIdle()

        XCTAssertNotNil(meeting.summary)
        XCTAssertEqual(harness.exports.meetingIDs, [meeting.id])
        XCTAssertTrue(harness.exports.reporters.allSatisfy { $0 === reporter })
    }

    func testAFailedSummaryExportsNothing() async throws {
        let context = try makeContext()
        let empty = Meeting(title: "Empty", date: SummaryFixtures.meetingDate, status: .completed)
        context.insert(empty)
        let harness = makeService(probe: Probe(), outcomes: [.success(summaryReply)])

        harness.service.summarizeInBackground(meeting: empty, modelContext: context)
        try await waitUntilIdle(harness.service)
        await harness.coalescer.waitUntilIdle()

        XCTAssertEqual(harness.exports.meetingIDs, [])
    }

    // MARK: - Sleep assertion

    func testTheSleepAssertionIsHeldWhileSummarizingAndReleasedAfter() async throws {
        let context = try makeContext()
        let first = makeMeeting("First", in: context)
        let second = makeMeeting("Second", in: context)
        let probe = Probe()
        let harness = makeService(probe: probe, outcomes: [.success(summaryReply)]) {
            probe.activeAtGenerate.append(probe.preventer?.active ?? -1)
            guard let service = probe.service, service.summarizingMeetingID == first.id else { return }
            service.summarizeInBackground(meeting: second, modelContext: context)
        }

        harness.service.summarizeInBackground(meeting: first, modelContext: context)
        XCTAssertEqual(harness.preventer.active, 1, "taken as soon as the summary is requested")
        try await waitUntilIdle(harness.service)

        XCTAssertEqual(probe.activeAtGenerate, [1, 1], "one assertion, held through both runs")
        XCTAssertEqual(harness.preventer.begun, 1, "the pending one joins the held assertion")
        XCTAssertEqual(harness.preventer.active, 0, "released once nothing runs or waits")
        XCTAssertEqual(harness.preventer.reasons, ["Casablanca is summarizing a meeting"])
    }

    func testTheSleepAssertionIsReleasedAfterAFailure() async throws {
        let context = try makeContext()
        let meeting = makeMeeting("Failing", in: context)
        let harness = makeService(
            probe: Probe(),
            outcomes: [.failure(LLMProviderError.requestFailed(provider: "Stub", kind: .httpStatus(400), message: "bad"))]
        )

        harness.service.summarizeInBackground(meeting: meeting, modelContext: context)
        XCTAssertEqual(harness.preventer.active, 1)
        try await waitUntilIdle(harness.service)

        XCTAssertNotNil(harness.service.error(for: meeting.id))
        XCTAssertEqual(harness.preventer.active, 0)
        XCTAssertEqual(harness.preventer.begun, 1)
    }

    func testTheSleepAssertionIsReleasedAfterACancel() async throws {
        let context = try makeContext()
        let meeting = makeMeeting("Cancelled", in: context)
        let probe = Probe()
        let harness = makeService(probe: probe, outcomes: [.failure(CancellationError())]) {
            probe.service?.cancelBackgroundWork()
        }

        harness.service.summarizeInBackground(meeting: meeting, modelContext: context)
        try await waitUntilIdle(harness.service)

        XCTAssertNil(harness.service.error(for: meeting.id))
        XCTAssertEqual(harness.preventer.active, 0)
    }

    // MARK: - Helpers

    /// Main-actor state the stub's `onGenerate` hook reads and writes.
    @MainActor
    private final class Probe {
        var service: SummarizationService?
        var preventer: CountingSleepPreventer?
        var runningAtGenerate: [UUID?] = []
        var pendingAtGenerate: [[UUID]] = []
        var activeAtGenerate: [Int] = []
        var flags: [[Bool]] = []
    }

    private final class ExportLog {
        var meetingIDs: [UUID] = []
        var reporters: [ExportStatusCenter?] = []
    }

    private struct Harness {
        let service: SummarizationService
        let stub: StubLLMProvider
        let defaults: UserDefaults
        let preventer: CountingSleepPreventer
        let coalescer: MeetingExportCoalescer
        let exports: ExportLog
    }

    private func makeService(
        probe: Probe,
        outcomes: [Result<String, Error>],
        truncatedFlags: [Bool] = [],
        onGenerate: (@MainActor @Sendable () -> Void)? = nil
    ) -> Harness {
        let stub = StubLLMProvider(outcomes: outcomes, truncatedFlags: truncatedFlags, onGenerate: onGenerate)
        let defaults = makeScratchDefaults(label: "summary-queue")
        defaults.set(false, forKey: AppPreferenceKey.summaryThinkingEnabled)
        AppPreferences.setPrepTodoStorage(.local, in: defaults)
        let preventer = CountingSleepPreventer()
        let coalescer = MeetingExportCoalescer(delay: .zero, sleep: { _ in })
        let exports = ExportLog()
        let service = SummarizationService(
            providerFactory: { stub },
            userDefaults: defaults,
            retryPolicy: LLMRetryPolicy(maxAttempts: 1, baseDelay: 0, sleep: { _ in }),
            attendeeProvider: StaticAttendeeProvider(attendees: []),
            prepLoader: { _, _ in nil },
            calendar: SummaryFixtures.amsterdamCalendar,
            todoDecisionLog: TodoDecisionLog(fileURL: makeScratchVault("summary-queue-log").appendingPathComponent("log.jsonl")),
            exportCoalescer: coalescer,
            automaticExporter: { meeting, _, reporter in
                exports.meetingIDs.append(meeting.id)
                exports.reporters.append(reporter)
            },
            sleepPreventer: preventer
        )
        probe.service = service
        probe.preventer = preventer
        return Harness(
            service: service, stub: stub, defaults: defaults,
            preventer: preventer, coalescer: coalescer, exports: exports
        )
    }

    private func waitUntilIdle(_ service: SummarizationService) async throws {
        let deadline = Date().addingTimeInterval(5)
        while service.summarizingMeetingID != nil || !service.pendingMeetingIDs.isEmpty, Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertNil(service.summarizingMeetingID, "the queue drained in time")
        XCTAssertEqual(service.pendingMeetingIDs, [])
    }

    private func makeMeeting(_ title: String, in context: ModelContext) -> Meeting {
        let meeting = Meeting(title: title, date: SummaryFixtures.meetingDate, status: .completed)
        meeting.transcript = "[00:10] Joris: We bespreken de planning.\n[00:20] Kim: Prima."
        context.insert(meeting)
        try? context.save()
        return meeting
    }

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Meeting.self, TodoItem.self])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        return ModelContext(try ModelContainer(for: schema, configurations: [configuration]))
    }
}

/// Counts idle-sleep assertions instead of taking real ones.
final class CountingSleepPreventer: SleepPreventing {
    private(set) var begun = 0
    private(set) var ended = 0
    private(set) var reasons: [String] = []
    var active: Int { begun - ended }

    func begin(reason: String) -> SleepPreventionToken {
        begun += 1
        reasons.append(reason)
        return SleepPreventionToken { [weak self] in self?.ended += 1 }
    }
}
