import SwiftData
import XCTest
@testable import Casablanca

/// One WhisperKit instance means one transcription at a time. A meeting asked
/// for while another one genuinely runs used to be refused, and nothing started
/// it later: 2 of 6 recordings in one day were never transcribed. These tests
/// pin the queue that replaces the refusal — FIFO, validated at dequeue, with a
/// per-meeting cancel and per-meeting errors. Whisper and the pipeline are
/// replaced through the service's DEBUG seams; the queue itself is production
/// code.
@MainActor
final class TranscriptionQueueTests: XCTestCase {

    private var temporaryFiles: [URL] = []

    override func tearDown() {
        for url in temporaryFiles {
            try? FileManager.default.removeItem(at: url)
        }
        temporaryFiles = []
        super.tearDown()
    }

    // MARK: - Queueing

    func testSecondMeetingIsQueuedNotRefusedAndNoErrorIsSet() async throws {
        let context = try makeInMemoryModelContext()
        let running = try makeMeeting(titled: "Sprint Review", in: context)
        let waiting = try makeMeeting(titled: "Retro", in: context)
        let service = makeService()
        service.pipelineOverrideForTesting = makeFakePipeline()

        let gate = Gate()
        let decoded = EventLog()
        service.transcribeOverrideForTesting = { url, _ in
            decoded.append(url.lastPathComponent)
            await gate.wait()
            return makeResult(text: "hello")
        }

        start(service, running, context)
        start(service, waiting, context)

        XCTAssertEqual(service.transcribingMeetingID, running.id, "The live run keeps the service")
        XCTAssertEqual(service.queuedMeetingIDs, [waiting.id], "The second meeting waits its turn")
        XCTAssertTrue(service.isQueued(waiting.id))
        XCTAssertFalse(service.isQueued(running.id), "The running meeting is not also queued")
        XCTAssertNil(service.error(for: waiting.id), "Waiting is not a failure")
        XCTAssertNil(service.error(for: running.id))

        gate.open()
        await service.waitForBackgroundWorkForTesting()

        XCTAssertEqual(decoded.events.count, 2, "The queued meeting was transcribed after all")
        XCTAssertEqual(service.queuedMeetingIDs, [])
        XCTAssertNil(service.transcribingMeetingID)
    }

    func testQueuedMeetingsRunInFIFOOrderAndADuplicateRequestIsIgnored() async throws {
        let context = try makeInMemoryModelContext()
        let first = try makeMeeting(titled: "First", in: context)
        let second = try makeMeeting(titled: "Second", in: context)
        let third = try makeMeeting(titled: "Third", in: context)
        let service = makeService()
        service.pipelineOverrideForTesting = makeFakePipeline()

        let gate = Gate()
        let decoded = EventLog()
        let names = fileNames([first: "first", second: "second", third: "third"])
        service.transcribeOverrideForTesting = { url, _ in
            decoded.append(names[url.lastPathComponent] ?? "?")
            await gate.wait()
            return makeResult(text: "hello")
        }

        start(service, first, context)
        start(service, second, context)
        start(service, third, context)
        // A re-appearing view for a meeting that is already waiting.
        start(service, second, context)

        XCTAssertEqual(service.queuedMeetingIDs, [second.id, third.id], "FIFO, and no duplicate entry")

        gate.open()
        await service.waitForBackgroundWorkForTesting()

        XCTAssertEqual(decoded.events, ["first", "second", "third"], "Each one ran once, in request order")
        XCTAssertEqual(service.lastCompletedMeetingID, third.id)
        XCTAssertNil(service.transcribingMeetingID)
    }

    // MARK: - Validation at dequeue

