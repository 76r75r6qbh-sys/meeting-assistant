import AVFoundation
import Foundation
import SwiftData
import WhisperKit

private typealias WhisperPipeline = WhisperKit

/// The pieces of one WhisperKit run that `performTranscription` consumes.
///
/// WhisperKit's own `TranscriptionResult` cannot be named inside this module:
/// Casablanca declares a `TranscriptionResult` of its own, which wins
/// unqualified lookup, and `WhisperKit.TranscriptionResult` resolves against
/// the *class* `WhisperKit` rather than the module. So each decode path maps
/// its results into this and everything downstream works off it.
private struct WhisperRun {
    /// WhisperKit's segments, for the transcript and the timing report.
    let segments: [TranscriptionSegment]
    /// One text per result, cleaned and joined into the transcript.
    let texts: [String]
    let chunkTimings: [TranscriptionTimings]
    /// Seconds spent loading and resampling the audio, when this run loaded the
    /// file itself. `nil` when WhisperKit did it and already timed it.
    let audioLoadingOverride: TimeInterval?
}

/// Transcription segment with timestamp
struct TranscriptSegment: Identifiable, Codable {
    let id: UUID
    let startTime: TimeInterval
    let endTime: TimeInterval
    let text: String
    /// Word timings, when Whisper produced them (`wordTimestampsEnabled`).
    /// `nil` for live segments and when word timestamps are off; speaker
    /// attribution then works per segment.
    let words: [TranscriptWord]?

    init(startTime: TimeInterval, endTime: TimeInterval, text: String, words: [TranscriptWord]? = nil) {
        self.id = UUID()
        self.startTime = startTime
        self.endTime = endTime
        self.text = text
        self.words = words
    }

    var formattedTimestamp: String {
        "[\(TranscriptLineFormat.timestampLabel(seconds: startTime))]"
    }
}

/// Result of a transcription operation
struct TranscriptionResult {
    let segments: [TranscriptSegment]
    let fullText: String
    let duration: TimeInterval

    var formattedTranscript: String {
        segments.map { "\($0.formattedTimestamp) \($0.text)" }.joined(separator: "\n")
    }
}

enum TranscriptionError: LocalizedError {
    case fileNotFound(String)
    /// The meeting has no recording path, or its file is gone. A sentence of
    /// its own: `fileNotFound` renders a path.
    case recordingMissing
    case invalidAudioFormat
    case transcriptionFailed(String)
    case modelNotAvailable(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .fileNotFound(let path):
            return "Audio file not found at \(path)"
        case .recordingMissing:
            return "The recording for this meeting could not be found."
        case .invalidAudioFormat:
            return "The audio file could not be prepared for transcription."
        case .transcriptionFailed(let reason):
            return "Transcription failed: \(reason)"
        case .modelNotAvailable(let model):
            return "Whisper model '\(model)' is not available. It may still be downloading."
        case .cancelled:
            return "Transcription was cancelled."
        }
    }
}

/// Local transcription service backed by WhisperKit.
@MainActor
@Observable
final class TranscriptionService {
    struct WhisperModelOption: Identifiable {
        let id: String
        let name: String
    }

    var isTranscribing = false
    var progress: Double = 0
    var statusMessage = ""
    var currentSegments: [TranscriptSegment] = []

    /// Where the last finished run's time went. Logged as one line when the run
    /// ends; kept so anything that later wants to show or compare runs can.
    private(set) var lastTimingReport: TranscriptionTimingReport?
    /// The decoding options the last run actually used, prompt tokens
    /// included — the benchmark records this instead of re-resolving, which
    /// could not know the prompt-token count.
    private(set) var lastResolvedSummaryLine: String?

    /// The meeting whose post-recording pipeline is running (nil when idle).
    /// Unlike `isTranscribing` this stays set for the whole pipeline — including
    /// the export and the AAC re-encode that run after Whisper is done — so a
    /// re-appearing view can tell "still working" from "not started".
    private(set) var transcribingMeetingID: UUID?

    /// The meeting whose pipeline most recently finished cleanly. Views observe
    /// it to learn that *their* meeting is done, which no longer arrives as a
    /// return from the view's own task.
    private(set) var lastCompletedMeetingID: UUID?

    /// Meetings waiting for the running one to finish, oldest first. WhisperKit
    /// is one instance, so a meeting asked for while another genuinely runs
    /// waits here instead of being refused; each run that ends starts the next.
    private(set) var queuedMeetingIDs: [UUID] = []

    /// What ended each meeting's last background run; absent if it ended
    /// cleanly or was cancelled. The run outlives the view that started it, so
    /// the error has to live here for a view to be able to offer Retry at all —
    /// and per meeting, so one meeting's run never clears or shows another's.
    private var errorsByMeetingID: [UUID: TranscriptionError] = [:]

    /// Supported transcription languages
    static let supportedLanguages: [(id: String, name: String)] = [
        ("en-US", "English (US)"),
        ("en-GB", "English (UK)"),
        ("nl-NL", "Dutch"),
    ]

    static let availableWhisperModels: [WhisperModelOption] = [
        // Approximate one-time download sizes of the CoreML models, so the
        // picker says what a choice costs before the first transcription
        // starts fetching it.
        WhisperModelOption(id: "openai_whisper-tiny", name: "Tiny (~75 MB)"),
        WhisperModelOption(id: "openai_whisper-base", name: "Base (~150 MB)"),
        WhisperModelOption(id: "openai_whisper-small", name: "Small (~500 MB)"),
        WhisperModelOption(id: "openai_whisper-medium", name: "Medium (~1.5 GB)"),
        WhisperModelOption(id: "openai_whisper-large-v3", name: "Large v3 (~3 GB)"),
        // Same encoder as large-v3 with a 4-layer distilled decoder; the
        // 2024-09-30 build is the one WhisperKit `d447d308` lists as supported.
        WhisperModelOption(id: "openai_whisper-large-v3-v20240930_turbo", name: "Large v3 Turbo (~1.6 GB)"),
    ]

