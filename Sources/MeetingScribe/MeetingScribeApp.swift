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
        if let index = args.firstIndex(of: "--capturetest") {
            let report = index + 1 < args.count ? args[index + 1] : nil
            setvbuf(stdout, nil, _IOLBF, 0)
            Task {
                exit(await CaptureTest.run(reportPath: report))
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
