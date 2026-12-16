import Foundation

/// One speaker-attributed chunk of transcript.
struct TranscriptSegment: Codable, Identifiable, Hashable {
    var id = UUID()
    var start: Double
    var end: Double
    /// Raw id from ElevenLabs, e.g. "speaker_0". Stable key for naming.
    var speakerID: String
    var text: String

    var timecode: String {
        let t = Int(start)
        return String(format: "%02d:%02d:%02d", t / 3600, (t % 3600) / 60, t % 60)
    }
}

enum TranscriptionState: String, Codable {
    case none, running, done, failed
}

struct Meeting: Codable, Identifiable, Hashable {
    var id = UUID()
    var title: String
    var createdAt: Date
    var duration: TimeInterval
    /// File name inside the meeting's own folder.
    var audioFileName: String
    var segments: [TranscriptSegment] = []
    /// speaker id -> human name, e.g. "speaker_0": "Mattias"
    var speakerNames: [String: String] = [:]
    var state: TranscriptionState = .none
    var errorMessage: String?
    var language: String = "swe"
    // Summary. Optional so meeting.json files written before summaries
    // existed still decode.
    var summary: String?
    /// Model id that wrote the summary, e.g. "global.moonshotai.kimi-k3".
    var summaryModel: String?
    var summarizedAt: Date?
    var summaryError: String?

    /// Speaker ids in first-appearance order.
    var speakerIDs: [String] {
        var seen: [String] = []
        for s in segments where !seen.contains(s.speakerID) {
            seen.append(s.speakerID)
        }
        return seen
    }

    func displayName(for speakerID: String) -> String {
        if let name = speakerNames[speakerID], !name.isEmpty { return name }
        // "speaker_0" -> "Talare 1"
        if let n = Int(speakerID.split(separator: "_").last ?? "") {
            return "Talare \(n + 1)"
        }
        return speakerID
    }

    var durationText: String {
        let t = Int(duration)
        return String(format: "%02d:%02d:%02d", t / 3600, (t % 3600) / 60, t % 60)
    }

    /// Speaking time per speaker, for the tagging sidebar.
    func speakingTime(for speakerID: String) -> TimeInterval {
        segments.filter { $0.speakerID == speakerID }
            .reduce(0) { $0 + ($1.end - $1.start) }
    }
}