    private var transcriptionTask: Task<TranscriptionResult, Error>?
    /// The service-owned task running `transcribeInBackground`. Deliberately not
    /// tied to any view's lifecycle: navigating away used to cancel the view's
    /// `.task`, which threw out of `transcribe` while the inner unstructured task
    /// kept decoding — and coming back started a SECOND transcription on the same
    /// WhisperKit instance.
    private var backgroundTask: Task<Void, Never>?
    /// What a queued meeting needs to start once its turn comes, by meeting id.
    private var queuedRequests: [UUID: QueuedRequest] = [:]
    /// Monotonic id for the run in `backgroundTask`. A cancelled run can still be
    /// unwinding after its replacement has started; the id is how the unwinding
    /// one knows the state it is about to clear is no longer its own.
    private var currentRunID = 0
    /// The last checkpoint we actually know is true (loading floor, a real VAD
    /// segment-discovery update, or completion) — the baseline `progressTicker`
    /// creeps above, so the trickle can never outrun real work by more than
    /// `trickleBudget`.
    private var lastCheckpoint: Double = 0
    private var progressTicker: Task<Void, Never>?
    private static let trickleBudget = 0.04
    private static let trickleCeiling = 0.95
    private static let trickleEasing = 0.25
    /// Accumulates the live transcript across the concurrently decoding chunks.
    /// Reset at the start of every run.
    private var liveSegmentMerger = TranscriptSegmentMerger()
    /// The loaded pipeline and the model *plus* compute units it was built with,
    /// so changing a compute setting reloads instead of reusing a pipeline that
    /// is still on the old units.
    private var pipelineCache = WhisperPipelineCache<WhisperPipeline>()

    /// Transcription is long and unattended: the Mac idle-slept for 37 minutes
    /// in the middle of one. An assertion keeps it awake until the run ends,
    /// however it ends.
    private let sleepPreventer: SleepPreventing
    private static let sleepPreventionReason = "Casablanca is transcribing a meeting"
    /// One assertion for the whole run, reference-counted because two nested
    /// holders take it: `transcribeInBackground` wraps the ENTIRE run (the
    /// post-transcription pipeline's AAC re-encode and export are minutes of
    /// unattended CPU on a long meeting, and used to run unprotected), and
    /// `transcribe()` holds one for its own duration too, because the benchmark
    /// harness calls it directly. Nesting must neither stack a second assertion
    /// nor let the inner release end the outer one's protection.
    private var sleepAssertion: SleepPreventionToken?
    private var sleepAssertionHolders = 0

    /// How the post-transcription pipeline asks for a completed meeting's
    /// automatic summary. Set by `AppModel` to `SummarizationService`, which
    /// it creates alongside this service; nothing by default.
    @ObservationIgnored var automaticSummaryRequester: PostTranscriptionPipeline.SummaryRequester = { _, _ in }

    /// Told a meeting's run was admitted: synchronously, before its decode
    /// begins (a queued meeting only when its turn comes). The launch re-queue
    /// marks its one attempt here, so a recording that takes the app down is
    /// marked first and one that never got its turn is not.
    @ObservationIgnored var runStarted: @MainActor (UUID) -> Void = { _ in }

    /// Told a meeting's run finished cleanly, pipeline included.
    @ObservationIgnored var runSucceeded: @MainActor (UUID) -> Void = { _ in }

    /// Keeping the model resident between meetings is a convenience; the system
    /// needing that RAM outranks it, so pressure hands it straight back.
    private let memoryPressureMonitor: MemoryPressureMonitoring

    /// Knows which meetings are soft-deleted (`MeetingExportCoalescer.isLive`),
    /// the same check the summary queue applies at dequeue.
    private let exportCoalescer: MeetingExportCoalescer

