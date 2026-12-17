import Foundation

/// Whether a meeting that waited in `TranscriptionService`'s queue can still
/// run when its turn comes. Minutes or hours can pass in the queue: the user can
/// delete the meeting, skip its transcription, or the recording can be removed.
enum QueuedTranscriptionCheck {
    enum Verdict: Equatable {
        case start
        case drop(DropReason)
    }

    enum DropReason: String, Equatable {
        case meetingDeleted = "the meeting was deleted"
        case noLongerProcessing = "the meeting is no longer processing"
        case recordingMissing = "its recording file is missing"
    }

    static func verdict(meetingExists: Bool, status: MeetingStatus?, recordingFileExists: Bool) -> Verdict {
        guard meetingExists else { return .drop(.meetingDeleted) }
        guard status == .processing else { return .drop(.noLongerProcessing) }
        guard recordingFileExists else { return .drop(.recordingMissing) }
        return .start
    }
}

/// What a queued meeting's transcription screen says while it waits.
enum TranscriptionQueueCopy {
    static let waiting = "Waiting for another transcription to finish"

    /// `nil` when `meetingID` is not queued. The position is only worth
    /// showing when there is more than one meeting waiting.
    static func waitingMessage(for meetingID: UUID, in queue: [UUID]) -> String? {
        guard let index = queue.firstIndex(of: meetingID) else { return nil }
        guard queue.count > 1 else { return waiting }
        return "\(waiting) (\(index + 1) of \(queue.count) in queue)"
    }
}
