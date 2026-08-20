import AVFoundation
import ScreenCaptureKit

/// Captures microphone and system audio through a single SCStream.
///
/// Both taps come off the same stream clock, so an hour-long meeting cannot
/// drift out of sync the way two independent engines would. Each source is
/// written to its own file and aligned afterwards using the presentation
/// timestamp of its first buffer.
/// All mutable state is confined to `queue`, so the unchecked conformance holds.
final class CaptureSession: NSObject, SCStreamDelegate, SCStreamOutput, @unchecked Sendable {

    struct Result {
        var systemURL: URL?
        var micURL: URL?
        /// Seconds each track should be delayed so the two line up.
        var systemOffset: Double
        var micOffset: Double
    }

    private var stream: SCStream?
    private var systemFile: AVAudioFile?
    private var micFile: AVAudioFile?
    private var systemFirstPTS: CMTime?
    private var micFirstPTS: CMTime?
    private let queue = DispatchQueue(label: "se.gradientvibe.meetingscribe.capture")

    private let systemURL: URL
    private let micURL: URL

    /// Latest microphone RMS, 0...1, for the level meter.
    private(set) var level: Float = 0
    var onLevel: ((Float) -> Void)?
    var onStreamError: ((Error) -> Void)?

    init(directory: URL) {
        systemURL = directory.appendingPathComponent("system.caf")
        micURL = directory.appendingPathComponent("mic.caf")
    }

    // MARK: - Lifecycle

    func start(captureSystemAudio: Bool, captureMicrophone: Bool) async throws {
        guard captureSystemAudio || captureMicrophone else {
            throw RecordingError.noSourceSelected
        }

        // currentProcess (macOS 14.4+) hands back the displays without a
        // Screen Recording grant — audio-only capture is instead gated on the
        // "System Audio Recording Only" permission (kTCCServiceAudioCapture)
        // when the stream starts. The classic excludingDesktopWindows call
        // would fail here with .userDeclined unless the user granted full
        // Screen Recording, which recording audio should not require.
        let content = try await SCShareableContent.currentProcess
        guard let display = content.displays.first else {
            throw RecordingError.noDisplay
        }

        // Audio-only capture still needs a content filter; keep the video side
        // as cheap as possible since we throw the frames away.
        let filter = SCContentFilter(display: display, excludingApplications: [],
                                     exceptingWindows: [])
        let config = SCStreamConfiguration()
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        config.showsCursor = false
        config.capturesAudio = captureSystemAudio
        config.sampleRate = 48_000
        config.channelCount = 2
        config.excludesCurrentProcessAudio = true
        if captureMicrophone {
            config.captureMicrophone = true
        }

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        if captureSystemAudio {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        }
        if captureMicrophone {
            try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: queue)
        }
        try await stream.startCapture()
        self.stream = stream
    }

    func stop() async -> Result {
        if let stream {
            try? await stream.stopCapture()
        }
        stream = nil

        return await withCheckedContinuation { continuation in
            // Drain the handler queue so no buffer is written after we close.
            queue.async {
                let sysPTS = self.systemFirstPTS.map(CMTimeGetSeconds)
                let micPTS = self.micFirstPTS.map(CMTimeGetSeconds)
                let base = [sysPTS, micPTS].compactMap { $0 }.min() ?? 0

                let result = Result(
                    systemURL: self.systemFile != nil ? self.systemURL : nil,
                    micURL: self.micFile != nil ? self.micURL : nil,
                    systemOffset: (sysPTS ?? base) - base,
                    micOffset: (micPTS ?? base) - base
                )
                self.systemFile = nil
                self.micFile = nil
                continuation.resume(returning: result)
            }
        }
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard type == .audio || type == .microphone else { return }
        guard sampleBuffer.isValid, CMSampleBufferGetNumSamples(sampleBuffer) > 0 else { return }
        guard let pcm = Self.makePCMBuffer(from: sampleBuffer) else { return }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        do {
            if type == .audio {
                if systemFile == nil {
                    systemFirstPTS = pts
                    systemFile = try Self.makeFile(at: systemURL, format: pcm.format)
                }
                try systemFile?.write(from: pcm)
            } else {
                if micFile == nil {
                    micFirstPTS = pts
                    micFile = try Self.makeFile(at: micURL, format: pcm.format)
                }
                try micFile?.write(from: pcm)
                publishLevel(from: pcm)
            }
        } catch {
            onStreamError?(error)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStreamError?(error)
    }

    // MARK: - Helpers

    private func publishLevel(from buffer: AVAudioPCMBuffer) {
        guard let channel = buffer.floatChannelData?[0] else { return }
        let count = Int(buffer.frameLength)
        guard count > 0 else { return }
        var sum: Float = 0
        for i in 0..<count { sum += channel[i] * channel[i] }
        let rms = (sum / Float(count)).squareRoot()
        // Map roughly -50 dBFS...0 dBFS onto 0...1 so the meter is readable.
        let db = 20 * log10(max(rms, 1e-7))
        let normalized = max(0, min(1, (db + 50) / 50))
        level = normalized
        onLevel?(normalized)
    }

    private static func makeFile(at url: URL, format: AVAudioFormat) throws -> AVAudioFile {
        try? FileManager.default.removeItem(at: url)
        return try AVAudioFile(forWriting: url, settings: format.settings,
                               commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    private static func makePCMBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let desc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)
        else { return nil }
        guard let format = AVAudioFormat(streamDescription: asbd) else { return nil }

        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            return nil
        }
        buffer.frameLength = frames
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer, at: 0, frameCount: Int32(frames),
            into: buffer.mutableAudioBufferList)
        return status == noErr ? buffer : nil
    }
}

enum RecordingError: LocalizedError {
    case noSourceSelected
    case noDisplay
    case nothingRecorded
    case mixFailed(String)

    var errorDescription: String? {
        switch self {
        case .noSourceSelected:
            return "Välj minst en ljudkälla (mikrofon eller systemljud)."
        case .noDisplay:
            return "Hittade ingen skärm att fånga systemljud från."
        case .nothingRecorded:
            return "Ingen ljuddata spelades in. Kontrollera behörigheterna för mikrofon och skärminspelning."
        case .mixFailed(let detail):
            return "Kunde inte mixa ljudet: \(detail)"
        }
    }
}