    init(
        sleepPreventer: SleepPreventing = ProcessInfoSleepPreventer(),
        memoryPressureMonitor: MemoryPressureMonitoring = DispatchMemoryPressureMonitor(),
        exportCoalescer: MeetingExportCoalescer = .shared
    ) {
        self.sleepPreventer = sleepPreventer
        self.memoryPressureMonitor = memoryPressureMonitor
        self.exportCoalescer = exportCoalescer
        memoryPressureMonitor.start { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleMemoryPressure()
            }
        }
    }

    /// Transcribe `meeting`'s recording and run the whole post-recording
    /// pipeline in a service-owned task that is NOT tied to any view's
    /// lifecycle, so navigating away no longer cancels it — nor leaves a
    /// detached transcription running that a returning view would duplicate.
    ///
    /// Three ways a call can land while something is already in flight:
    /// - the same meeting, genuinely running ⇒ ignored, because the caller's
    ///   view is already showing that run;
    /// - anything, while a cancelled run is only *unwinding* ⇒ the new run waits
    ///   for the predecessor and then starts, so Retry-straight-after-Cancel
    ///   works (one WhisperKit instance, so the two must not overlap);
    /// - a DIFFERENT meeting while one genuinely runs ⇒ queued (once; a repeat
    ///   request for a queued meeting is ignored). Callers flip the meeting to
    ///   `.processing` before calling (NotesEditorView after Stop, ContentView's
    ///   "Transcribe"), and the run that is going starts it when it ends.
    func transcribeInBackground(
        meeting: Meeting,
        modelContext: ModelContext,
        terminologyService: TerminologyService,
        exportReporter: ExportStatusCenter?
    ) {
        // A cancelled predecessor is not competing for the model, it is leaving;
        // the new run below waits it out rather than being queued.
        let windingDownPredecessor = isWindingDown ? backgroundTask : nil
        let isAnotherRunGoing = transcribingMeetingID != nil && windingDownPredecessor == nil

        if isAnotherRunGoing {
            if transcribingMeetingID == meeting.id {
                Log.transcription.notice("second run ignored: this meeting is already transcribing")
                return
            }
            if isQueued(meeting.id) {
                Log.transcription.notice("second request ignored: this meeting is already queued")
                return
            }
        }

        guard let recordingPath = meeting.recordingFileURL else {
            errorsByMeetingID[meeting.id] = .recordingMissing
            return
        }

        if isAnotherRunGoing {
            // Superseded by this request: a stale alert must not sit on top of
            // the waiting state.
            errorsByMeetingID[meeting.id] = nil
            queuedMeetingIDs.append(meeting.id)
            queuedRequests[meeting.id] = QueuedRequest(
                modelContext: modelContext,
                terminologyService: terminologyService,
                exportReporter: exportReporter
            )
            Log.transcription.notice(
                "queued for transcription behind the running meeting; \(self.queuedMeetingIDs.count, privacy: .public) waiting"
            )
            return
        }

        let fileURL = URL(fileURLWithPath: recordingPath)
        // Only reachable for a queued meeting while a cancelled run winds down:
        // it starts now, so it must not start a second time from the queue.
        removeFromQueue(meeting.id)

        // Marked busy synchronously so a near-simultaneous re-trigger (a view
        // re-appearing) hits the guard above before the task even starts.
        transcribingMeetingID = meeting.id
        errorsByMeetingID[meeting.id] = nil
        // Views show these as soon as the service names their meeting, which
        // is now, not when this run's decode resets them in `transcribe()`.
        currentSegments = []
        progress = 0
        statusMessage = ""
        runStarted(meeting.id)
        // Cleared so a re-transcription of the SAME meeting is still a change an
        // observer can see when it finishes — and ONLY then: a queued meeting
        // starts in the same main-actor turn its predecessor completes in, and
        // clearing it here would hide that completion from the observers.
        if lastCompletedMeetingID == meeting.id {
            lastCompletedMeetingID = nil
        }
        meeting.status = .processing
        try? modelContext.save()

        let pipeline = makePipeline(terminologyService: terminologyService, exportReporter: exportReporter)
        let localeIdentifier = meeting.transcriptionLanguage
        let meetingID = meeting.id
        // Identifies THIS run, so a predecessor unwinding after this one started
        // cannot clear the state belonging to this one.
        currentRunID += 1
        let runID = currentRunID

        backgroundTask = Task { @MainActor in
            // Around the WHOLE run, not just the decode: the pipeline's export
            // and AAC re-encode are the tail end of a job the user walked away
            // from, and an idle sleep in the middle of them froze a run for 37
            // minutes.
            self.beginSleepPrevention()
            defer {
                self.endSleepPrevention()
                // Only the CURRENT run drains the queue: a cancelled run unwinding
                // after its replacement started leaves that to the replacement.
                if self.currentRunID == runID {
                    self.transcribingMeetingID = nil
                    self.startNextQueuedMeeting()
                }
            }
            if let windingDownPredecessor {
                await windingDownPredecessor.value
            }
            do {
                let result = try await self.runTranscription(
                    fileURL: fileURL,
                    localeIdentifier: localeIdentifier
                )
                try Task.checkCancellation()
                await pipeline.run(
                    meeting: meeting,
                    result: result,
                    recordingURL: fileURL,
                    modelContext: modelContext
                )
                self.lastCompletedMeetingID = meetingID
                self.runSucceeded(meetingID)
            } catch {
                // Cancellation is user intent, not a failure — never surface it.
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                self.errorsByMeetingID[meetingID] = (error as? TranscriptionError)
                    ?? .transcriptionFailed(error.localizedDescription)
            }
        }
    }

    /// True while the run in `backgroundTask` has been cancelled and is only
    /// finishing its unwind — it is on its way out, not competing.
    private var isWindingDown: Bool {
        transcribingMeetingID != nil && backgroundTask?.isCancelled == true
    }

    /// The pipeline `transcribeInBackground` runs. A DEBUG seam so the tests can
    /// substitute fakes: the live one writes into Application Support, exports to
    /// the user's real vault and can call an LLM, none of which belongs in a test.
    private func makePipeline(
        terminologyService: TerminologyService,
        exportReporter: ExportStatusCenter?
    ) -> PostTranscriptionPipeline {
#if DEBUG
        if let pipelineOverrideForTesting {
            return pipelineOverrideForTesting
        }
#endif
        return PostTranscriptionPipeline.live(
            terminologyService: terminologyService,
            exportReporter: exportReporter,
            speakerStatus: { [weak self] message in self?.statusMessage = message },
            requestSummary: automaticSummaryRequester
        )
    }

    /// What a queued meeting was asked with, kept until its turn comes.
    private struct QueuedRequest {
        let modelContext: ModelContext
        let terminologyService: TerminologyService
        let exportReporter: ExportStatusCenter?
    }

    func isQueued(_ meetingID: UUID) -> Bool {
        queuedMeetingIDs.contains(meetingID)
    }

    /// A run from its admission to the end of its pipeline (export and AAC
    /// re-encode included, which `isTranscribing` does not cover), or a
    /// meeting waiting for its turn. What an update must not quit under.
    var hasWorkInFlight: Bool {
        transcribingMeetingID != nil || !queuedMeetingIDs.isEmpty
    }

    private func removeFromQueue(_ meetingID: UUID) {
        queuedMeetingIDs.removeAll { $0 == meetingID }
        queuedRequests[meetingID] = nil
    }

    /// Starts the oldest queued meeting that can still run. Time passes in the
    /// queue, so each one is checked again first; one that can no longer run is
    /// dropped and the next one is tried.
    private func startNextQueuedMeeting() {
        while let meetingID = queuedMeetingIDs.first {
            let request = queuedRequests[meetingID]
            removeFromQueue(meetingID)
            guard let request else { continue }

            // A meeting deleted or soft-deleted (undo still open) while it
            // waited counts as gone, as in the summary queue.
            let meeting = Self.fetchMeeting(id: meetingID, in: request.modelContext)
                .flatMap { exportCoalescer.isLive($0) ? $0 : nil }
            let recordingFileExists = meeting?.recordingFileURL
                .map { FileManager.default.fileExists(atPath: $0) } ?? false
            let verdict = QueuedTranscriptionCheck.verdict(
                meetingExists: meeting != nil,
                status: meeting?.status,
                recordingFileExists: recordingFileExists
            )
            guard case .start = verdict, let meeting else {
                if case .drop(let reason) = verdict {
                    Log.transcription.notice(
                        "dropped a queued transcription: \(reason.rawValue, privacy: .public)"
                    )
                    if reason == .recordingMissing {
                        // Still `.processing`: its open view shows this with
                        // Retry/Skip instead of waiting for a run that never comes.
                        errorsByMeetingID[meetingID] = .recordingMissing
                    }
                }
                continue
            }
            Log.transcription.notice("starting the next queued transcription")
            transcribeInBackground(
                meeting: meeting,
                modelContext: request.modelContext,
                terminologyService: request.terminologyService,
                exportReporter: request.exportReporter
            )
            return
        }
    }

    private static func fetchMeeting(id: UUID, in modelContext: ModelContext) -> Meeting? {
        let descriptor = FetchDescriptor<Meeting>(predicate: #Predicate { $0.id == id })
        do {
            return try modelContext.fetch(descriptor).first
        } catch {
            Log.transcription.error("fetching a queued meeting failed: \(error.localizedDescription)")
            return nil
        }
    }

    /// The error `meetingID`'s last background run ended with, if any.
    func error(for meetingID: UUID) -> TranscriptionError? {
        errorsByMeetingID[meetingID]
    }

    /// Dismisses the error a failed background run left on `meetingID`, so its
    /// view's alert can be closed (and the run retried).
    func clearError(for meetingID: UUID) {
        errorsByMeetingID[meetingID] = nil
    }

    /// The transcription step of `transcribeInBackground`, isolated so the tests
    /// can replace it — a real `WhisperKit` needs a downloaded model.
    private func runTranscription(fileURL: URL, localeIdentifier: String) async throws -> TranscriptionResult {
#if DEBUG
        if let transcribeOverrideForTesting {
            return try await transcribeOverrideForTesting(fileURL, localeIdentifier)
        }
#endif
        return try await transcribe(fileURL: fileURL, localeIdentifier: localeIdentifier)
    }

    /// Transcribe an audio file at the given URL
    func transcribe(fileURL: URL, localeIdentifier: String = "en-US") async throws -> TranscriptionResult {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw TranscriptionError.fileNotFound(fileURL.path)
        }

        beginSleepPrevention()

        isTranscribing = true
        progress = 0
        lastCheckpoint = 0
        statusMessage = "Preparing audio file..."
        currentSegments = []
        startProgressTicker()

        defer {
            isTranscribing = false
            stopProgressTicker()
            endSleepPrevention()
        }

        let locale = localeIdentifier
        let task = Task<TranscriptionResult, Error> {
            try await performTranscription(fileURL: fileURL, localeIdentifier: locale)
        }
        transcriptionTask = task

        let result = try await task.value
        applyRetentionPolicy()
        return result
    }

    /// Takes the idle-sleep assertion, or joins the one already held.
    private func beginSleepPrevention() {
        sleepAssertionHolders += 1
        guard sleepAssertion == nil else { return }
        sleepAssertion = sleepPreventer.begin(reason: Self.sleepPreventionReason)
        Log.transcription.notice(
            "Holding an idle-sleep assertion: \(Self.sleepPreventionReason, privacy: .public)"
        )
    }

    /// Releases it once the LAST holder is done, so a nested `transcribe()`
    /// finishing does not leave the rest of a background run unprotected.
    private func endSleepPrevention() {
        guard sleepAssertionHolders > 0 else { return }
        sleepAssertionHolders -= 1
        guard sleepAssertionHolders == 0, let sleepAssertion else { return }
        self.sleepAssertion = nil
        sleepAssertion.end()
        Log.transcription.notice(
            "Released the idle-sleep assertion: \(Self.sleepPreventionReason, privacy: .public)"
        )
    }

    /// Releases the cached Whisper model so its memory returns to the OS.
    /// The next transcription reloads it on demand.
    ///
    /// The key goes with the pipeline: a surviving key would make the next load
    /// hand back a pipeline that is no longer there.
    func unloadModel() {
        pipelineCache.clear()
    }

    /// Frees or keeps the just-used model according to what the configured
    /// summarizer needs, and says which it did — this is the difference between
    /// a warm second meeting and re-paying model load plus prewarm.
    private func applyRetentionPolicy() {
        let provider = AppPreferences.llmProvider()
        guard WhisperModelRetentionPolicy.shouldUnloadAfterTranscription(provider: provider) else {
            Log.transcription.notice(
                "keeping the Whisper model loaded: \(provider.rawValue, privacy: .public) needs no local model memory"
            )
            return
        }
        unloadModel()
        Log.transcription.notice(
            "unloaded the Whisper model: \(provider.rawValue, privacy: .public) summarizes locally and needs the memory"
        )
    }

    /// The system is short on memory. A model kept warm for the next meeting is
    /// expendable; one a run is currently decoding with is not — pulling it out
    /// mid-transcription would fail that run.
    func handleMemoryPressure() {
        guard !pipelineCache.isEmpty else { return }
        guard !isTranscribing else {
            Log.transcription.notice(
                "memory pressure while transcribing: keeping the Whisper model until the run ends"
            )
            return
        }
        unloadModel()
        Log.transcription.notice("memory pressure: unloaded the idle Whisper model")
    }

    func cancel() {
        // Both, in this order: the background task owns the pipeline, the inner
        // task owns the decode. Cancelling only the outer one would leave the
        // decode running detached — the bug this whole seam exists to fix.
        backgroundTask?.cancel()
        transcriptionTask?.cancel()
        transcriptionTask = nil
        isTranscribing = false
        statusMessage = "Cancelled"
        Log.transcription.notice("transcription cancelled")
    }

    /// Cancels `meetingID`'s transcription only: a queued meeting leaves the
    /// queue and the running one carries on; the running meeting is cancelled
    /// as `cancel()` does, and the next queued meeting then starts.
    func cancel(meetingID: UUID) {
        if isQueued(meetingID) {
            removeFromQueue(meetingID)
            Log.transcription.notice("queued transcription cancelled")
            return
        }
        guard transcribingMeetingID == meetingID else { return }
        cancel()
    }

    // MARK: - Test Seams