    func testQueuedMeetingWhoseRecordingIsGoneIsDroppedAndTheNextRuns() async throws {
        let context = try makeInMemoryModelContext()
        let running = try makeMeeting(titled: "Running", in: context)
        let fileGone = try makeMeeting(titled: "File gone", in: context)
        let next = try makeMeeting(titled: "Next", in: context)

        let service = try await assertDequeueSkips(fileGone, thenRuns: next, after: running, in: context) {
            try FileManager.default.removeItem(atPath: fileGone.recordingFileURL ?? "")
        }

        // Still `.processing`: its open view needs an error to offer Retry/Skip
        // instead of a screen waiting for a run that will never come.
        // And says so in a sentence: the Retry/Skip alert shows this text.
        XCTAssertEqual(
            service.error(for: fileGone.id)?.localizedDescription,
            "The recording for this meeting could not be found."
        )
        XCTAssertNil(service.error(for: next.id))
    }

    func testAMeetingWithoutARecordingReportsItInASentence() throws {
        let context = try makeInMemoryModelContext()
        let meeting = try makeMeeting(titled: "No recording", in: context)
        meeting.recordingFileURL = nil
        let service = makeService()

        start(service, meeting, context)

        XCTAssertNil(service.transcribingMeetingID, "nothing to run")
        XCTAssertEqual(
            service.error(for: meeting.id)?.localizedDescription,
            "The recording for this meeting could not be found."
        )
    }

    func testAFileNotFoundStillNamesThePath() {
        XCTAssertEqual(
            TranscriptionError.fileNotFound("/tmp/x.wav").localizedDescription,
            "Audio file not found at /tmp/x.wav"
        )
    }

    func testQueuedMeetingWhoseStatusChangedIsDroppedAndTheNextRuns() async throws {
        let context = try makeInMemoryModelContext()
        let running = try makeMeeting(titled: "Running", in: context)
        let skipped = try makeMeeting(titled: "Skipped", in: context)
        let next = try makeMeeting(titled: "Next", in: context)

        let service = try await assertDequeueSkips(skipped, thenRuns: next, after: running, in: context) {
            // "Skip Transcription" elsewhere, while it waited.
            skipped.status = .completed
        }
        XCTAssertNil(service.error(for: skipped.id), "Only a missing recording is reported; this drop is log-only")
    }

    func testQueuedMeetingThatWasDeletedIsDroppedAndTheNextRuns() async throws {
        let context = try makeInMemoryModelContext()
        let running = try makeMeeting(titled: "Running", in: context)
        let deleted = try makeMeeting(titled: "Deleted", in: context)
        let next = try makeMeeting(titled: "Next", in: context)

        try await assertDequeueSkips(deleted, thenRuns: next, after: running, in: context) {
            context.delete(deleted)
            try context.save()
        }
    }

    /// Deleted in the sidebar (hidden, undo still possible) while it waited:
    /// the same "live" check the summary queue applies skips it.
    func testQueuedMeetingThatWasSoftDeletedIsDroppedAndTheNextRuns() async throws {
        let context = try makeInMemoryModelContext()
        let running = try makeMeeting(titled: "Running", in: context)
        let softDeleted = try makeMeeting(titled: "Soft-deleted", in: context)
        let next = try makeMeeting(titled: "Next", in: context)
        let coalescer = MeetingExportCoalescer(delay: .zero, sleep: { _ in })
        let isHidden = Flag()
        let softDeletedID = softDeleted.id
        coalescer.isPendingDeletion = { id in id == softDeletedID && isHidden.value }

        let service = try await assertDequeueSkips(
            softDeleted,
            thenRuns: next,
            after: running,
            in: context,
            service: makeService(exportCoalescer: coalescer)
        ) {
            isHidden.set(true)
        }
        XCTAssertNil(service.error(for: softDeleted.id), "a skipped soft-deleted meeting reports nothing")
    }

