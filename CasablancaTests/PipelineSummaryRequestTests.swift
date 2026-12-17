import SwiftData
import XCTest
@testable import Casablanca

/// The post-transcription pipeline asks for the automatic summary itself, so a
/// meeting transcribed in the background is summarized without being opened.
@MainActor
final class PipelineSummaryRequestTests: XCTestCase {

    /// What the requester saw when it was called.
    private final class SummaryRequests {
        var meetingIDs: [UUID] = []
        var statuses: [MeetingStatus] = []
        var transcripts: [String?] = []
        var unsavedChanges: [Bool] = []
    }

    func testRequestsTheSummaryOnceTheTranscriptIsSavedAndCompleted() async throws {
        let context = try makeContext()
        let meeting = makeMeeting(in: context)
        let requests = SummaryRequests()
        let pipeline = makePipeline(autoSummarize: true, requests: requests)

        await pipeline.run(meeting: meeting, result: makeResult(text: "hello"), recordingURL: notAWAV, modelContext: context)

        XCTAssertEqual(requests.meetingIDs, [meeting.id], "asked exactly once, for this meeting")
        XCTAssertEqual(requests.statuses, [.completed])
        XCTAssertEqual(requests.transcripts, ["[00:00] hello"])
        XCTAssertEqual(requests.unsavedChanges, [false], "the transcript and status are saved before the request")
    }

    func testDoesNotRequestTheSummaryWhenAutoSummarizeIsOff() async throws {
        let context = try makeContext()
        let meeting = makeMeeting(in: context)
        let requests = SummaryRequests()
        let pipeline = makePipeline(autoSummarize: false, requests: requests)

        await pipeline.run(meeting: meeting, result: makeResult(text: "hello"), recordingURL: notAWAV, modelContext: context)

        XCTAssertEqual(requests.meetingIDs, [])
        XCTAssertEqual(meeting.status, .completed)
    }

    /// A re-transcription of a meeting that already has a summary keeps that
    /// summary: no automatic summary replaces it.
    func testARetranscriptionOfASummarizedMeetingDoesNotRequestASummary() async throws {
        let context = try makeContext()
        let meeting = makeMeeting(in: context)
        meeting.summary = "# The existing summary"
        let requests = SummaryRequests()
        let pipeline = makePipeline(autoSummarize: true, requests: requests)

        await pipeline.run(meeting: meeting, result: makeResult(text: "hello again"), recordingURL: notAWAV, modelContext: context)

        XCTAssertEqual(requests.meetingIDs, [])
        XCTAssertEqual(meeting.summary, "# The existing summary")
        XCTAssertEqual(meeting.transcript, "[00:00] hello again")
    }

    // MARK: - Helpers

    /// Not a WAV, so the compression step is skipped.
    private let notAWAV = URL(fileURLWithPath: "/tmp/casablanca-pipeline-summary-not-a-recording.m4a")

    private func makePipeline(autoSummarize: Bool, requests: SummaryRequests) -> PostTranscriptionPipeline {
        let defaults = makeScratchDefaults(label: "pipeline-summary")
        defaults.set(autoSummarize, forKey: AppPreferenceKey.autoSummarizeAfterTranscription)
        return PostTranscriptionPipeline(
            correctTerminology: { transcript, _, _ in transcript },
            saveTranscript: { _, _ in URL(fileURLWithPath: "/tmp/transcript.txt") },
            export: { _ in },
            compress: { url in url },
            requestSummary: { meeting, context in
                requests.meetingIDs.append(meeting.id)
                requests.unsavedChanges.append(context.hasChanges)
                requests.statuses.append(meeting.status)
                requests.transcripts.append(meeting.transcript)
            },
            defaults: defaults
        )
    }

    private func makeMeeting(in context: ModelContext) -> Meeting {
        let meeting = Meeting(title: "Planning", date: Date(timeIntervalSince1970: 1_700_000_000))
        meeting.status = .processing
        context.insert(meeting)
        return meeting
    }

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Meeting.self, TodoItem.self])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        return ModelContext(try ModelContainer(for: schema, configurations: [configuration]))
    }

    private func makeResult(text: String) -> TranscriptionResult {
        TranscriptionResult(
            segments: [TranscriptSegment(startTime: 0, endTime: 1, text: text)],
            fullText: text,
            duration: 1
        )
    }
}
