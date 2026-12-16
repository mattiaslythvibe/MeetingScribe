import AVFoundation
import Foundation
import SwiftUI

/// Owns the meeting library on disk and drives recording and transcription.
@MainActor
final class MeetingStore: ObservableObject {

    @Published private(set) var meetings: [Meeting] = []
    @Published var selection: Meeting.ID?

    // Recording state
    @Published private(set) var isRecording = false
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var level: Float = 0
    /// Call mode: level of the far end while recording.
    @Published private(set) var callLevel: Float = 0
    /// Call mode: live routing checklist, shown before and during a call.
    let readiness = CallReadiness()
    @Published var captureMicrophone = true
    @Published var captureSystemAudio = true

    // Transcription state
    @Published private(set) var busyMeetingIDs: Set<Meeting.ID> = []
    @Published var errorMessage: String?

    // Summary state
    @Published private(set) var summarizingMeetingIDs: Set<Meeting.ID> = []
    /// Background for the summary model: companies, people, jargon. Saved as
    /// context.md next to the meetings folder.
    @Published var summaryContext: String = ""
    /// Summarize straight after a transcription when a Bedrock key is set.
    @AppStorage("autoSummarize") var autoSummarize: Bool = true

    @AppStorage("language") var language: String = "swe"
    @AppStorage("numSpeakers") var numSpeakers: Int = 0  // 0 = auto
    /// Call mode: record the far end of a phone/FaceTime call from a loopback
    /// device (BlackHole) instead of system audio. See README, "Call mode".
    @AppStorage("callMode") var callMode: Bool = false
    @AppStorage("callDeviceUID") var callDeviceUID: String = "BlackHole2ch_UID"
    /// Call mode: maximum automatic boost for playing the call on the headset, in dB.
    @AppStorage("monitorMaxGainDB") var monitorGainDB: Int = 36

    private var session: CaptureSession?
    private var recordingMeetingID: Meeting.ID?
    private var timer: Timer?
    private var startedAt: Date?