    func testEachCompletionIsObservableWhenAQueuedMeetingFollows() async throws {
        let context = try makeInMemoryModelContext()
        let first = try makeMeeting(titled: "First", in: context)
        let second = try makeMeeting(titled: "Second", in: context)
        let service = makeService()
        service.pipelineOverrideForTesting = makeFakePipeline()

        let gate = Gate()
        let seenAtSecondStart = EventLog()
        let names = fileNames([first: "first", second: "second"])
        let firstID = first.id
        service.transcribeOverrideForTesting = { [unowned service] url, _ in
            if names[url.lastPathComponent] == "second" {
                // Views learn that THEIR meeting is done from this property; the
                // next queued run must not wipe it before they can see it.
                let completed = service.lastCompletedMeetingID
                seenAtSecondStart.append(completed == firstID ? "first" : String(describing: completed))
            }
            await gate.wait()
            return makeResult(text: "hello")
        }

        start(service, first, context)
        start(service, second, context)
        gate.open()
        await service.waitForBackgroundWorkForTesting()

        XCTAssertEqual(seenAtSecondStart.events, ["first"], "The first completion is still visible when the second starts")
        XCTAssertEqual(service.lastCompletedMeetingID, second.id)
    }

    // MARK: - Per-meeting cancel

    func testCancellingAQueuedMeetingLeavesTheRunningOneUntouched() async throws {
        let context = try makeInMemoryModelContext()
        let running = try makeMeeting(titled: "Running", in: context)
        let waiting = try makeMeeting(titled: "Waiting", in: context)
        let service = makeService()
        service.pipelineOverrideForTesting = makeFakePipeline()

        let gate = Gate()
        let decoded = EventLog()
        let cancellationSeen = Flag()
        let names = fileNames([running: "running", waiting: "waiting"])
        service.transcribeOverrideForTesting = { url, _ in
            decoded.append(names[url.lastPathComponent] ?? "?")
            await gate.wait()
            cancellationSeen.set(Task.isCancelled)
            return makeResult(text: "hello")
        }

        start(service, running, context)
        start(service, waiting, context)
        service.cancel(meetingID: waiting.id)

        XCTAssertEqual(service.queuedMeetingIDs, [], "The cancelled meeting left the queue")
        XCTAssertEqual(service.transcribingMeetingID, running.id, "The running meeting kept going")

        gate.open()
        await service.waitForBackgroundWorkForTesting()

        XCTAssertFalse(cancellationSeen.value, "The running decode was never cancelled")
        XCTAssertEqual(decoded.events, ["running"], "The cancelled meeting never ran")
        XCTAssertEqual(service.lastCompletedMeetingID, running.id)
    }

    func testCancellingTheRunningMeetingStartsTheNextQueuedOne() async throws {
        let context = try makeInMemoryModelContext()
        let running = try makeMeeting(titled: "Running", in: context)
        let waiting = try makeMeeting(titled: "Waiting", in: context)
        let service = makeService()
        service.pipelineOverrideForTesting = makeFakePipeline()

        let decoded = EventLog()
        let names = fileNames([running: "running", waiting: "waiting"])
        service.transcribeOverrideForTesting = { url, _ in
            let name = names[url.lastPathComponent] ?? "?"
            decoded.append("\(name) started")
            if name == "running" {
                do {
                    try await Task.sleep(nanoseconds: 60_000_000_000)
                } catch {
                    decoded.append("running unwound")
                    throw error
                }
            }
            decoded.append("\(name) finished")
            return makeResult(text: "hello")
        }

        start(service, running, context)
        start(service, waiting, context)
        service.cancel(meetingID: running.id)

        await service.waitForBackgroundWorkForTesting()

        XCTAssertEqual(
            decoded.events,
            ["running started", "running unwound", "waiting started", "waiting finished"],
            "The cancelled run unwinds, then the queued meeting runs"
        )
        XCTAssertEqual(service.lastCompletedMeetingID, waiting.id)
        XCTAssertNil(service.error(for: running.id), "Cancel is user intent, not a failure")
        XCTAssertEqual(service.queuedMeetingIDs, [])
    }

    // MARK: - Per-meeting errors

