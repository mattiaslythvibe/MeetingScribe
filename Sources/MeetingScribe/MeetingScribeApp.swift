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
