import AVFoundation
import CoreGraphics

/// Asks for the capture permissions before we try to use them.
///
/// This is not optional politeness. `SCShareableContent` never shows a consent
/// dialog on its own — if the app has no screen-recording grant it simply fails
/// with `userDeclined`, so the user gets an error and is never offered the
/// prompt that would fix it. The prompt has to be requested explicitly.
enum Permissions {

    enum Status {
        case granted
        /// Granted just now; ScreenCaptureKit only picks it up after a restart.
        case grantedNeedsRestart
        case denied
    }

    /// Screen recording, required for system audio.
    static func requestScreenRecording() -> Status {
        if CGPreflightScreenCaptureAccess() { return .granted }
        // Shows the system dialog the first time. If the user previously
        // refused, macOS returns false without asking again.
        return CGRequestScreenCaptureAccess() ? .grantedNeedsRestart : .denied
    }

    static func requestMicrophone() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        default:
            return false
        }
    }
}

enum PermissionError: LocalizedError {
    case screenRecordingDenied
    case screenRecordingNeedsRestart
    case microphoneDenied

    var errorDescription: String? {
        switch self {
        case .screenRecordingNeedsRestart:
            return """
                Tack — skärminspelning är nu godkänd.

                Starta om MeetingScribe så börjar systemljudet fungera. \
                macOS släpper inte in en app på skärminspelning förrän den \
                startats om.
                """
        case .screenRecordingDenied:
            return """
                MeetingScribe saknar behörighet för skärminspelning, som behövs \
                för att spela in systemljudet.

                Slå på den under Systeminställningar → Integritet och säkerhet → \
                Skärminspelning, och starta om appen.

                Vill du bara spela in dig själv kan du kryssa ur Systemljud och \
                spela in med enbart mikrofonen.
                """
        case .microphoneDenied:
            return """
                MeetingScribe saknar behörighet till mikrofonen.

                Slå på den under Systeminställningar → Integritet och säkerhet → \
                Mikrofon.
                """
        }
    }
}
