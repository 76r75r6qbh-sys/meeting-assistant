import Foundation

/// Whether the automatic summary should be requested for a meeting. One rule
/// for every caller: the post-transcription pipeline (right after the
/// transcript is saved), `SummarizationService` (again, for an automatic
/// request whose turn comes after waiting), and the detail view (the fallback
/// for older meetings and failed runs). A meeting that already has a summary
/// never gets an automatic one, so a re-transcription keeps its summary.
/// Pure, so the per-meeting rule is testable without SwiftUI.
enum AutomaticSummaryTrigger {
    static func shouldTrigger(
        meetingID: UUID,
        alreadyTriggeredFor: UUID?,
        isEnabled: Bool,
        transcript: String?,
        summary: String?
    ) -> Bool {
        guard isEnabled, alreadyTriggeredFor != meetingID else { return false }
        let hasTranscript = transcript?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let hasSummary = summary?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        return hasTranscript && !hasSummary
    }
}
