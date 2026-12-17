import XCTest
@testable import Casablanca

final class MeetingPipelineStateTests: XCTestCase {

    // Convenience builder with sensible "nothing happening" defaults.
    private func make(
        isThisMeetingTranscribing: Bool = false,
        transcriptionProgress: Double = 0,
        isSummarizingThisMeeting: Bool = false,
        isSummaryWaitingThisMeeting: Bool = false,
        summarizationPhase: SummarizationService.SummarizationPhase = .idle,
        summarizationStartedAt: Date? = nil,
        summarizationError: String? = nil,
        summarizationWarning: String? = nil,
        summarizationProviderName: String = "the model",
        autoExportFailure: AutoExportFailure? = nil,
        meetingStatus: MeetingStatus = .completed,
        hasTranscript: Bool = true,
        hasSummary: Bool = true,
        autoSummarize: Bool = false,
        autoExport: Bool = false
    ) -> MeetingPipelinePresentation {
        MeetingPipelinePresentation(
            isThisMeetingTranscribing: isThisMeetingTranscribing,
            transcriptionProgress: transcriptionProgress,
            isSummarizingThisMeeting: isSummarizingThisMeeting,
            isSummaryWaitingThisMeeting: isSummaryWaitingThisMeeting,
            summarizationPhase: summarizationPhase,
            summarizationStartedAt: summarizationStartedAt,
            summarizationError: summarizationError,
            summarizationWarning: summarizationWarning,
            summarizationProviderName: summarizationProviderName,
            autoExportFailure: autoExportFailure,
            meetingStatus: meetingStatus,
            hasTranscript: hasTranscript,
            hasSummary: hasSummary,
            autoSummarize: autoSummarize,
            autoExport: autoExport
        )
    }

    // MARK: - Stage derivation

    func testTranscribingStage() {
        let p = make(isThisMeetingTranscribing: true, transcriptionProgress: 0.42, meetingStatus: .processing)
        XCTAssertEqual(p.stage, .transcribing(progress: 0.42))
        XCTAssertTrue(p.isActive)
        XCTAssertFalse(p.hasError)
    }

    func testSummarizingStage() {
        let started = Date()
        let p = make(
            isSummarizingThisMeeting: true,
            summarizationPhase: .sending,
            summarizationStartedAt: started,
            hasSummary: false
        )
        XCTAssertEqual(p.stage, .summarizing(startedAt: started))
        XCTAssertTrue(p.isActive)
    }

    func testSummarizingTakesPriorityOverStaleProcessing() {
        // Even if the meeting status is .processing, an active summary wins.
        let p = make(
            isSummarizingThisMeeting: true,
            summarizationPhase: .sending,
            meetingStatus: .processing
        )
        if case .summarizing = p.stage {} else { XCTFail("expected summarizing, got \(p.stage)") }
    }

    func testTranscribingTakesPriorityOverEverything() {
        let p = make(
            isThisMeetingTranscribing: true,
            transcriptionProgress: 0.1,
            isSummarizingThisMeeting: true,
            summarizationError: "boom",
            meetingStatus: .processing
        )
        XCTAssertEqual(p.stage, .transcribing(progress: 0.1))
    }

    func testSummarizationFailedStage() {
        let p = make(summarizationError: "model unreachable", hasSummary: false)
        XCTAssertEqual(p.stage, .failed(stage: .summarization, message: "model unreachable"))
        XCTAssertTrue(p.hasError)
        XCTAssertFalse(p.isActive)
    }

    func testExportFailedStage() {
        let failure = AutoExportFailure(meetingID: UUID(), destination: "Obsidian", message: "vault missing")
        let p = make(autoExportFailure: failure)
        XCTAssertEqual(p.stage, .failed(stage: .export, message: "vault missing"))
        XCTAssertTrue(p.hasError)
    }