#if DEBUG
    /// A `WhisperKit` cannot be built without loading a real model, so tests
    /// drive the service's teardown paths through a key-only cache; that the
    /// pipeline goes with the key is proven against `WhisperPipelineCache`.
    var cachedPipelineKeyForTesting: WhisperPipelineKey? { pipelineCache.key }
    var cacheIsEmptyForTesting: Bool { pipelineCache.isEmpty }

    func primeCachedPipelineKeyForTesting(_ key: WhisperPipelineKey) {
        pipelineCache.key = key
    }

    /// Replaces the WhisperKit run inside `transcribeInBackground`, so the tests
    /// can exercise the ownership behaviour around it (no-op re-trigger, cancel,
    /// the pipeline) without a downloaded model.
    var transcribeOverrideForTesting: (@MainActor (URL, String) async throws -> TranscriptionResult)?

    /// Replaces the post-transcription pipeline in `transcribeInBackground`, so
    /// no test ever runs the live one — it reads `UserDefaults.standard`, writes
    /// into the real Application Support, exports into the user's real vault and
    /// can make a billed LLM call.
    var pipelineOverrideForTesting: PostTranscriptionPipeline?

    /// Lets a test await the service-owned background run — and every queued
    /// run it starts in turn — instead of polling.
    func waitForBackgroundWorkForTesting() async {
        while let task = backgroundTask {
            let runID = currentRunID
            await task.value
            if currentRunID == runID { return }
        }
    }
