import Foundation
import SwiftData
import XCTest
@testable import Casablanca

/// The launch-time recovery sweeps and the series title fallback fetch every
/// meeting with `propertiesToFetch` limited to the few small columns they
/// filter on. That is a request the framework currently ignores: on macOS 27.2
/// SwiftData was observed to select every column regardless, so it saves
/// nothing; it is kept because it is harmless and the results are identical,
/// which is what these tests pin. An in-memory store may serve the rows whole,
/// so every test here seeds an ON-DISK store through one container and reads it
/// back through a new container on the same file: the meetings under test come
/// from the fetch that names those columns. Each meeting carries the heavy
/// columns (transcript, speaker JSON), so a value that fetch fails to deliver
/// shows up as wrong.
@MainActor
final class PartialMeetingFetchTests: XCTestCase {

    // MARK: - Stale-processing recovery

    func testStaleProcessingFetchReturnsOnlyProcessingMeetingsWithEveryValueTheRecoveryReads() throws {
        let storeURL = makeStoreURL()
        let withTranscript: UUID
        let notesOnly: UUID
        do {
            let context = ModelContext(try openStore(at: storeURL))
            let a = heavyMeeting("Transcribed", status: .processing)
            a.transcript = "The full transcript."
            a.recordingFileURL = "/tmp/casablanca-test-recording.m4a"
            let b = heavyMeeting("Notes only", status: .processing)
            b.transcript = nil
            b.userNotes = "Some notes"
            let done = heavyMeeting("Done", status: .completed)
            let recording = heavyMeeting("Recording", status: .recording)
            [a, b, done, recording].forEach(context.insert)
            try context.save()
            withTranscript = a.id
            notesOnly = b.id
        }

        let context = ModelContext(try openStore(at: storeURL))
        let stale = AppModel.meetingsInProcessing(in: context)

        XCTAssertEqual(Set(stale.map(\.id)), [withTranscript, notesOnly])
        XCTAssertTrue(stale.allSatisfy { $0.status == .processing })
        let a = try XCTUnwrap(stale.first { $0.id == withTranscript })
        XCTAssertEqual(a.transcript, "The full transcript.")
        XCTAssertEqual(a.recordingFileURL, "/tmp/casablanca-test-recording.m4a")
        XCTAssertEqual(a.userNotes, "")
        let b = try XCTUnwrap(stale.first { $0.id == notesOnly })
        XCTAssertNil(b.transcript)
        XCTAssertNil(b.recordingFileURL)
        XCTAssertEqual(b.userNotes, "Some notes")
        XCTAssertEqual(b.speakerSegmentsData, Self.speakerJSON, "faulting in after the filter loads the whole row")

        // The recovery writes the downgraded status through these objects.
        b.status = .notesOnly
        try context.save()
        let reread = try fetchMeeting(notesOnly, in: ModelContext(try openStore(at: storeURL)))
        XCTAssertEqual(reread.status, .notesOnly)
        XCTAssertEqual(reread.userNotes, "Some notes")
        XCTAssertEqual(reread.transcript, nil)
        XCTAssertEqual(reread.speakerSegmentsData, Self.speakerJSON)
    }

    // MARK: - Orphaned-recording reconciliation

    func testRecordingStatusIDsComeFromThePartialFetch() throws {
        let storeURL = makeStoreURL()
        let expected: Set<UUID>
        do {
            let context = ModelContext(try openStore(at: storeURL))
            let recording = heavyMeeting("Recording", status: .recording)
            let paused = heavyMeeting("Paused", status: .pausedRecording)
            let others = [MeetingStatus.processing, .completed, .notesOnly, .upcoming].map {
                heavyMeeting("Other", status: $0)
            }
            ([recording, paused] + others).forEach(context.insert)
            try context.save()
            expected = [recording.id, paused.id]
        }

        let ids = AppModel.meetingIDsInARecordingStatus(in: ModelContext(try openStore(at: storeURL)))

        XCTAssertEqual(ids, expected)
    }

    func testStuckRecordingFetchSkipsLiveMeetingAndWritesThroughThePartialObjects() throws {
        let storeURL = makeStoreURL()
        let recordingID: UUID
        let pausedID: UUID
        let liveID: UUID
        do {
            let context = ModelContext(try openStore(at: storeURL))
            let recording = heavyMeeting("Recording", status: .recording)
            let paused = heavyMeeting("Paused", status: .pausedRecording)
            let live = heavyMeeting("Live", status: .recording)
            let done = heavyMeeting("Done", status: .completed)
            [recording, paused, live, done].forEach(context.insert)
            try context.save()
            recordingID = recording.id
            pausedID = paused.id
            liveID = live.id
        }

        let context = ModelContext(try openStore(at: storeURL))
        let candidates = AppModel.meetingsInARecordingStatus(in: context, excluding: [liveID])

        XCTAssertEqual(Set(candidates.map(\.id)), [recordingID, pausedID])
        let recording = try XCTUnwrap(candidates.first { $0.id == recordingID })
        let paused = try XCTUnwrap(candidates.first { $0.id == pausedID })
        XCTAssertEqual(recording.status, .recording)
        XCTAssertEqual(paused.status, .pausedRecording)

        recording.status = .pausedRecording
        paused.status = .notesOnly
        try context.save()
        let reread = ModelContext(try openStore(at: storeURL))
        let rereadRecording = try fetchMeeting(recordingID, in: reread)
        XCTAssertEqual(rereadRecording.status, .pausedRecording)
        XCTAssertEqual(rereadRecording.transcript, "A long transcript.")
        XCTAssertEqual(rereadRecording.speakerSegmentsData, Self.speakerJSON)
        XCTAssertEqual(try fetchMeeting(pausedID, in: reread).status, .notesOnly)
        XCTAssertEqual(try fetchMeeting(liveID, in: reread).status, .recording)
    }