    func testSummarizationErrorTakesPriorityOverExportFailure() {
        let failure = AutoExportFailure(meetingID: UUID(), destination: "Obsidian", message: "vault missing")
        let p = make(summarizationError: "sum boom", autoExportFailure: failure)
        XCTAssertEqual(p.stage, .failed(stage: .summarization, message: "sum boom"))
    }

    func testStaleProcessingBecomesTranscriptionFailed() {
        // .processing with nothing running ⇒ interrupted transcription.
        let p = make(meetingStatus: .processing, hasTranscript: false, hasSummary: false)
        if case .failed(let stage, _) = p.stage {
            XCTAssertEqual(stage, .transcription)
        } else {
            XCTFail("expected failed(transcription), got \(p.stage)")
        }
    }

    func testAutoSummarizePendingShowsSummarizingNext() {
        let p = make(meetingStatus: .completed, hasTranscript: true, hasSummary: false, autoSummarize: true)
        XCTAssertEqual(p.stage, .summarizing(startedAt: nil))
    }

    // MARK: - Warning vs error (Fix 1)

    func testWarningWithoutErrorIsNotAFailure() {
        // A SUCCESSFUL summary with a to-do hiccup: warning set, no error.
        let p = make(
            summarizationWarning: "Summary generated, but creating its to-dos failed.",
            hasSummary: true
        )
        // Stage stays a non-error terminal stage (.done) — NOT .failed.
        XCTAssertEqual(p.stage, .done)
        XCTAssertFalse(p.hasError)
        // And the warning is surfaced as a non-error notice.
        XCTAssertEqual(p.warning, "Summary generated, but creating its to-dos failed.")
    }

    func testErrorStillYieldsFailedAndSuppressesWarning() {
        // A real error takes precedence: .failed stage, and no warning rides along.
        let p = make(
            summarizationError: "model unreachable",
            summarizationWarning: "some caveat",
            hasSummary: false
        )
        XCTAssertEqual(p.stage, .failed(stage: .summarization, message: "model unreachable"))
        XCTAssertTrue(p.hasError)
        XCTAssertNil(p.warning)
    }

    func testNoWarningWhenNoneSet() {
        let p = make(hasSummary: true)
        XCTAssertNil(p.warning)
    }

    // MARK: - Pending vs active summarize (Fix 2)

    func testSummarizePendingIsNotActiveWork() {
        // Auto-summarize armed but nothing started: pending, not running.
        let p = make(meetingStatus: .completed, hasTranscript: true, hasSummary: false, autoSummarize: true)
        XCTAssertTrue(p.isSummarizePending)
        XCTAssertEqual(p.statusText, "Waiting to summarize…")
        // The summarize chip must read pending (no spinner), not active.
        XCTAssertEqual(p.chipState(for: .summarize), .pending)
        XCTAssertEqual(p.chipState(for: .transcribe), .done)
    }

    func testSummarizeActiveIsNotPending() {
        // A genuinely running summary (live + startedAt) is active, not pending.
        let started = Date()
        let p = make(
            isSummarizingThisMeeting: true,
            summarizationPhase: .sending,
            summarizationStartedAt: started,
            hasSummary: false
        )
        XCTAssertFalse(p.isSummarizePending)
        XCTAssertEqual(p.statusText, "Generating summary…")
        XCTAssertEqual(p.chipState(for: .summarize), .active)
    }

    func testDoneWhenNothingPending() {
        let p = make(meetingStatus: .completed, hasTranscript: true, hasSummary: true)
        XCTAssertEqual(p.stage, .done)
        XCTAssertFalse(p.isActive)
        XCTAssertFalse(p.hasError)
    }

    func testIdleLikeWhenNoAutoSummarizeAndNoSummary() {
        // No auto-summarize armed, has transcript but no summary, not processing:
        // there's no active stage and no error → treated as done (card hidden).
        let p = make(meetingStatus: .completed, hasTranscript: true, hasSummary: false, autoSummarize: false)
        XCTAssertEqual(p.stage, .done)
    }