    func testAnErrorStaysWithItsMeetingAcrossAnotherMeetingsRun() async throws {
        let context = try makeInMemoryModelContext()
        let failing = try makeMeeting(titled: "Failing", in: context)
        let other = try makeMeeting(titled: "Other", in: context)
        let service = makeService()
        service.pipelineOverrideForTesting = makeFakePipeline()

        let gate = Gate()
        let names = fileNames([failing: "failing", other: "other"])
        service.transcribeOverrideForTesting = { url, _ in
            await gate.wait()
            if names[url.lastPathComponent] == "failing" {
                throw TranscriptionError.invalidAudioFormat
            }
            return makeResult(text: "hello")
        }

        start(service, failing, context)
        start(service, other, context)
        gate.open()
        await service.waitForBackgroundWorkForTesting()

        XCTAssertEqual(service.lastCompletedMeetingID, other.id, "The other meeting's run started and ended")
        guard case .invalidAudioFormat = service.error(for: failing.id) else {
            return XCTFail("The failure belongs to its meeting, got \(String(describing: service.error(for: failing.id)))")
        }
        XCTAssertNil(service.error(for: other.id), "The other meeting never inherits it")

        service.clearError(for: failing.id)
        XCTAssertNil(service.error(for: failing.id))
    }

    // MARK: - Live state of a new run

    /// The view reads the live segments, progress and status as soon as the
    /// service names its meeting, so a run starts with none of the previous
    /// run's: not only once its own decode begins.
    func testAnAdmittedRunStartsWithoutThePreviousRunsLiveState() async throws {
        let context = try makeInMemoryModelContext()
        let previous = try makeMeeting(titled: "Previous", in: context)
        let next = try makeMeeting(titled: "Next", in: context)
        let service = makeService()
        service.pipelineOverrideForTesting = makeFakePipeline()
        service.transcribeOverrideForTesting = { [unowned service] _, _ in
            // What a finished decode leaves behind.
            service.progress = 1
            service.statusMessage = "Transcription complete"
            service.currentSegments = [TranscriptSegment(startTime: 0, endTime: 1, text: "old words")]
            return makeResult(text: "hello")
        }
        start(service, previous, context)
        await service.waitForBackgroundWorkForTesting()
        XCTAssertEqual(service.progress, 1, "precondition: the previous run's state is still there")

        start(service, next, context)

        XCTAssertEqual(service.transcribingMeetingID, next.id)
        XCTAssertEqual(service.progress, 0)
        XCTAssertEqual(service.statusMessage, "")
        XCTAssertTrue(service.currentSegments.isEmpty)
        await service.waitForBackgroundWorkForTesting()
    }

    // MARK: - Safe to quit

    /// The update's "safe to quit" probe asks this: a run counts from its
    /// admission to the end of its pipeline (not only the decode, which is
    /// all `isTranscribing` covers), and a queued meeting counts too.
    func testWorkInFlightCoversThePipelineTailAndTheQueue() async throws {
        let context = try makeInMemoryModelContext()
        let running = try makeMeeting(titled: "Running", in: context)
        let waiting = try makeMeeting(titled: "Waiting", in: context)
        let service = makeService()
        let pipelineGate = Gate()
        let observed = EventLog()
        service.pipelineOverrideForTesting = makeFakePipeline(export: { [unowned service] _ in
            // The decode is over; the pipeline tail still runs.
            observed.append("tail: transcribing \(service.isTranscribing), in flight \(service.hasWorkInFlight)")
            await pipelineGate.wait()
        })
        service.transcribeOverrideForTesting = { _, _ in makeResult(text: "hello") }

        XCTAssertFalse(service.hasWorkInFlight, "idle")
        start(service, running, context)
        start(service, waiting, context)
        XCTAssertTrue(service.hasWorkInFlight)
        service.cancel(meetingID: running.id)
        XCTAssertTrue(service.hasWorkInFlight, "the queued meeting still has to run")

        pipelineGate.open()
        await service.waitForBackgroundWorkForTesting()

        XCTAssertEqual(observed.events, ["tail: transcribing false, in flight true"])
        XCTAssertFalse(service.hasWorkInFlight, "nothing runs or waits")
    }

