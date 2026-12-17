import XCTest
@testable import Casablanca

@MainActor
final class DecodedSpeakerDataTests: XCTestCase {
    private func makeMeeting() -> Meeting {
        let meeting = Meeting(title: "Sync", date: Date(timeIntervalSince1970: 1_700_000_000))
        meeting.speakers = [
            SpeakerInfo(id: "me", displayName: "Me", source: .microphone, isUser: true, nameConfirmed: true),
            SpeakerInfo(id: "S1", displayName: "Speaker 1", source: .system, isUser: false, nameConfirmed: false),
        ]
        meeting.speakerSegments = [
            SpeakerSegment(start: 0, end: 3, speakerID: "me", text: "a", words: nil),
            SpeakerSegment(start: 3, end: 4, speakerID: "S1", text: "b", words: nil),
            SpeakerSegment(start: 4, end: 5, speakerID: nil, text: "c", words: nil),
        ]
        return meeting
    }

    func testDecodesWhatTheMeetingDecodes() {
        let meeting = makeMeeting()

        let decoded = DecodedSpeakerData(meeting: meeting)

        XCTAssertEqual(decoded.speakers, meeting.speakers)
        XCTAssertEqual(decoded.segments, meeting.speakerSegments)
        XCTAssertEqual(decoded.talkTimePercentages, SpeakerClipSelector.talkTimePercentages(meeting.speakerSegments))
        XCTAssertEqual(decoded.talkTimePercentages, ["me": 75, "S1": 25])
    }

    func testNoStoredDataDecodesToEmpty() {
        let decoded = DecodedSpeakerData(speakersData: nil, segmentsData: nil)

        XCTAssertEqual(decoded.speakers, [])
        XCTAssertEqual(decoded.segments, [])
        XCTAssertEqual(decoded.talkTimePercentages, [:])
        XCTAssertTrue(decoded.isDecoded(from: nil, segmentsData: nil))
    }

    /// The bar keeps one of these and decodes again only when the stored data
    /// changes: a rename rewrites `speakersData`, a merge rewrites both.
    func testIsDecodedFromTracksTheStoredData() throws {
        let meeting = makeMeeting()
        let decoded = DecodedSpeakerData(meeting: meeting)
        XCTAssertTrue(decoded.isDecoded(from: meeting.speakersData, segmentsData: meeting.speakerSegmentsData))

        var renamed = meeting.speakers
        renamed[1].displayName = "Anna"
        meeting.speakers = renamed
        XCTAssertFalse(decoded.isDecoded(from: meeting.speakersData, segmentsData: meeting.speakerSegmentsData))

        let refreshed = DecodedSpeakerData(meeting: meeting)
        XCTAssertTrue(refreshed.isDecoded(from: meeting.speakersData, segmentsData: meeting.speakerSegmentsData))
        XCTAssertEqual(refreshed.speakers.map(\.displayName), ["Me", "Anna"])

        meeting.speakerSegments = [SpeakerSegment(start: 0, end: 1, speakerID: "me", text: "a", words: nil)]
        XCTAssertFalse(refreshed.isDecoded(from: meeting.speakersData, segmentsData: meeting.speakerSegmentsData))
        XCTAssertEqual(DecodedSpeakerData(meeting: meeting).talkTimePercentages, ["me": 100])
    }
}