    // MARK: - Summary waiting for another meeting's summary

    func testAWaitingSummaryIsAQuietCancellableSummarizeStage() {
        // Another meeting's run is live: its phase and start time must not leak in.
        let p = make(
            isSummaryWaitingThisMeeting: true,
            summarizationPhase: .retrying(attempt: 2, maxAttempts: 3),
            summarizationStartedAt: Date(),
            hasSummary: false,
            autoSummarize: false
        )
        XCTAssertEqual(p.stage, .summarizing(startedAt: nil))
        XCTAssertTrue(p.isActive, "the card shows")
        XCTAssertTrue(p.isSummarizePending, "no spinner")
        XCTAssertTrue(p.canCancelWaitingSummary)
        XCTAssertEqual(p.statusText, "Waiting for another summary to finish")
        XCTAssertEqual(p.chipState(for: .summarize), .pending)
    }

    func testAWaitingRegenerateShowsEvenWithASummaryAndAnOldError() {
        let p = make(isSummaryWaitingThisMeeting: true, summarizationError: "old", hasSummary: true)
        XCTAssertEqual(p.stage, .summarizing(startedAt: nil))
        XCTAssertEqual(p.statusText, SummaryQueueCopy.waiting)
    }

    func testTheArmedAutoSummaryIsNotCancellable() {
        let p = make(hasTranscript: true, hasSummary: false, autoSummarize: true)
        XCTAssertTrue(p.isSummarizePending)
        XCTAssertFalse(p.canCancelWaitingSummary, "nothing is queued, so there is nothing to cancel")
        XCTAssertEqual(p.statusText, "Waiting to summarize…")
    }

    func testRunningTakesPriorityOverWaiting() {
        let started = Date()
        let p = make(isSummarizingThisMeeting: true, isSummaryWaitingThisMeeting: true, summarizationStartedAt: started)
        XCTAssertEqual(p.stage, .summarizing(startedAt: started))
        XCTAssertFalse(p.canCancelWaitingSummary)
    }

    func testSummaryTabContent() {
        XCTAssertEqual(SummaryTabContent.decide(isSummarizing: true, isWaiting: true, hasSummary: true), .generating)
        XCTAssertEqual(SummaryTabContent.decide(isSummarizing: false, isWaiting: true, hasSummary: true), .waiting)
        XCTAssertEqual(SummaryTabContent.decide(isSummarizing: false, isWaiting: true, hasSummary: false), .waiting)
        XCTAssertEqual(SummaryTabContent.decide(isSummarizing: false, isWaiting: false, hasSummary: true), .summary)
        XCTAssertEqual(SummaryTabContent.decide(isSummarizing: false, isWaiting: false, hasSummary: false), .empty)
    }

    // MARK: - Retrying surfaces

    func testRetryingSurfacesInStatusText() {
        let p = make(
            isSummarizingThisMeeting: true,
            summarizationPhase: .retrying(attempt: 2, maxAttempts: 3),
            summarizationStartedAt: Date()
        )
        XCTAssertNotNil(p.retryAttempt)
        XCTAssertEqual(p.retryAttempt?.attempt, 2)
        XCTAssertEqual(p.retryAttempt?.maxAttempts, 3)
        XCTAssertEqual(p.statusText, "Retrying (2/3)…")
    }

    func testRetryingIgnoredWhenNotSummarizingThisMeeting() {
        let p = make(
            isSummarizingThisMeeting: false,
            summarizationPhase: .retrying(attempt: 2, maxAttempts: 3)
        )
        XCTAssertNil(p.retryAttempt)
    }

    // MARK: - Map-reduce progress

    func testCondensingSurfacesThePartInStatusText() {
        let p = make(
            isSummarizingThisMeeting: true,
            summarizationPhase: .condensing(part: 3, of: 13),
            summarizationStartedAt: Date(),
            summarizationProviderName: "Ollama"
        )
        XCTAssertEqual(p.statusText, "Summarizing part 3 of 13 with Ollama…")
    }

