import Foundation

struct MeetingWorkspacePresentation {
    let meeting: Meeting
    let activeMeetingID: UUID?
    let isRecording: Bool
    let isPreparing: Bool
    let isFinalizing: Bool
    let prefersRecordingFocusMode: Bool

    var isActiveMeeting: Bool {
        activeMeetingID == meeting.id
    }

    var showsRecordingChrome: Bool {
        meeting.status == .recording || meeting.status == .pausedRecording
    }

    var showsFocusedRecordingControls: Bool {
        showsRecordingChrome && prefersRecordingFocusMode
    }

    /// Focus mode is a pure view state: it can be active whether or not a
    /// recording is in progress. It hides chrome (prep, to-dos, the device
    /// chip, the recording bar) and centers the notes for distraction-free
    /// writing. Recording + autosave keep running underneath.
    var isFocusModeActive: Bool {
        prefersRecordingFocusMode && !isFinalizing
    }

    /// In focus mode, while recording, the live state collapses to a single
    /// unobtrusive pill (pulsing dot + timer) that still exposes pause/stop.
    var showsFocusRecordingPill: Bool {
        isFocusModeActive && showsRecordingChrome
    }

    var showsExpandedRecordingChrome: Bool {
        showsRecordingChrome && !showsFocusedRecordingControls
    }

    /// The calm in-content meeting header (title + meta + avatars) sits above
    /// the notes area in the notes-taking state only — not while recording (the
    /// recording bar serves that role) and not in focus mode (distraction-free).
    var showsNotesHeader: Bool {
        !showsRecordingChrome && !isFocusModeActive && !isFinalizing
    }

    var showsCompactRecordingControls: Bool {
        showsFocusedRecordingControls
    }

    var showsStartRecordingButton: Bool {
        meeting.status == .notesOnly || meeting.status == .upcoming
    }

    var showsPauseRecordingButton: Bool {
        meeting.status == .recording && isActiveMeeting && isRecording && !isFinalizing
    }

    var showsResumeRecordingButton: Bool {
        meeting.status == .pausedRecording && !isFinalizing
    }

    var showsStopRecordingButton: Bool {
        showsRecordingChrome && !isFinalizing
    }

    var backButtonDisabled: Bool {
        isFinalizing || (meeting.status == .recording && isActiveMeeting && isRecording)
    }

    var showsBlockingOverlay: Bool {
        isFinalizing
    }

    var blockingOverlayTitle: String? {
        guard isFinalizing else { return nil }
        return "Finalizing recording…"
    }

    var stateLabel: String {
        if isFinalizing { return "Finalizing" }
        if isPreparing { return "Preparing" }
        if meeting.status == .pausedRecording { return "Paused" }
        return "Recording"
    }
}

enum InspectorTab: String, CaseIterable, Identifiable {
    case prep = "Prep"
    case todos = "To-Dos"
    var id: String { rawValue }
}

struct MeetingPrepPresentation: Equatable {
    let markdown: String?
    let isExpanded: Bool

    var hasPrep: Bool {
        MeetingPrepService.hasPrepContent(markdown)
    }

    var showsPrepPane: Bool {
        hasPrep && isExpanded
    }

    var showsShowPrepButton: Bool {
        hasPrep && !isExpanded
    }

    var markdownText: String {
        markdown ?? ""
    }
}

/// Whether opening a meeting's notes should open the inspector on its Prep
/// tab. Evaluated once per meeting appearance, after the prep has loaded.
struct PrepInspectorAutoOpenDecision: Equatable {
    /// The "Open meeting prep automatically in notes" setting.
    let isEnabled: Bool
    let hasPrep: Bool
    /// Focus mode deliberately hides the inspector, so it is never forced open
    /// there — not even queued to pop up when focus mode ends.
    let isFocusModeActive: Bool

    var shouldOpenPrep: Bool {
        isEnabled && hasPrep && !isFocusModeActive
    }
}

struct FreeformWorkspacePresentation: Equatable {
    let showsRecordingChrome: Bool

    var showsTodosArea: Bool {
        true
    }
}

struct AutoPauseIndicatorPresentation {
    let records: [RecordingInterruptionCoordinator.InterruptionRecord]
    let referenceDate: Date

    private static let visibilityWindow: TimeInterval = 300

    /// The last five of `records`, when the latest one is a finished
    /// auto-pause; nil otherwise (nothing could show). The clock is read only
    /// in the first case: this runs in the notes editor's body.
    static func latest(
        of records: [RecordingInterruptionCoordinator.InterruptionRecord],
        now: () -> Date = Date.init
    ) -> AutoPauseIndicatorPresentation? {
        guard records.last?.endedAt != nil else { return nil }
        return AutoPauseIndicatorPresentation(records: Array(records.suffix(5)), referenceDate: now())
    }

    /// The notice text as of `now`, or nil when nothing should show. The status
    /// bar asks this on its own once-a-second re-render, straight from the
    /// coordinator's events: the coordinator is not observable, so a notice
    /// built by the editor kept saying "tap Resume to continue." after an
    /// automatic resume until something else re-rendered the editor.
    static func notice(
        for records: [RecordingInterruptionCoordinator.InterruptionRecord],
        at now: Date
    ) -> String? {
        guard let presentation = latest(of: records, now: { now }),
              presentation.shouldShow(at: now)
        else { return nil }
        return presentation.summary
    }

    var shouldShow: Bool {
        shouldShow(at: referenceDate)
    }

    /// `shouldShow` as of `now`. The status bar asks with its own clock: it
    /// re-renders every second while recording, the editor that built this
    /// does not, so `referenceDate` can be minutes old.
    func shouldShow(at now: Date) -> Bool {
        guard let latest = records.last, let endedAt = latest.endedAt else { return false }
        return now.timeIntervalSince(endedAt) < Self.visibilityWindow
    }

    var summary: String {
        guard let latest = records.last, let endedAt = latest.endedAt else { return "" }
        let duration = Int(endedAt.timeIntervalSince(latest.startedAt).rounded())
        let timeOfDay = formattedTime(latest.startedAt)
        let suffix = latest.resumedAutomatically ? "recording resumed." : "tap Resume to continue."
        let cause: String
        switch latest.reason {
        case .screenLock: cause = "Auto-paused at \(timeOfDay) for \(duration)s"
        case .systemSleep: cause = "Auto-paused at \(timeOfDay) (sleep, \(duration)s)"
        case .audioDeviceLost: cause = "Auto-paused at \(timeOfDay) — microphone disconnected"
        case .displayUnavailable: cause = "Auto-paused at \(timeOfDay) — no display for system audio"
        case .streamFailure: cause = "Auto-paused at \(timeOfDay) — recording stream stopped"
        }
        return "\(cause) — \(suffix)"
    }

    func formattedTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}

/// The elapsed-time clock of the recording status bar and the focus pill:
/// `MM:SS`, `HH:MM:SS` from an hour, whole seconds rounded, never negative.
enum RecordingElapsedClock {
    static func string(from elapsed: TimeInterval) -> String {
        let totalSeconds = max(Int(elapsed.rounded()), 0)
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60

        if hours > 0 {
            return String(format: "%02d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }
}