    // MARK: - Launch re-queue

    /// Quit with A transcribing and B, C queued; relaunch: all three go back
    /// in the queue and A starts. Quit again while A still runs. Only A's run
    /// started, so only A has spent its one re-queue: the next launch
    /// re-queues B and C and sends A through the ordinary recovery.
    func testALaunchReQueueIsSpentOnlyByTheMeetingWhoseRunStarted() async throws {
        let context = try makeInMemoryModelContext()
        let first = try makeMeeting(titled: "A", in: context)
        let second = try makeMeeting(titled: "B", in: context)
        let third = try makeMeeting(titled: "C", in: context)
        try context.save()
        let defaults = makeScratchDefaults(label: "launch-requeue")
        let attempts = TranscriptionRequeueAttempts(defaults: defaults)

        let firstGate = Gate()
        let firstLaunch = makeService()
        firstLaunch.pipelineOverrideForTesting = makeFakePipeline()
        firstLaunch.transcribeOverrideForTesting = { _, _ in
            await firstGate.wait()
            return makeResult(text: "hello")
        }
        launch(firstLaunch, context, defaults)

        // The sweep's fetch order decides which one starts; call it A.
        let started = try XCTUnwrap(firstLaunch.transcribingMeetingID)
        let waited = Set([first.id, second.id, third.id]).subtracting([started])
        XCTAssertEqual(Set(firstLaunch.queuedMeetingIDs), waited, "all three went back in the queue")
        XCTAssertTrue(attempts.hasAttempted(started), "A's run started: marked before its decode")
        for id in waited {
            XCTAssertFalse(attempts.hasAttempted(id), "B and C only waited")
        }

        // The second launch, over the same store: all three are still `.processing`.
        let secondGate = Gate()
        let secondLaunch = makeService()
        secondLaunch.pipelineOverrideForTesting = makeFakePipeline()
        secondLaunch.transcribeOverrideForTesting = { _, _ in
            await secondGate.wait()
            return makeResult(text: "hello")
        }
        launch(secondLaunch, context, defaults)

        let requeuedAgain = [secondLaunch.transcribingMeetingID].compactMap { $0 } + secondLaunch.queuedMeetingIDs
        XCTAssertEqual(Set(requeuedAgain), waited, "B and C are re-queued the second time")
        XCTAssertFalse(requeuedAgain.contains(started), "A, whose run started, is not re-queued a second time")
        let startedMeeting = try XCTUnwrap([first, second, third].first { $0.id == started })
        XCTAssertEqual(startedMeeting.status, .completed, "A goes through the ordinary stale recovery")

        // Stop both "launches" without starting anything else.
        for service in [firstLaunch, secondLaunch] {
            for id in service.queuedMeetingIDs { service.cancel(meetingID: id) }
            service.cancel()
        }
        firstGate.open()
        secondGate.open()
        await firstLaunch.waitForBackgroundWorkForTesting()
        await secondLaunch.waitForBackgroundWorkForTesting()
    }

    /// A re-queued meeting whose run completes has nothing left to protect
    /// against: its mark is cleared, so the persisted list does not grow.
    func testALaunchReQueuedRunThatCompletesClearsItsMark() async throws {
        let context = try makeInMemoryModelContext()
        let meeting = try makeMeeting(titled: "Completes", in: context)
        try context.save()
        let defaults = makeScratchDefaults(label: "launch-requeue-clear")
        let service = makeService()
        service.pipelineOverrideForTesting = makeFakePipeline()
        let markedAtDecode = Flag()
        let attempts = TranscriptionRequeueAttempts(defaults: defaults)
        let meetingID = meeting.id
        service.transcribeOverrideForTesting = { _, _ in
            markedAtDecode.set(attempts.hasAttempted(meetingID))
            return makeResult(text: "hello")
        }

        launch(service, context, defaults)
        await service.waitForBackgroundWorkForTesting()

        XCTAssertTrue(markedAtDecode.value, "marked before the decode ran")
        XCTAssertEqual(service.lastCompletedMeetingID, meeting.id)
        XCTAssertFalse(attempts.hasAttempted(meeting.id), "cleared once the run completed")
        XCTAssertEqual(defaults.stringArray(forKey: TranscriptionRequeueAttempts.defaultsKey) ?? [], [])
    }