    func testMergingSurfacesTheStepInStatusText() {
        let p = make(
            isSummarizingThisMeeting: true,
            summarizationPhase: .merging(level: 2),
            summarizationStartedAt: Date()
        )
        XCTAssertEqual(p.statusText, "Combining notes (step 2)…")
    }

    func testSendingStillReadsGeneratingSummary() {
        let p = make(
            isSummarizingThisMeeting: true,
            summarizationPhase: .sending,
            summarizationStartedAt: Date()
        )
        XCTAssertEqual(p.statusText, "Generating summary…")
    }

    func testVerifyingPhaseFallsBackToGeneratingSummary() {
        let p = make(
            isSummarizingThisMeeting: true,
            summarizationPhase: .verifying,
            summarizationStartedAt: Date()
        )
        XCTAssertEqual(p.statusText, "Generating summary…")
    }

    func testRepairingSurfacesInStatusText() {
        let p = make(
            isSummarizingThisMeeting: true,
            summarizationPhase: .repairing,
            summarizationStartedAt: Date()
        )
        XCTAssertEqual(p.statusText, "Repairing the structured notes…")
    }

    // MARK: - Chip state

    func testChipStatesDuringTranscription() {
        let p = make(isThisMeetingTranscribing: true, transcriptionProgress: 0.5, meetingStatus: .processing)
        XCTAssertEqual(p.chipState(for: .transcribe), .active)
        XCTAssertEqual(p.chipState(for: .summarize), .pending)
        XCTAssertEqual(p.chipState(for: .export), .pending)
    }

    func testChipStatesDuringSummarization() {
        let p = make(isSummarizingThisMeeting: true, summarizationPhase: .sending, hasSummary: false)
        XCTAssertEqual(p.chipState(for: .transcribe), .done)
        XCTAssertEqual(p.chipState(for: .summarize), .active)
        XCTAssertEqual(p.chipState(for: .export), .pending)
    }

    func testChipStatesOnExportFailure() {
        let failure = AutoExportFailure(meetingID: UUID(), destination: "Obsidian", message: "x")
        let p = make(autoExportFailure: failure)
        XCTAssertEqual(p.chipState(for: .transcribe), .done)
        XCTAssertEqual(p.chipState(for: .summarize), .done)
        XCTAssertEqual(p.chipState(for: .export), .failed)
    }

    func testChipStatesWhenDone() {
        let p = make(hasSummary: true)
        XCTAssertEqual(p.chipState(for: .transcribe), .done)
        XCTAssertEqual(p.chipState(for: .summarize), .done)
        XCTAssertEqual(p.chipState(for: .export), .done)
    }

    // MARK: - Stale .processing recovery (pure)

    func testRecoveryNilWhenNotProcessing() {
        XCTAssertNil(StaleProcessingRecovery.recoveredStatus(
            currentStatus: .completed, hasTranscript: true, hasUserNotes: false, isAnyPipelineActive: false
        ))
    }

    func testRecoveryNilWhenPipelineActive() {
        // A genuinely-running pipeline must not be reset.
        XCTAssertNil(StaleProcessingRecovery.recoveredStatus(
            currentStatus: .processing, hasTranscript: false, hasUserNotes: false, isAnyPipelineActive: true
        ))
    }

    func testRecoveryWithTranscriptBecomesCompleted() {
        XCTAssertEqual(StaleProcessingRecovery.recoveredStatus(
            currentStatus: .processing, hasTranscript: true, hasUserNotes: false, isAnyPipelineActive: false
        ), .completed)
    }

    func testRecoveryNoTranscriptWithNotesBecomesNotesOnly() {
        XCTAssertEqual(StaleProcessingRecovery.recoveredStatus(
            currentStatus: .processing, hasTranscript: false, hasUserNotes: true, isAnyPipelineActive: false
        ), .notesOnly)
    }