    private let root: URL
    private let contextURL: URL

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask)[0]
        root = base.appendingPathComponent("MeetingScribe/Meetings", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        contextURL = base.appendingPathComponent("MeetingScribe/context.md")
        reload()
        loadContext()
    }

    // MARK: - Library

    func directory(for meeting: Meeting) -> URL {
        root.appendingPathComponent(meeting.id.uuidString, isDirectory: true)
    }

    func audioURL(for meeting: Meeting) -> URL {
        directory(for: meeting).appendingPathComponent(meeting.audioFileName)
    }

    func reload() {
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil)) ?? []
        var loaded: [Meeting] = []
        for folder in folders {
            let file = folder.appendingPathComponent("meeting.json")
            guard let data = try? Data(contentsOf: file),
                  let meeting = try? JSONDecoder.iso.decode(Meeting.self, from: data)
            else { continue }
            loaded.append(meeting)
        }
        meetings = loaded.sorted { $0.createdAt > $1.createdAt }
    }

    func save(_ meeting: Meeting) {
        let folder = directory(for: meeting)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let data = try? JSONEncoder.iso.encode(meeting) {
            try? data.write(to: folder.appendingPathComponent("meeting.json"))
        }
        if let index = meetings.firstIndex(where: { $0.id == meeting.id }) {
            meetings[index] = meeting
        } else {
            meetings.insert(meeting, at: 0)
            meetings.sort { $0.createdAt > $1.createdAt }
        }
    }

    func meeting(_ id: Meeting.ID?) -> Meeting? {
        guard let id else { return nil }
        return meetings.first { $0.id == id }
    }

    func delete(_ meeting: Meeting) {
        try? FileManager.default.removeItem(at: directory(for: meeting))
        meetings.removeAll { $0.id == meeting.id }
        if selection == meeting.id { selection = meetings.first?.id }
    }

    func rename(_ meeting: Meeting, to title: String) {
        var copy = meeting
        copy.title = title.isEmpty ? copy.title : title
        save(copy)
    }

    // MARK: - Recording

    func startRecording() async {
        guard !isRecording else { return }
        errorMessage = nil

        // Ask for consent before touching the capture APIs — they will not
        // prompt on our behalf, they just fail.
        // Reading the call device's input side is gated on the microphone
        // grant too.
        if captureMicrophone || callMode, await !Permissions.requestMicrophone() {
            errorMessage = PermissionError.microphoneDenied.localizedDescription
            return
        }
        if captureSystemAudio && !callMode {
            switch Permissions.requestScreenRecording() {
            case .granted:
                break
            case .grantedNeedsRestart:
                errorMessage = PermissionError.screenRecordingNeedsRestart.localizedDescription
                return
            case .denied:
                errorMessage = PermissionError.screenRecordingDenied.localizedDescription
                return
            }
        }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        let titlePrefix = callMode ? "Samtal" : "Möte"
        var meeting = Meeting(title: "\(titlePrefix) \(formatter.string(from: Date()))",
                              createdAt: Date(), duration: 0, audioFileName: "audio.m4a")
        meeting.language = language
        save(meeting)
        selection = meeting.id

        let folder = directory(for: meeting)
        let session = CaptureSession(directory: folder)
        session.onLevel = { [weak self] value in
            Task { @MainActor in self?.level = value }
        }
        session.onCallLevel = { [weak self] value in
            Task { @MainActor in self?.callLevel = value }
        }
        session.onStreamError = { [weak self] error in
            Task { @MainActor in self?.errorMessage = error.localizedDescription }
        }

        do {
            if callMode {
                try? "started \(Date())\nrouting at start: \(readiness.routingSnapshot())\n".write(
                    to: folder.appendingPathComponent("diagnostics-start.txt"), atomically: true, encoding: .utf8)
            }
            try await session.start(captureSystemAudio: captureSystemAudio,
                                    captureMicrophone: captureMicrophone,
                                    callDeviceUID: callMode ? callDeviceUID : nil)
        } catch {
            errorMessage = Self.explain(error)
            delete(meeting)
            return
        }

        self.session = session
        recordingMeetingID = meeting.id
        startedAt = Date()
        elapsed = 0
        isRecording = true

        let t = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let startedAt = self.startedAt else { return }
                self.elapsed = Date().timeIntervalSince(startedAt)
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stopRecording(thenTranscribe: Bool = true) async {
        guard isRecording, let session, let id = recordingMeetingID,
              var meeting = meeting(id) else { return }

        timer?.invalidate()
        timer = nil
        isRecording = false
        level = 0
        callLevel = 0

        let result = await session.stop()
        var diag: [String] = callMode ? [
            "stopped \(Date())",
            "routing at stop: \(readiness.routingSnapshot())",
            "callDevice: \(session.lastDeviceDiagnostics ?? "none")",
            "mic: \(session.micDiagnostics)",
            "offsets: system=\(result.systemOffset) mic=\(result.micOffset)",
        ] : []
        self.session = nil
        recordingMeetingID = nil

        let output = audioURL(for: meeting)
        var tracks: [AudioMixer.Track] = []
        // In call mode the far end arrives far quieter than the headset mic;
        // level both to the same speech loudness so neither side is lost.
        let level = callMode
        if let url = result.systemURL {
            tracks.append(.init(url: url, offset: result.systemOffset, normalize: level))
        }
        if let url = result.micURL {
            tracks.append(.init(url: url, offset: result.micOffset, normalize: level))
        }

        do {
            let duration = try AudioMixer.mix(tracks: tracks, to: output)
            meeting.duration = duration
            save(meeting)
            if callMode {
                // Keep the raw tracks of the latest call for troubleshooting;
                // drop those of earlier calls (about 25 MB a minute).
                diag.append("tracks: " + tracks.map { $0.url.lastPathComponent }.joined(separator: ", "))
                diag.append("gains dB: \(AudioMixer.lastGainsDB)")
                for track in tracks {
                    if let file = try? AVAudioFile(forReading: track.url) {
                        diag.append("\(track.url.lastPathComponent): \(String(format: "%.1f", Double(file.length) / file.processingFormat.sampleRate)) s, speech \(AudioMixer.speechLevelDB(of: file).map { String(format: "%.1f dB", $0) } ?? "none")")
                    }
                }
                try? diag.joined(separator: "\n").write(
                    to: directory(for: meeting).appendingPathComponent("diagnostics.txt"),
                    atomically: true, encoding: .utf8)
                for other in meetings where other.id != meeting.id {
                    for name in ["system.caf", "mic.caf"] {
                        try? FileManager.default.removeItem(
                            at: directory(for: other).appendingPathComponent(name))
                    }
                }
            } else {
                // The per-source files are only intermediates.
                for track in tracks { try? FileManager.default.removeItem(at: track.url) }
            }
        } catch {
            meeting.state = .failed
            meeting.errorMessage = error.localizedDescription
            save(meeting)
            errorMessage = error.localizedDescription
            return
        }

        if thenTranscribe {
            await transcribe(meeting)
        }
    }

    /// Stops the running recording and throws it away: no mix, no
    /// transcription, and the meeting's folder is deleted.
    func cancelRecording() async {
        guard isRecording, let session else { return }

        timer?.invalidate()
        timer = nil
        isRecording = false
        level = 0
        callLevel = 0

        // Stop capture properly so no buffer is written into a deleted folder.
        _ = await session.stop()
        self.session = nil
        let id = recordingMeetingID
        recordingMeetingID = nil

        if let meeting = meeting(id) {
            delete(meeting)
        }
    }

    // MARK: - Transcription

    func transcribe(_ meeting: Meeting) async {
        guard let apiKey = KeychainStore.load(), !apiKey.isEmpty else {
            errorMessage = TranscriptionError.missingKey.localizedDescription
            return
        }
        guard !busyMeetingIDs.contains(meeting.id) else { return }

        var current = meeting
        current.state = .running
        current.errorMessage = nil
        save(current)
        busyMeetingIDs.insert(meeting.id)
        defer { busyMeetingIDs.remove(meeting.id) }

        let client = ElevenLabsClient(apiKey: apiKey)
        let url = audioURL(for: current)
        let speakers = numSpeakers > 0 ? numSpeakers : nil

        do {
            let (segments, duration) = try await client.transcribe(
                fileURL: url, language: language, numSpeakers: speakers)
            guard var fresh = self.meeting(meeting.id) else { return }
            fresh.segments = segments
            fresh.state = .done
            fresh.errorMessage = nil
            if let duration, fresh.duration == 0 { fresh.duration = duration }
            // Keep any names the user already assigned to these speaker ids.
            save(fresh)
            if autoSummarize, KeychainStore.load(.bedrock) != nil {
                // Its own task, so the transcription spinner ends now.
                Task { await self.summarize(fresh) }
            }
        } catch {
            guard var fresh = self.meeting(meeting.id) else { return }
            fresh.state = .failed
            fresh.errorMessage = error.localizedDescription
            save(fresh)
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Summary

    func loadContext() {
        if let text = try? String(contentsOf: contextURL, encoding: .utf8) {
            summaryContext = text
        } else {
            // First run: start from the bundled background on Gradient Vibe
            // and its companies, which the user can edit in Settings.
            summaryContext = DefaultContext.text
        }
    }

    func saveContext(_ text: String) {
        summaryContext = text
        try? FileManager.default.createDirectory(
            at: contextURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? text.write(to: contextURL, atomically: true, encoding: .utf8)
    }

    /// Writes a summary with Kimi K3 on Bedrock (Nova 2 Lite as fallback),
    /// using the transcript with speaker names and the saved context.
    func summarize(_ meeting: Meeting) async {
        guard let apiKey = KeychainStore.load(.bedrock) else {
            errorMessage = SummaryError.missingKey.localizedDescription
            return
        }
        guard !meeting.segments.isEmpty else {
            errorMessage = SummaryError.noTranscript.localizedDescription
            return
        }
        guard !summarizingMeetingIDs.contains(meeting.id) else { return }
        summarizingMeetingIDs.insert(meeting.id)
        defer { summarizingMeetingIDs.remove(meeting.id) }

        let client = BedrockClient(apiKey: apiKey)
        let transcript = exportText(for: meeting)
        do {
            let result = try await client.summarize(transcript: transcript, context: summaryContext)
            guard var fresh = self.meeting(meeting.id) else { return }
            fresh.summary = result.text
            fresh.summaryModel = result.model
            fresh.summarizedAt = Date()
            fresh.summaryError = nil
            save(fresh)
        } catch {
            guard var fresh = self.meeting(meeting.id) else { return }
            fresh.summaryError = error.localizedDescription
            save(fresh)
        }
    }

    func exportSummary(for meeting: Meeting) -> String {
        guard let summary = meeting.summary else { return "" }
        return "# \(meeting.title)\n\(meeting.createdAt.formatted())\n\n\(summary)\n"
    }

    // MARK: - Speaker tagging

    func setName(_ name: String, forSpeaker speakerID: String, in meeting: Meeting) {
        var copy = meeting
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            copy.speakerNames.removeValue(forKey: speakerID)
        } else {
            copy.speakerNames[speakerID] = trimmed
        }
        save(copy)
    }

    /// Moves a single segment to another speaker — diarization is not perfect
    /// and short interjections often land on the wrong person.
    func reassign(segment: TranscriptSegment, to speakerID: String, in meeting: Meeting) {
        var copy = meeting
        guard let index = copy.segments.firstIndex(where: { $0.id == segment.id }) else { return }
        copy.segments[index].speakerID = speakerID
        save(copy)
    }

    /// All speaker ids known for a meeting, including any the user added by
    /// hand. Sorted by trailing number so speaker_10 lands after speaker_2.
    func allSpeakerIDs(in meeting: Meeting) -> [String] {
        var ids = meeting.speakerIDs
        for key in meeting.speakerNames.keys where !ids.contains(key) { ids.append(key) }
        return ids.sorted { lhs, rhs in
            let l = Int(lhs.split(separator: "_").last ?? "") ?? Int.max
            let r = Int(rhs.split(separator: "_").last ?? "") ?? Int.max
            return l == r ? lhs < rhs : l < r
        }
    }

    func addSpeaker(to meeting: Meeting) {
        var copy = meeting
        let used = Set(allSpeakerIDs(in: meeting))
        var index = 0
        while used.contains("speaker_\(index)") { index += 1 }
        // A blank name would be dropped on reload, so seed a placeholder.
        copy.speakerNames["speaker_\(index)"] = "Ny talare"
        save(copy)
    }

    // MARK: - Export

    func exportText(for meeting: Meeting) -> String {
        var out = "\(meeting.title)\n\(meeting.createdAt.formatted())\n\n"
        var lastSpeaker: String?
        for segment in meeting.segments {
            if segment.speakerID != lastSpeaker {
                out += "\n[\(segment.timecode)] \(meeting.displayName(for: segment.speakerID)):\n"
                lastSpeaker = segment.speakerID
            }
            out += segment.text + " "
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
    }

    func exportSRT(for meeting: Meeting) -> String {
        func stamp(_ t: Double) -> String {
            let ms = Int((t - floor(t)) * 1000)
            let s = Int(t)
            return String(format: "%02d:%02d:%02d,%03d", s / 3600, (s % 3600) / 60, s % 60, ms)
        }
        var out = ""
        for (i, segment) in meeting.segments.enumerated() {
            out += "\(i + 1)\n\(stamp(segment.start)) --> \(stamp(segment.end))\n"
            out += "[\(meeting.displayName(for: segment.speakerID))] \(segment.text)\n\n"
        }
        return out
    }

    private static func explain(_ error: Error) -> String {
        let text = error.localizedDescription
        guard (error as NSError).domain == "com.apple.ScreenCaptureKit.SCStreamErrorDomain"
        else { return text }

        // We ask for consent up front in startRecording(), so reaching this
        // point means the grant was withdrawn or is not yet visible to
        // ScreenCaptureKit — which happens until the app is restarted.
        return """
            Skärminspelning nekades av systemet.

            Är behörigheten nyss godkänd behöver MeetingScribe startas om innan \
            macOS släpper in den.

            Står den redan på och en omstart inte hjälper, nollställ den och \
            starta appen igen:
            tccutil reset ScreenCapture se.gradientvibe.meetingscribe

            Du kan också kryssa ur Systemljud och spela in med enbart \
            mikrofonen, som inte kräver den här behörigheten.

            (\(text))
            """
    }
}

extension JSONEncoder {
    static var iso: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}

extension JSONDecoder {
    static var iso: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
