import Foundation

/// What `SummarizationService` does with a new summary request. One summary
/// runs at a time; a request for another meeting waits in a FIFO instead of
/// being dropped, and a meeting is never in it twice.
enum SummaryRequestAdmission {
    enum Decision: Equatable {
        case start
        case enqueue
        case ignore(IgnoreReason)
    }

    enum IgnoreReason: String, Equatable {
        case alreadyRunning = "this meeting is already summarizing"
        case alreadyPending = "this meeting is already waiting for its summary"
    }

    /// A cancelled run is on its way out: asking again for its meeting (Retry
    /// right after Cancel) waits for it rather than being ignored.
    static func decide(
        meetingID: UUID,
        runningMeetingID: UUID?,
        runningIsCancelled: Bool,
        pending: [UUID]
    ) -> Decision {
        if pending.contains(meetingID) { return .ignore(.alreadyPending) }
        guard let runningMeetingID else { return .start }
        if runningMeetingID == meetingID, !runningIsCancelled { return .ignore(.alreadyRunning) }
        return .enqueue
    }
}

/// Whether a pending summary request can still start when its turn comes. Time
/// passes in the queue (a 2-hour meeting is minutes of LLM calls): the meeting
/// can be deleted, or get a summary another way. An automatic request is held
/// to `AutomaticSummaryTrigger` again; one the user made (Retry, Regenerate) is not.
enum PendingSummaryCheck {
    enum Verdict: Equatable {
        case start
        case drop(DropReason)
    }

    enum DropReason: String, Equatable {
        case meetingDeleted = "the meeting was deleted"
        case noLongerNeeded = "the meeting no longer needs an automatic summary"
    }

    static func verdict(meetingExists: Bool, isAutomatic: Bool, stillTriggersAutomatically: Bool) -> Verdict {
        guard meetingExists else { return .drop(.meetingDeleted) }
        if isAutomatic, !stillTriggersAutomatically { return .drop(.noLongerNeeded) }
        return .start
    }
}

/// What a meeting whose summary waits behind another meeting's says, in the
/// words of the transcription queue's `TranscriptionQueueCopy.waiting`.
enum SummaryQueueCopy {
    static let waiting = "Waiting for another summary to finish"
}

/// Which of its four states the Summary tab shows. A summary waiting its turn
/// replaces the tab's content the way a running one does, so a Summarize
/// that was queued is never mistaken for one that did nothing.
enum SummaryTabContent: Equatable {
    case generating
    case waiting
    case summary
    case empty

    static func decide(isSummarizing: Bool, isWaiting: Bool, hasSummary: Bool) -> SummaryTabContent {
        if isSummarizing { return .generating }
        if isWaiting { return .waiting }
        return hasSummary ? .summary : .empty
    }
}
