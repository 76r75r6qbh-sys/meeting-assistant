import Foundation

/// A meeting's speakers and speaker segments decoded once, with the talk-time
/// percentages the speakers bar shows.
///
/// `Meeting.speakers` and `Meeting.speakerSegments` run a `JSONDecoder` on
/// every access, and the segments can be over a megabyte, so the bar keeps one
/// of these in its state and builds a new one only when the stored data
/// changes (a rename rewrites `speakersData`, a merge both).
struct DecodedSpeakerData {
    /// The stored data this was decoded from.
    let speakersData: Data?
    let segmentsData: Data?
    let speakers: [SpeakerInfo]
    let segments: [SpeakerSegment]
    /// `SpeakerClipSelector.talkTimePercentages(segments)`.
    let talkTimePercentages: [String: Int]

    init(speakersData: Data?, segmentsData: Data?) {
        self.speakersData = speakersData
        self.segmentsData = segmentsData
        speakers = SpeakerData.decodeSpeakers(speakersData)
        segments = SpeakerData.decodeSegments(segmentsData)
        talkTimePercentages = SpeakerClipSelector.talkTimePercentages(segments)
    }

    @MainActor
    init(meeting: Meeting) {
        self.init(speakersData: meeting.speakersData, segmentsData: meeting.speakerSegmentsData)
    }

    /// Whether this was decoded from exactly this stored data.
    func isDecoded(from speakersData: Data?, segmentsData: Data?) -> Bool {
        self.speakersData == speakersData && self.segmentsData == segmentsData
    }
}