    func testRecoveryNoTranscriptNoNotesBecomesCompleted() {
        XCTAssertEqual(StaleProcessingRecovery.recoveredStatus(
            currentStatus: .processing, hasTranscript: false, hasUserNotes: false, isAnyPipelineActive: false
        ), .completed)
    }

    // MARK: - Stale .processing re-queue at launch (pure)

    func testStaleMeetingWithRecordingAndNoTranscriptIsRequeued() {
        XCTAssertTrue(StaleProcessingRequeue.shouldRequeue(
            hasRecordingFile: true, hasTranscript: false, alreadyAttempted: false
        ))
    }

    func testStaleMeetingWithATranscriptGoesThroughRecovery() {
        XCTAssertFalse(StaleProcessingRequeue.shouldRequeue(
            hasRecordingFile: true, hasTranscript: true, alreadyAttempted: false
        ))
    }

    func testStaleMeetingWithoutItsRecordingGoesThroughRecovery() {
        XCTAssertFalse(StaleProcessingRequeue.shouldRequeue(
            hasRecordingFile: false, hasTranscript: false, alreadyAttempted: false
        ))
    }

    func testStaleMeetingAlreadyRequeuedOnceGoesThroughRecovery() {
        // A recording that crashes the app on every attempt must not crash it
        // on every launch too.
        XCTAssertFalse(StaleProcessingRequeue.shouldRequeue(
            hasRecordingFile: true, hasTranscript: false, alreadyAttempted: true
        ))
    }

    func testRequeueAttemptsArePersistedPerMeeting() throws {
        let suiteName = "requeue-attempts-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let attempted = UUID()
        let other = UUID()

        TranscriptionRequeueAttempts(defaults: defaults).markAttempted(attempted)

        let reloaded = TranscriptionRequeueAttempts(defaults: defaults)
        XCTAssertTrue(reloaded.hasAttempted(attempted), "The attempt survives into the next launch")
        XCTAssertFalse(reloaded.hasAttempted(other))
        XCTAssertEqual(
            defaults.stringArray(forKey: "transcriptionRequeueAttemptedMeetingIDs"),
            [attempted.uuidString]
        )
    }

    // MARK: - Stuck recording/paused recovery (pure)

    func testPausedMeetingWithoutSessionBecomesNotesOnly() {
        // The session directory is gone (merged, deleted, never written): there
        // is nothing left to resume, so the meeting must stop offering Resume.
        XCTAssertEqual(
            PausedRecordingRecovery.recoveredStatus(current: .pausedRecording, hasResumableSession: false),
            .notesOnly
        )
    }

    func testPausedMeetingWithSessionIsLeftAlone() {
        // Audio is still on disk — the user's Resume/Stop decision, not ours.
        XCTAssertNil(
            PausedRecordingRecovery.recoveredStatus(current: .pausedRecording, hasResumableSession: true)
        )
    }

    func testStaleRecordingMeetingWithSessionBecomesPaused() {
        // Nothing can be recording at launch, so a `.recording` meeting whose
        // audio survived is really a paused one that never got the chance to say so.
        XCTAssertEqual(
            PausedRecordingRecovery.recoveredStatus(current: .recording, hasResumableSession: true),
            .pausedRecording
        )
    }

    func testStaleRecordingMeetingWithoutSessionBecomesNotesOnly() {
        XCTAssertEqual(
            PausedRecordingRecovery.recoveredStatus(current: .recording, hasResumableSession: false),
            .notesOnly
        )
    }

    func testOtherStatusesAreNeverRecovered() {
        for status: MeetingStatus in [.upcoming, .notesOnly, .processing, .completed] {
            for hasSession in [true, false] {
                XCTAssertNil(
                    PausedRecordingRecovery.recoveredStatus(current: status, hasResumableSession: hasSession),
                    "\(status) must be left alone (session: \(hasSession))"
                )
            }
        }
    }
}
