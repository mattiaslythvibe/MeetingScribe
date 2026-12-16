import SwiftUI

/// Entry point. Normally launches the UI; `--selftest` runs the headless checks
/// so the pipeline can be verified without granting capture permissions.
@main
enum Entry {
    static func main() {
        let args = CommandLine.arguments
        if let index = args.firstIndex(of: "--selftest") {
            let audio = index + 1 < args.count ? args[index + 1] : nil
            // Line-buffer stdout so progress shows up when piped.
            setvbuf(stdout, nil, _IOLBF, 0)
            Task {
                exit(await SelfTest.run(audioPath: audio))
            }
            // The main thread must stay free to service the MainActor, so hand
            // it to the dispatch main queue rather than blocking on a semaphore.
            dispatchMain()
        }
        if let index = args.firstIndex(of: "--remix"), index + 1 < args.count {
            // Re-mixes a call from its kept raw tracks (system.caf, mic.caf),
            // e.g. after a mixer fix. The old audio.m4a is kept beside it.
            setvbuf(stdout, nil, _IOLBF, 0)
            exit(remix(folder: URL(fileURLWithPath: args[index + 1])))
        }
        if args.contains("--callcheck") {
            // Prints the call-mode checklist once, e.g. to check routing from a script.
            setvbuf(stdout, nil, _IOLBF, 0)
            Task { @MainActor in
                let readiness = CallReadiness()
                readiness.refresh()
                for check in readiness.checks {
                    let mark = check.isInfo ? "INFO" : check.status == .ok ? "OK  " : check.status == .warning ? "VARN" : "FEL "
                    print("[\(mark)] \(check.title) – \(check.detail)")
                }
                exit(readiness.overall == .problem ? 1 : 0)
            }
            dispatchMain()
        }
        if let index = args.firstIndex(of: "--capturetest") {
            let next = index + 1 < args.count ? args[index + 1] : nil
            let report = next == "--call" ? nil : next
            setvbuf(stdout, nil, _IOLBF, 0)
            Task {
                // --call records the far end from BlackHole 2ch (call mode).
                let callUID = args.contains("--call") ? "BlackHole2ch_UID" : nil
                exit(await CaptureTest.run(reportPath: report, callDeviceUID: callUID))
            }
            dispatchMain()
        }
        MeetingScribeApp.main()
    }
}

struct MeetingScribeApp: App {
    @StateObject private var store = MeetingStore()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                .frame(minWidth: 900, minHeight: 560)
        }
        .defaultSize(width: 1180, height: 760)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }

        Settings {
            SettingsView()
                .environmentObject(store)
        }
    }
}

extension Entry {
    /// `--remix <meeting folder>`: mixes system.caf and mic.caf again with call
    /// mode's levelling, using the offsets in diagnostics.txt. The previous
    /// mix is kept as audio-before-remix.m4a. Transcribe again in the app.
    static func remix(folder: URL) -> Int32 {
        let fm = FileManager.default
        let system = folder.appendingPathComponent("system.caf")
        let mic = folder.appendingPathComponent("mic.caf")
        let output = folder.appendingPathComponent("audio.m4a")
        let json = folder.appendingPathComponent("meeting.json")
        guard fm.fileExists(atPath: system.path) || fm.fileExists(atPath: mic.path) else {
            print("Inga råspår (system.caf/mic.caf) i \(folder.path)")
            return 1
        }
        // "offsets: system=1.25 mic=0.0"
        var offsets = ["system": 0.0, "mic": 0.0]
        if let diag = try? String(contentsOf: folder.appendingPathComponent("diagnostics.txt"), encoding: .utf8),
           let line = diag.split(separator: "\n").first(where: { $0.hasPrefix("offsets:") }) {
            for part in line.dropFirst("offsets:".count).split(separator: " ") {
                let kv = part.split(separator: "=")
                if kv.count == 2, let value = Double(kv[1]) { offsets[String(kv[0])] = value }
            }
        }
        var tracks: [AudioMixer.Track] = []
        if fm.fileExists(atPath: system.path) {
            tracks.append(.init(url: system, offset: offsets["system"] ?? 0, normalize: true))
        }
        if fm.fileExists(atPath: mic.path) {
            tracks.append(.init(url: mic, offset: offsets["mic"] ?? 0, normalize: true))
        }
        let backup = folder.appendingPathComponent("audio-before-remix.m4a")
        if fm.fileExists(atPath: output.path) && !fm.fileExists(atPath: backup.path) {
            try? fm.copyItem(at: output, to: backup)
        }
        do {
            let duration = try AudioMixer.mix(tracks: tracks, to: output)
            print("Mixat om: \(String(format: "%.1f", duration)) s, förstärkning dB: \(AudioMixer.lastGainsDB)")
            if let data = try? Data(contentsOf: json),
               var meeting = try? JSONDecoder.iso.decode(Meeting.self, from: data) {
                meeting.duration = duration
                if let out = try? JSONEncoder.iso.encode(meeting) { try? out.write(to: json) }
            }
            return 0
        } catch {
            print("Mixningen misslyckades: \(error.localizedDescription)")
            return 1
        }
    }
}