    // MARK: - Waiting copy (pure)

    func testWaitingMessageWithOneMeetingQueuedHasNoPosition() {
        let id = UUID()
        XCTAssertEqual(
            TranscriptionQueueCopy.waitingMessage(for: id, in: [id]),
            "Waiting for another transcription to finish"
        )
    }

    func testWaitingMessageWithSeveralQueuedShowsThePosition() {
        let ids = [UUID(), UUID(), UUID()]
        XCTAssertEqual(
            TranscriptionQueueCopy.waitingMessage(for: ids[1], in: ids),
            "Waiting for another transcription to finish (2 of 3 in queue)"
        )
    }

    func testWaitingMessageIsNilForAMeetingNotQueued() {
        XCTAssertNil(TranscriptionQueueCopy.waitingMessage(for: UUID(), in: [UUID()]))
    }

    // MARK: - Dequeue check (pure)

    func testDequeueCheckStartsAProcessingMeetingWithItsRecording() {
        XCTAssertEqual(
            QueuedTranscriptionCheck.verdict(meetingExists: true, status: .processing, recordingFileExists: true),
            .start
        )
    }

    func testDequeueCheckDropsWhatCanNoLongerRun() {
        XCTAssertEqual(
            QueuedTranscriptionCheck.verdict(meetingExists: false, status: nil, recordingFileExists: false),
            .drop(.meetingDeleted)
        )
        XCTAssertEqual(
            QueuedTranscriptionCheck.verdict(meetingExists: true, status: .completed, recordingFileExists: true),
            .drop(.noLongerProcessing)
        )
        XCTAssertEqual(
            QueuedTranscriptionCheck.verdict(meetingExists: true, status: .processing, recordingFileExists: false),
            .drop(.recordingMissing)
        )
    }

    // MARK: - Helpers