    // MARK: - Series title fallback

    func testTitleFallbackFindsPreviousAndNextFromThePartialFetch() throws {
        let storeURL = makeStoreURL()
        let olderID: UUID
        let currentID: UUID
        let newerID: UUID
        do {
            let context = ModelContext(try openStore(at: storeURL))
            let oldest = heavyMeeting("Team Comet Refinement", date: 500)
            let older = heavyMeeting("Team Comet Refinement", date: 1_000)
            let current = heavyMeeting("  team comet refinement ", date: 2_000)
            let newer = heavyMeeting("TEAM COMET REFINEMENT", date: 3_000)
            let newest = heavyMeeting("team comet refinement", date: 4_000)
            // A calendar meeting with the same title is a different series.
            let calendar = heavyMeeting("Team Comet Refinement", date: 1_500)
            calendar.calendarEventID = "series-1"
            // An empty calendar id counts as none.
            let emptyID = heavyMeeting("Team Comet Refinement", date: 200)
            emptyID.calendarEventID = ""
            let unrelated = heavyMeeting("Standup", date: 1_800)
            [oldest, older, current, newer, newest, calendar, emptyID, unrelated].forEach(context.insert)
            context.insert(TodoItem(text: "Open item", meeting: older))
            context.insert(TodoItem(text: "Closed item", isCompleted: true, meeting: older))
            try context.save()
            olderID = older.id
            currentID = current.id
            newerID = newer.id
        }

        let context = ModelContext(try openStore(at: storeURL))
        let current = try fetchMeeting(currentID, in: context)
        let previous = try XCTUnwrap(MeetingSeriesResolver.previousOccurrence(of: current, in: context))
        let next = try XCTUnwrap(MeetingSeriesResolver.nextOccurrence(of: current, in: context))

        XCTAssertEqual(previous.id, olderID)
        XCTAssertEqual(previous.title, "Team Comet Refinement")
        XCTAssertEqual(previous.date, Date(timeIntervalSince1970: 1_000))
        XCTAssertNil(previous.calendarEventID)
        XCTAssertEqual(next.id, newerID)
        XCTAssertEqual(next.date, Date(timeIntervalSince1970: 3_000))
        // The carry-over card walks the previous meeting's to-dos.
        XCTAssertEqual(MeetingSeriesResolver.openTodos(of: previous).map(\.text), ["Open item"])
        XCTAssertEqual(previous.transcript, "A long transcript.")
    }

    // MARK: - Helpers

    private static let speakerJSON = Data(String(repeating: "{\"w\":\"word\",\"s\":0}", count: 500).utf8)

    /// A meeting with every heavy column populated.
    private func heavyMeeting(_ title: String, status: MeetingStatus = .completed, date: TimeInterval = 1_000) -> Meeting {
        let meeting = Meeting(title: title, date: Date(timeIntervalSince1970: date), status: status)
        meeting.transcript = "A long transcript."
        meeting.rawTranscript = "A long raw transcript."
        meeting.summary = "A summary."
        meeting.speakerSegmentsData = Self.speakerJSON
        meeting.speakersData = Self.speakerJSON
        meeting.actionItemsData = Self.speakerJSON
        return meeting
    }

    private func fetchMeeting(_ id: UUID, in context: ModelContext) throws -> Meeting {
        let descriptor = FetchDescriptor<Meeting>(predicate: #Predicate { $0.id == id })
        return try XCTUnwrap(try context.fetch(descriptor).first)
    }

    /// A store file in its own temporary directory, removed when the test ends.
    private func makeStoreURL() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("partial-fetch-store-\(UUID().uuidString)", isDirectory: true)
        TestVaultGuard.assertTemporary(directory, "scratch store")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("Meetings.store")
    }

    /// A new container on the store file: nothing is served from another
    /// container's row cache.
    private func openStore(at url: URL) throws -> ModelContainer {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let schema = Schema([Meeting.self, TodoItem.self])
        let configuration = ModelConfiguration(schema: schema, url: url)
        return try ModelContainer(for: schema, configurations: [configuration])
    }
}