#endif

    // MARK: - Whisper Implementation

    private func performTranscription(fileURL: URL, localeIdentifier: String) async throws -> TranscriptionResult {
        let asset = AVURLAsset(url: fileURL)
        let duration: TimeInterval
        if #available(macOS 15, *) {
            duration = try await asset.load(.duration).seconds
        } else {
            duration = asset.duration.seconds
        }

        guard duration > 0 else {
            throw TranscriptionError.invalidAudioFormat
        }

        await updateStatus("Preparing local Whisper model...", progress: 0.05)

        let baseResolved = TranscriptionOptionsBuilder.resolve(
            language: Self.whisperLanguageCode(for: localeIdentifier)
        )

        let modelLoadStart = ContinuousClock.now
        let whisperKit = try await loadWhisperKit(compute: baseResolved.compute)
        let modelLoadWall = ContinuousClock.now - modelLoadStart

        // Terminology as Whisper prompt tokens. Needs the loaded tokenizer, so
        // it is attached after the load; the pipeline cache key does not
        // depend on it. `promptTerms` holds only the terms that fit in the
        // prompt actually sent (empty when none was), so the echo filter only
        // runs on prompted output and only matches what Whisper was shown.
        var resolved = baseResolved
        var promptTerms: [String] = []
        if baseResolved.promptTermsEnabled {
            let terms = WhisperPromptBuilder.terms(
                enabled: UserDefaults.standard.bool(forKey: AppPreferenceKey.terminologyCorrectionEnabled),
                raw: UserDefaults.standard.string(forKey: AppPreferenceKey.terminologyList) ?? ""
            )
            if !terms.isEmpty {
                let prompt = WhisperPromptBuilder.prompt(
                    for: terms,
                    encode: { whisperKit.tokenizer?.encode(text: $0) ?? [] },
                    specialTokenBegin: whisperKit.tokenizer?.specialTokens.specialTokenBegin ?? Int.max,
                    limit: baseResolved.promptTokenLimit
                )
                resolved = baseResolved.withPromptTokens(prompt.tokens)
                promptTerms = prompt.terms
            }
        }
        let echoTerms = promptTerms
        lastResolvedSummaryLine = resolved.summaryLine

        // With `chunking=none` WhisperKit seeks through the whole file, so
        // `SegmentSeeker` reports times that are already absolute.
        let liveTimesAreAbsolute = resolved.decoding.chunkingStrategy == ChunkingStrategy.none

        liveSegmentMerger = TranscriptSegmentMerger()
        whisperKit.segmentDiscoveryCallback = { [weak self] segments in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // WhisperKit reports one 30 s decode window at a time and offsets
                // `seek` by the VAD chunk's start, so the first segment's seek
                // identifies this window across the chunks decoding concurrently.
                // No segments means no window to attribute the report to.
                guard let chunkKey = segments.first?.seek else { return }
                // The report's `start`/`end` are relative to its own window, so
                // shift the whole window onto the absolute clock — otherwise the
                // live list restarts at [00:00] for every chunk.
                let reportMinStart = segments.map { TimeInterval($0.start) }.min() ?? 0
                let mappedSegments = segments
                    .compactMap { segment -> TranscriptSegment? in
                        let times = TranscriptSegmentMerger.absoluteLiveTimes(
                            seek: chunkKey,
                            start: TimeInterval(segment.start),
                            end: TimeInterval(segment.end),
                            reportMinStart: reportMinStart,
                            timesAreAbsolute: liveTimesAreAbsolute
                        )
                        return Self.makeTranscriptSegment(
                            startTime: times.startTime,
                            endTime: times.endTime,
                            rawText: segment.text,
                            echoTerms: echoTerms
                        )
                    }
                self.liveSegmentMerger.merge(chunkSegments: mappedSegments, chunkKey: chunkKey)
                let mergedSegments = self.liveSegmentMerger.orderedSegments
                self.currentSegments = mergedSegments

                let lastTimestamp = mergedSegments.map(\.endTime).max() ?? 0
                let progressValue = min(0.1 + (lastTimestamp / max(duration, 1)) * 0.85, 0.95)
                let clampedProgress = max(progressValue, self.lastCheckpoint)
                self.lastCheckpoint = clampedProgress
                self.progress = clampedProgress
                self.statusMessage = "Transcribing with local Whisper..."
            }
        }

        let transcribeStart = ContinuousClock.now
        let run = try await Self.runWhisper(whisperKit, fileURL: fileURL, resolved: resolved)
        let transcribeWall = ContinuousClock.now - transcribeStart

        try Task.checkCancellation()

        // Prompt echoes are dropped inside `makeTranscriptSegment`, on the
        // same cleaned text as the live list and `fullText` below.
        let segments = run.segments
            .compactMap { segment in
                // Word timings are already on the absolute clock: WhisperKit's
                // `updateSeekOffsetsForResults` shifts `segment.words` by the
                // same seek time as the segment, on both chunked paths.
                Self.makeTranscriptSegment(
                    startTime: TimeInterval(segment.start),
                    endTime: TimeInterval(segment.end),
                    rawText: segment.text,
                    words: Self.makeTranscriptWords(segment.words),
                    echoTerms: echoTerms
                )
            }
        currentSegments = segments
        await updateStatus("Transcription complete", progress: 1.0)

        let fullText = run.texts
            .map(Self.cleanWhisperText)
            .filter { !$0.isEmpty && !WhisperPromptBuilder.isPromptEcho($0, terms: echoTerms) }
            .joined(separator: "\n\n")

        let report = TranscriptionTimingReport(
            audioSeconds: duration,
            modelLoadWall: modelLoadWall,
            transcribeWall: transcribeWall,
            pipelineTimings: whisperKit.currentTimings,
            chunkTimings: run.chunkTimings,
            segments: run.segments,
            audioLoadingOverride: run.audioLoadingOverride
        )
        lastTimingReport = report
        Log.transcription.notice("transcription finished \(report.summaryLine, privacy: .public)")
        Log.transcription.notice("config \(resolved.summaryLine, privacy: .public)")

        return TranscriptionResult(segments: segments, fullText: fullText, duration: duration)
    }

    /// Decodes the recording, either in one WhisperKit call or — when the
    /// silent-chunk filter is on — chunk by chunk with the silence removed.
    ///
    /// `nonisolated static`: it touches none of the service's observable state,
    /// only its arguments, and decoding has no business hopping onto the main
    /// actor — the live-segment callback already hops there by itself.
    private nonisolated static func runWhisper(
        _ whisperKit: WhisperPipeline,
        fileURL: URL,
        resolved: TranscriptionOptionsBuilder.Resolved
    ) async throws -> WhisperRun {
        let keepGoing: TranscriptionCallback = { _ in Task.isCancelled ? false : true }

        // The filter drops chunks, so it needs something to have made them:
        // with `chunking=none` WhisperKit seeks through the file itself and
        // there is nothing to partition.
        guard resolved.dropSilentChunks, resolved.decoding.chunkingStrategy == .vad else {
            if resolved.dropSilentChunks {
                // Say so rather than no-op silently: a benchmark run that set
                // both keys would otherwise be filed as a filter measurement.
                Log.transcription.notice(
                    "whisperDropSilentChunks needs chunking=vad; ignoring it for this run"
                )
            }
            let results = try await whisperKit.transcribe(
                audioPath: fileURL.path,
                decodeOptions: resolved.decoding,
                callback: keepGoing
            )
            return WhisperRun(
                segments: results.flatMap(\.segments),
                texts: results.map(\.text),
                chunkTimings: results.map(\.timings),
                audioLoadingOverride: nil
            )
        }

        // This is WhisperKit's own `.vad` branch (`transcribe(audioArray:)`)
        // with the filter spliced between chunking and decoding: load, chunk,
        // drop the chunks that hold no speech, decode what is left, then put
        // the survivors back on the meeting's clock.
        //
        // WhisperKit only records `currentTimings.audioLoading` inside
        // `transcribe(audioPath:)`, which this path does not call, so the
        // report would otherwise say `audioLoad=0s`.
        let audioLoadStart = ContinuousClock.now
        let audioArray = try AudioProcessor.loadAudioAsFloatArray(
            fromPath: fileURL.path,
            channelMode: whisperKit.audioInputConfig.channelMode
        )
        let audioLoadWall = ContinuousClock.now - audioLoadStart
        // One VAD instance for both jobs: the chunker splits on the silences it
        // finds, and the filter then judges the chunks by the same threshold.
        let vad = EnergyVAD(energyThreshold: resolved.silentChunkEnergyThreshold)
        let chunker = VADAudioChunker(vad: vad)
        let chunks = try await chunker.chunkAll(
            audioArray: audioArray,
            // 480_000 samples — one 30 s decode window at 16 kHz.
            maxChunkLength: whisperKit.featureExtractor.windowSamples ?? Constants.defaultWindowSamples,
            decodeOptions: resolved.decoding
        )
        let outcome = SilentChunkFilter.partition(chunks, vad: vad)
        let dropped = String(
            format: "dropped=%d chunks / %.1f s of %d chunks",
            outcome.droppedCount,
            outcome.droppedSeconds,
            chunks.count
        )
        Log.transcription.notice("silent-chunk filter \(dropped, privacy: .public)")
        if outcome.kept.isEmpty, !chunks.isEmpty {
            // Nothing left to decode, so the transcript comes back empty. Say
            // so here rather than leaving an empty transcript unexplained.
            Log.transcription.notice(
                "silent-chunk filter: all \(chunks.count, privacy: .public) chunks silent; transcript will be empty"
            )
        }

        // Every kept chunk is at most one window, so it decodes in a single
        // pass: no second round of chunking, and `chunkAll` has already applied
        // the seek clips, so leaving them in would clip each chunk again.
        var chunkOptions = resolved.decoding
        chunkOptions.chunkingStrategy = ChunkingStrategy.none
        chunkOptions.clipTimestamps = []

        let chunkedResults = await whisperKit.transcribeWithOptions(
            audioArrays: outcome.kept.map(\.audioSamples),
            decodeOptionsArray: Array(repeating: chunkOptions, count: outcome.kept.count),
            seekOffsets: outcome.kept.map(\.seekOffsetIndex),
            callback: keepGoing
        )
        let results = chunker.updateSeekOffsetsForResults(
            chunkedResults: chunkedResults,
            audioChunks: outcome.kept
        )
        return WhisperRun(
            segments: results.flatMap(\.segments),
            texts: results.map(\.text),
            chunkTimings: results.map(\.timings),
            audioLoadingOverride: audioLoadWall.timeInterval
        )
    }

    private func loadWhisperKit(compute: ModelComputeOptions) async throws -> WhisperPipeline {
        let selectedModel = UserDefaults.standard.string(forKey: AppPreferenceKey.whisperModel)
            ?? AppPreferenceValue.defaultWhisperModel
        let pipelineKey = WhisperPipelineKey(model: selectedModel, compute: compute)

        if let cached = pipelineCache.pipeline(matching: pipelineKey) {
            return cached
        }

        // A model or compute change means the cached pipeline is unusable — and
        // since it is now kept resident between meetings, building the
        // replacement first would hold both models at once (two large-v3
        // pipelines is several GB). Release it before paying for the new one.
        if let staleKey = pipelineCache.key {
            Log.transcription.notice(
                "Unloading cached Whisper pipeline \(staleKey.summary, privacy: .public) before loading \(pipelineKey.summary, privacy: .public)"
            )
            unloadModel()
        }

        do {
            let pipeline = try await WhisperPipeline(
                WhisperKitConfig(
                    model: selectedModel,
                    downloadBase: try Self.whisperDownloadBaseURL(),
                    computeOptions: compute,
                    verbose: false,
                    logLevel: .none,
                    // Runs a warm-up inference during model load (compiling/caching
                    // the CoreML graph) instead of letting that cost land on the
                    // FIRST real transcription chunk — previously that made the
                    // progress bar look frozen partway through transcribing
                    // (e.g. stuck at ~12%) when it was actually still compiling.
                    prewarm: true,
                    load: true,
                    download: true
                )
            )
            pipeline.modelStateCallback = { [weak self] _, newState in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch newState {
                    case .downloading:
                        self.statusMessage = "Downloading local Whisper model..."
                    case .downloaded:
                        self.statusMessage = "Local Whisper model downloaded. Loading..."
                    case .loading, .prewarming:
                        self.statusMessage = "Loading local Whisper model..."
                    case .loaded, .prewarmed:
                        if self.statusMessage.isEmpty || self.progress < 0.1 {
                            self.statusMessage = "Local Whisper model ready."
                        }
                    default:
                        break
                    }
                }
            }
            self.pipelineCache.store(pipeline: pipeline, key: pipelineKey)
            return pipeline
        } catch {
            throw TranscriptionError.modelNotAvailable(error.localizedDescription)
        }
    }

    private func updateStatus(_ message: String, progress: Double) async {
        self.statusMessage = message
        self.progress = progress
        self.lastCheckpoint = progress
    }

    /// Starts a lightweight periodic nudge so the bar visibly creeps during the
    /// long, checkpoint-free waits (model loading, a slow single VAD chunk)
    /// instead of sitting dead-still. Cancelled in `transcribe()`'s `defer`.
    private func startProgressTicker() {
        progressTicker?.cancel()
        progressTicker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 400_000_000)
                guard !Task.isCancelled else { return }
                await self?.trickleProgress()
            }
        }
    }

    private func stopProgressTicker() {
        progressTicker?.cancel()
        progressTicker = nil
    }

    private func trickleProgress() {
        guard progress > 0 else { return }
        progress = ProgressTrickle.next(
            current: progress,
            checkpoint: lastCheckpoint,
            budget: Self.trickleBudget,
            ceiling: Self.trickleCeiling,
            easing: Self.trickleEasing
        )
    }

    private static func whisperLanguageCode(for localeIdentifier: String) -> String {
        let locale = Locale(identifier: localeIdentifier)
        if #available(macOS 14, *) {
            if let languageCode = locale.language.languageCode?.identifier {
                return languageCode
            }
        }
        return localeIdentifier.split(separator: "-").first.map(String.init) ?? "en"
    }

    /// See `WhisperTextCleaner.clean`; shared with SpeakerAttribution.
    private static func cleanWhisperText(_ text: String) -> String {
        WhisperTextCleaner.clean(text)
    }

    /// Live segments pass no words: the live list never attributes speakers.
    ///
    /// `echoTerms` are the terms of the Whisper prompt actually sent (empty
    /// without one). Whisper's prompt hallucination — emitting the prompt on a
    /// window with no speech — is not speech, so such a segment is dropped.
    /// The check runs on the cleaned text, the same text `fullText` checks.
    private static func makeTranscriptSegment(
        startTime: TimeInterval,
        endTime: TimeInterval,
        rawText: String,
        words: [TranscriptWord]? = nil,
        echoTerms: [String] = []
    ) -> TranscriptSegment? {
        let cleanedText = cleanWhisperText(rawText)
        guard !cleanedText.isEmpty,
              !WhisperPromptBuilder.isPromptEcho(cleanedText, terms: echoTerms)
        else {
            return nil
        }

        return TranscriptSegment(
            startTime: startTime,
            endTime: endTime,
            text: cleanedText,
            words: words
        )
    }

    /// Maps WhisperKit word timings onto `TranscriptWord`.
    ///
    /// Whisper's leading space stays in `text` on purpose: SpeakerAttribution
    /// rebuilds run text by joining words with no separator, so the space is
    /// the word boundary. Control tokens (`<|nl|>`, `<|0.00|>`) are stripped
    /// in place, and words left empty or whitespace-only are dropped — they
    /// carry no speech and would only skew attribution. `nil` for `nil` input
    /// or when nothing survives, so a segment without usable words falls back
    /// to per-segment attribution.
    nonisolated static func makeTranscriptWords(_ timings: [WordTiming]?) -> [TranscriptWord]? {
        guard let timings else { return nil }
        let words = timings.compactMap { timing -> TranscriptWord? in
            let text = WhisperTextCleaner.removingControlTokens(timing.word)
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return TranscriptWord(start: Double(timing.start), end: Double(timing.end), text: text)
        }
        return words.isEmpty ? nil : words
    }

    private static func whisperDownloadBaseURL() throws -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let modelsDirectory = appSupport.appendingPathComponent("Casablanca/Models", isDirectory: true)
        try FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
        return modelsDirectory
    }

    // MARK: - Transcription File Storage

    /// Save transcript to a local file in Application Support
    static func saveTranscriptLocally(meeting: Meeting, result: TranscriptionResult) throws -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let transcriptsDir = appSupport.appendingPathComponent("Casablanca/Transcriptions", isDirectory: true)

        try FileManager.default.createDirectory(at: transcriptsDir, withIntermediateDirectories: true)

        let fileName = "\(meeting.obsidianFileName).txt"
        let fileURL = transcriptsDir.appendingPathComponent(fileName)

        let content = transcriptFileContents(
            title: meeting.title,
            date: meeting.formattedTime,
            duration: meeting.recordingDuration,
            result: result
        )

        try content.write(to: fileURL, atomically: true, encoding: .utf8)
        return fileURL
    }

    /// The transcript file body: a header, a blank line, then one
    /// `[mm:ss] text` line per segment.
    ///
    /// Extracted from `saveTranscriptLocally` so the benchmark harness can write
    /// byte-identical transcripts — a benchmark run has no `Meeting` behind it,
    /// but its output has to be diffable against a saved reference transcript.
    /// `nonisolated`: pure string formatting, so it is callable from anywhere —
    /// the service itself is `@MainActor` only because of its observable state.
    nonisolated static func transcriptFileContents(
        title: String,
        date: String,
        duration: TimeInterval?,
        result: TranscriptionResult
    ) -> String {
        var content = "Transcription: \(title)\n"
        content += "Date: \(date)\n"
        if let duration {
            let minutes = Int(duration / 60)
            let seconds = Int(duration) % 60
            content += "Duration: \(minutes)m \(seconds)s\n"
        }
        content += "---\n\n"
        content += result.formattedTranscript
        return content
    }
}