    /// Runs `running`, queues `skipped` then `next`, applies `invalidate` while
    /// they wait, and checks that `skipped` is passed over for `next`.
    @discardableResult
    private func assertDequeueSkips(
        _ skipped: Meeting,
        thenRuns next: Meeting,
        after running: Meeting,
        in context: ModelContext,
        service: TranscriptionService? = nil,
        invalidate: () throws -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> TranscriptionService {
        let service = service ?? makeService()
        service.pipelineOverrideForTesting = makeFakePipeline()
        let gate = Gate()
        let decoded = EventLog()
        let names = fileNames([running: "running", skipped: "skipped", next: "next"])
        let nextID = next.id
        service.transcribeOverrideForTesting = { url, _ in
            decoded.append(names[url.lastPathComponent] ?? "?")
            await gate.wait()
            return makeResult(text: "hello")
        }

        start(service, running, context)
        start(service, skipped, context)
        start(service, next, context)
        try invalidate()

        gate.open()
        await service.waitForBackgroundWorkForTesting()

        XCTAssertEqual(decoded.events, ["running", "next"], "The invalid entry was skipped", file: file, line: line)
        XCTAssertEqual(service.lastCompletedMeetingID, nextID, file: file, line: line)
        XCTAssertEqual(service.queuedMeetingIDs, [], file: file, line: line)
        return service
    }

    private func makeService(
        exportCoalescer: MeetingExportCoalescer = MeetingExportCoalescer(delay: .zero, sleep: { _ in })
    ) -> TranscriptionService {
        TranscriptionService(
            sleepPreventer: QueueTestSleepPreventer(),
            memoryPressureMonitor: QueueTestMemoryPressureMonitor(),
            exportCoalescer: exportCoalescer
        )
    }

    /// A `.processing` meeting — what every caller sets before asking — with a
    /// recording file that really exists, which the dequeue check looks for.
    private func makeMeeting(titled title: String, in context: ModelContext) throws -> Meeting {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("casablanca-queue-\(UUID().uuidString).wav")
        try Data("not really audio".utf8).write(to: url)
        temporaryFiles.append(url)
        let meeting = Meeting(title: title, date: Date(timeIntervalSince1970: 1_700_000_000))
        meeting.recordingFileURL = url.path
        meeting.status = .processing
        context.insert(meeting)
        return meeting
    }

    /// Recording file name → a short label, so a fake decode can report which
    /// meeting it is running for.
    private func fileNames(_ labels: [Meeting: String]) -> [String: String] {
        var result: [String: String] = [:]
        for (meeting, label) in labels {
            if let path = meeting.recordingFileURL {
                result[URL(fileURLWithPath: path).lastPathComponent] = label
            }
        }
        return result
    }

    private func makeFakePipeline(
        export: @escaping PostTranscriptionPipeline.Exporter = { _ in }
    ) -> PostTranscriptionPipeline {
        PostTranscriptionPipeline(
            correctTerminology: { transcript, _, _ in transcript },
            saveTranscript: { _, _ in URL(fileURLWithPath: "/dev/null") },
            export: export,
            compress: { url in url },
            defaults: UserDefaults(suiteName: "transcription-queue-\(UUID().uuidString)")!
        )
    }

    private func start(_ service: TranscriptionService, _ meeting: Meeting, _ context: ModelContext) {
        service.transcribeInBackground(
            meeting: meeting,
            modelContext: context,
            terminologyService: TerminologyService(),
            exportReporter: nil
        )
    }

    /// One launch's stale-processing recovery, wired as `AppModel` wires it.
    private func launch(_ service: TranscriptionService, _ context: ModelContext, _ defaults: UserDefaults) {
        let tracker = TranscriptionRequeueTracker(attempts: TranscriptionRequeueAttempts(defaults: defaults))
        tracker.observe(service)
        AppModel.recoverStaleProcessingMeetings(
            modelContext: context,
            transcriptionService: service,
            isSummarizationActive: false,
            requeueTracker: tracker,
            terminologyService: TerminologyService(),
            exportReporter: nil
        )
    }

    private func makeInMemoryModelContext() throws -> ModelContext {
        let schema = Schema([Meeting.self, TodoItem.self])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        return ModelContext(container)
    }
}

private func makeResult(text: String) -> TranscriptionResult {
    TranscriptionResult(
        segments: [TranscriptSegment(startTime: 0, endTime: 1, text: text)],
        fullText: text,
        duration: 1
    )
}

@MainActor
private final class EventLog {
    private(set) var events: [String] = []
    func append(_ event: String) { events.append(event) }
}

@MainActor
private final class Flag {
    private(set) var value = false
    func set(_ newValue: Bool) { value = newValue }
}

/// Holds a fake transcription open until the test releases it.
private actor Gate {
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuations.append($0) }
    }

    func openNow() {
        isOpen = true
        let waiting = continuations
        continuations = []
        for continuation in waiting { continuation.resume() }
    }
}

extension Gate {
    nonisolated func open() {
        Task { await self.openNow() }
    }
}

private final class QueueTestSleepPreventer: SleepPreventing {
    func begin(reason: String) -> SleepPreventionToken {
        SleepPreventionToken {}
    }
}

private final class QueueTestMemoryPressureMonitor: MemoryPressureMonitoring {
    func start(handler: @escaping @Sendable () -> Void) {}
}
