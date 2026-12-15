import AVFoundation
import CoreGraphics
import Foundation
import ScreenCaptureKit

/// Headless probe of the live capture path, used to verify which TCC grants
/// audio-only SCStream capture actually needs. Run with:
///
///     open build/MeetingScribe.app --args --capturetest /path/to/report.txt
///
/// Launching through `open` matters: it makes the app its own "responsible
/// process" in TCC's eyes, so grants and prompts behave exactly as they do for
/// a user double-clicking the app. Results are appended to the report file
/// since a LaunchServices launch has no useful stdout.
enum CaptureTest {

    static func run(reportPath: String?, callDeviceUID: String? = nil) async -> Int32 {
        let report = reportPath.map { URL(fileURLWithPath: $0) }
        var lines: [String] = []

        func note(_ s: String) {
            print(s)
            lines.append(s)
            if let report {
                try? (lines.joined(separator: "\n") + "\n")
                    .write(to: report, atomically: true, encoding: .utf8)
            }
        }

        // If a TCC prompt sits unanswered the capture calls block forever;
        // make sure the report still says how far we got.
        DispatchQueue.global().asyncAfter(deadline: .now() + 90) {
            let partial = (lines + ["TIMEOUT: still blocked after 90 s (unanswered TCC prompt?)"])
                .joined(separator: "\n") + "\n"
            if let report { try? partial.write(to: report, atomically: true, encoding: .utf8) }
            exit(2)
        }

        note("capturetest start \(Date())")
        note("macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        note("screenRecordingPreflight=\(CGPreflightScreenCaptureAccess())")
        note("micAuthStatus=\(AVCaptureDevice.authorizationStatus(for: .audio).rawValue) (0=notDetermined 1=restricted 2=denied 3=authorized)")

        // 1. Compare the two enumeration APIs. The classic one is documented to
        // need Screen Recording; currentProcess is documented to work
        // "without user consent via TCC".
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(
                false, onScreenWindowsOnly: false)
            note("excludingDesktopWindows OK: displays=\(content.displays.count) windows=\(content.windows.count) apps=\(content.applications.count)")
        } catch {
            note("excludingDesktopWindows FAILED: \(error)")
        }
        do {
            let content = try await SCShareableContent.currentProcess
            let d = content.displays.first
            note("currentProcess OK: displays=\(content.displays.count) windows=\(content.windows.count) apps=\(content.applications.count) firstDisplay=\(d.map { "\($0.width)x\($0.height)" } ?? "none")")
        } catch {
            note("currentProcess FAILED: \(error)")
            return 1
        }

        // 2. Does the audio-only stream start and deliver buffers?
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("meetingscribe-capturetest-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let session = CaptureSession(directory: tmp)
        session.onStreamError = { note("streamError: \($0)") }

        do {
            try await session.start(captureSystemAudio: true, captureMicrophone: true,
                                    callDeviceUID: callDeviceUID)
            note("startCapture OK" + (callDeviceUID.map { " (call mode: \($0))" } ?? ""))
        } catch {
            note("startCapture FAILED: \(error)")
            return 1
        }

        // Feed the system-audio tap from a *different* process — the session
        // excludes our own process audio, so an in-process tone would prove
        // nothing.
        let toneURL = tmp.appendingPathComponent("tone.caf")
        var player: Process?
        do {
            try writeTone(to: toneURL, frequency: 440, seconds: 5.0)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
            p.arguments = [toneURL.path]
            try p.run()
            player = p
            note("afplay started (440 Hz, 5 s)")
        } catch {
            note("afplay FAILED: \(error) — system track will be ambient only")
        }

        try? await Task.sleep(nanoseconds: 6_000_000_000)
        player?.terminate()
        let result = await session.stop()

        func analyze(_ label: String, _ url: URL?) {
            guard let url, FileManager.default.fileExists(atPath: url.path) else {
                note("\(label): NO FILE (no buffers arrived)")
                return
            }
            do {
                let file = try AVAudioFile(forReading: url)
                let format = file.processingFormat
                let frames = AVAudioFrameCount(file.length)
                let seconds = Double(file.length) / format.sampleRate
                guard frames > 0,
                      let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
                    note("\(label): empty file (\(String(format: "%.2f", seconds)) s)")
                    return
                }
                try file.read(into: buf)
                var peak: Float = 0
                var sum: Float = 0
                if let data = buf.floatChannelData?[0] {
                    for i in 0..<Int(buf.frameLength) {
                        peak = max(peak, abs(data[i]))
                        sum += data[i] * data[i]
                    }
                }
                let rms = (sum / Float(max(1, Int(buf.frameLength)))).squareRoot()
                note("\(label): \(String(format: "%.2f", seconds)) s, peak=\(String(format: "%.4f", peak)), rms=\(String(format: "%.5f", rms))")
            } catch {
                note("\(label): unreadable — \(error)")
            }
        }

        if let diag = session.lastDeviceDiagnostics { note("callDevice: \(diag)") }
        analyze("systemAudio", result.systemURL)
        analyze("microphone", result.micURL)
        note("systemOffset=\(result.systemOffset) micOffset=\(result.micOffset)")
        note("capturetest done")
        return 0
    }

    /// Mono sine wave for afplay to feed the system-audio tap.
    private static func writeTone(to url: URL, frequency: Double, seconds: Double) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        let frames = AVAudioFrameCount(seconds * format.sampleRate)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let data = buffer.floatChannelData![0]
        for i in 0..<Int(frames) {
            data[i] = 0.3 * Float(sin(2 * .pi * frequency * Double(i) / format.sampleRate))
        }
        try file.write(from: buffer)
    }
}
