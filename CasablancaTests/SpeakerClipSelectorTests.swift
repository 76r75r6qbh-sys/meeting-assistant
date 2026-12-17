import XCTest
@testable import Casablanca

@MainActor
final class SpeakerClipSelectorTests: XCTestCase {
    private var directory: URL!
    private var micURL: URL!
    private var systemURL: URL!

    override func setUp() async throws {
        try await super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpeakerClipSelectorTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        micURL = directory.appendingPathComponent("mic.m4a")
        systemURL = directory.appendingPathComponent("system.m4a")
        try Data([0]).write(to: micURL)
        try Data([0]).write(to: systemURL)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    private func makeMeeting(segments: [SpeakerSegment]) -> Meeting {
        let meeting = Meeting(title: "Sync", date: Date(timeIntervalSince1970: 1_700_000_000))
        meeting.micTrackFileURL = micURL.path
        meeting.systemTrackFileURL = systemURL.path
        meeting.speakers = [
            SpeakerInfo(id: "me", displayName: "Me", source: .microphone, isUser: true, nameConfirmed: true),
            SpeakerInfo(id: "S1", displayName: "Speaker 1", source: .system, isUser: false, nameConfirmed: false),
            SpeakerInfo(id: "S2", displayName: "Speaker 2", source: .room, isUser: false, nameConfirmed: false),
        ]
        meeting.speakerSegments = segments
        return meeting
    }

    private func segment(_ start: Double, _ end: Double, _ id: String?) -> SpeakerSegment {
        SpeakerSegment(start: start, end: end, speakerID: id, text: "x", words: nil)
    }

    func testPicksLongestSegmentCappedAtFiveSeconds() {
        let meeting = makeMeeting(segments: [
            segment(0, 3, "S1"),
            segment(10, 22, "S1"), // longest: 12 s
            segment(30, 42, "S1"), // same length, later: loses the tie
            segment(50, 51, "me"),
        ])

        XCTAssertEqual(
            SpeakerClipSelector.clip(for: "S1", meeting: meeting),
            SpeakerClip(url: systemURL, start: 10, duration: 5)
        )
    }

    func testShortLongestSegmentKeepsItsLength() {
        let meeting = makeMeeting(segments: [segment(4, 6.5, "S1"), segment(8, 9, "S1")])
        XCTAssertEqual(
            SpeakerClipSelector.clip(for: "S1", meeting: meeting),
            SpeakerClip(url: systemURL, start: 4, duration: 2.5)
        )
    }

    func testSystemSpeakerUsesSystemTrack() {
        let meeting = makeMeeting(segments: [segment(0, 2, "S1")])
        XCTAssertEqual(SpeakerClipSelector.clip(for: "S1", meeting: meeting)?.url, systemURL)
    }

    func testMicSpeakerUsesMicTrack() {
        let meeting = makeMeeting(segments: [segment(0, 2, "me"), segment(3, 6, "S2")])
        XCTAssertEqual(SpeakerClipSelector.clip(for: "me", meeting: meeting)?.url, micURL)
        XCTAssertEqual(SpeakerClipSelector.clip(for: "S2", meeting: meeting)?.url, micURL, "Room speakers are on the mic track")
    }

    // MARK: - Voice sample (A7)

    /// "Remember voice…" embeds up to 30 s of the speaker's longest segments,
    /// all on the speaker's own track.
    func testVoiceSampleTakesLongestSegmentsUpToThirtySeconds() {
        let meeting = makeMeeting(segments: [
            segment(0, 5, "S1"),
            segment(10, 30, "S1"), // 20 s
            segment(40, 52, "S1"), // 12 s: only 10 s fit
            segment(60, 62, "S1"),
            segment(70, 99, "me"),
        ])

        let sample = SpeakerClipSelector.voiceSample(for: "S1", meeting: meeting)

        XCTAssertEqual(sample?.url, systemURL)
        XCTAssertEqual(sample?.ranges, [10...30, 40...50])
    }

    func testVoiceSampleSkipsSegmentsMergedFromAnotherTrack() {
        let merged = segment(0, 20, "S1")
        let meeting = makeMeeting(segments: [merged, segment(30, 33, "S1")])

        let sample = SpeakerClipSelector.voiceSample(
            for: "S1",
            meeting: meeting,
            sourceOverrides: [SpeakerClipSelector.segmentKey(merged): .microphone]
        )

        XCTAssertEqual(sample?.url, systemURL)
        XCTAssertEqual(sample?.ranges, [30...33])
    }

    func testVoiceSampleNeedsTheTrackFile() throws {
        let meeting = makeMeeting(segments: [segment(0, 2, "S1")])
        try FileManager.default.removeItem(at: systemURL)
        XCTAssertNil(SpeakerClipSelector.voiceSample(for: "S1", meeting: meeting))
        XCTAssertNil(SpeakerClipSelector.voiceSample(for: "S2", meeting: meeting), "No segments, no sample")
    }

    func testMissingTrackFileGivesNil() throws {
        let meeting = makeMeeting(segments: [segment(0, 2, "S1"), segment(3, 4, "me")])
        try FileManager.default.removeItem(at: systemURL)
        XCTAssertNil(SpeakerClipSelector.clip(for: "S1", meeting: meeting))

        meeting.micTrackFileURL = nil
        XCTAssertNil(SpeakerClipSelector.clip(for: "me", meeting: meeting), "Tracks deleted (keepSpeakerTracks off)")
    }

    func testUnknownSpeakerOrNoSegmentsGivesNil() {
        let meeting = makeMeeting(segments: [segment(0, 2, "S1")])
        XCTAssertNil(SpeakerClipSelector.clip(for: "S2", meeting: meeting))
        XCTAssertNil(SpeakerClipSelector.clip(for: "S9", meeting: meeting))
    }

    func testTalkTimeSharesSumToOne() throws {
        let shares = SpeakerClipSelector.talkTimeShares([
            segment(0, 6, "me"),
            segment(6, 8, "S1"),
            segment(8, 10, "S1"),
            segment(10, 12, nil),
        ])

        XCTAssertEqual(Set(shares.keys), ["me", "S1"])
        XCTAssertEqual(shares.values.reduce(0, +), 1, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(shares["me"]), 0.6, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(shares["S1"]), 0.4, accuracy: 1e-9)
        XCTAssertEqual(SpeakerClipSelector.talkTimeShares([]), [:])
    }

    func testCrossSourceMergeUsesEachSegmentsOwnTrack() throws {
        let store = SpeakerAnalysisStore(directory: directory.appendingPathComponent("Speakers", isDirectory: true))
        let meeting = makeMeeting(segments: [
            segment(0, 2, "me"),
            segment(5, 14, "S1"), // the longest, heard on the system track
        ])
        meeting.speakers = [meeting.speakers[0], meeting.speakers[1]]
        try SpeakerRenamer.rename(speakerID: "S1", to: "Me", in: meeting, store: store)
        XCTAssertEqual(meeting.speakers.map(\.id), ["me"])

        let overrides = store.load(meeting.id)?.segmentSources ?? [:]
        XCTAssertEqual(
            SpeakerClipSelector.clip(for: "me", meeting: meeting, sourceOverrides: overrides),
            SpeakerClip(url: systemURL, start: 5, duration: 5),
            "The moved system segment plays from the system track, not the user's mic"
        )
    }

    // MARK: - Pre-decoded arrays

    /// The speakers bar decodes the meeting's speakers and segments once and
    /// hands the arrays in; the answers must be the ones the meeting gives.
    func testPreDecodedArraysGiveTheMeetingsAnswers() throws {
        let merged = segment(0, 20, "S1")
        let meeting = makeMeeting(segments: [
            merged,
            segment(25, 26, "S1"),
            segment(30, 33, "S1"),
            segment(40, 52, "me"),
            segment(60, 61.5, "S2"),
            segment(70, 71, nil),
        ])
        let speakers = meeting.speakers
        let segments = meeting.speakerSegments
        let tracks = SpeakerClipSelector.Tracks(meeting: meeting)
        let overrideSets: [[String: SpeakerSource]] = [[:], [SpeakerClipSelector.segmentKey(merged): .microphone]]

        func assertSameAnswers(_ message: String) {
            for overrides in overrideSets {
                for id in ["me", "S1", "S2", "S9"] {
                    XCTAssertEqual(
                        SpeakerClipSelector.clip(
                            for: id, speakers: speakers, segments: segments, tracks: tracks, sourceOverrides: overrides
                        ),
                        SpeakerClipSelector.clip(for: id, meeting: meeting, sourceOverrides: overrides),
                        "clip for \(id), \(message)"
                    )
                    let fromArrays = SpeakerClipSelector.voiceSample(
                        for: id, speakers: speakers, segments: segments, tracks: tracks, sourceOverrides: overrides
                    )
                    let fromMeeting = SpeakerClipSelector.voiceSample(for: id, meeting: meeting, sourceOverrides: overrides)
                    XCTAssertEqual(fromArrays?.url, fromMeeting?.url, "voice sample url for \(id), \(message)")
                    XCTAssertEqual(fromArrays?.ranges, fromMeeting?.ranges, "voice sample ranges for \(id), \(message)")
                }
            }
        }

        assertSameAnswers("both tracks on disk")
        XCTAssertNotNil(SpeakerClipSelector.clip(for: "S1", speakers: speakers, segments: segments, tracks: tracks))

        try FileManager.default.removeItem(at: systemURL)
        assertSameAnswers("system track gone")
        XCTAssertNil(SpeakerClipSelector.clip(for: "S1", speakers: speakers, segments: segments, tracks: tracks))
    }

    func testTracksReadTheMeetingsTrackPaths() {
        let meeting = makeMeeting(segments: [])
        let tracks = SpeakerClipSelector.Tracks(meeting: meeting)
        XCTAssertEqual(tracks.micPath, micURL.path)
        XCTAssertEqual(tracks.systemPath, systemURL.path)
    }

    func testTalkTimePercentagesAddUpTo100() {
        // Three equal speakers: 33.33 % each would round to 99.
        let thirds = SpeakerClipSelector.talkTimePercentages([
            segment(0, 1, "a"), segment(1, 2, "b"), segment(2, 3, "c"),
        ])
        XCTAssertEqual(thirds.values.reduce(0, +), 100)
        XCTAssertEqual(thirds, ["a": 34, "b": 33, "c": 33], "Ties go to the earliest id")

        // 0.5/0.5/99 % style shares: each rounds up, the sum would be 101.
        let skewed = SpeakerClipSelector.talkTimePercentages([
            segment(0, 0.5, "a"), segment(1, 1.5, "b"), segment(2, 101, "c"),
        ])
        XCTAssertEqual(skewed.values.reduce(0, +), 100)
        XCTAssertEqual(SpeakerClipSelector.talkTimePercentages([]), [:])
    }
}
