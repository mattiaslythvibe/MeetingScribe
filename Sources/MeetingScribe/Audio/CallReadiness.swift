import CoreAudio
import Foundation

/// Live checklist for call mode: is the Mac routed so that a call can be
/// recorded and heard? Polled about once a second while call mode is on.
///
/// What a working call needs (see README, "Call mode"):
/// 1. the loopback device (BlackHole) exists,
/// 2. the Mac's sound output is that device — a call takes the output that is
///    current when it starts, and macOS flips back to AirPods when they
///    reconnect,
/// 3. the sound input is a real microphone, not the loopback device,
/// 4. something plays the loopback device on a headset, or you hear nothing,
/// 5. during a call: the call daemon actually sends its audio to the device.
@MainActor
final class CallReadiness: ObservableObject {

    enum Status: Equatable { case ok, warning, problem }

    enum Fix: Equatable {
        case setOutputToCallDevice
        case setInput(AudioDeviceID, name: String)
        case raiseInputVolume(AudioDeviceID)
    }

    /// Below this the other side of the call hears you faintly. Apps that
    /// auto-adjust the mic (Zoom, Teams) can leave it around 0.25.
    static let minInputVolume: Float = 0.5
    static let fixedInputVolume: Float = 0.8

    struct Check: Identifiable, Equatable {
        let id: String
        var status: Status
        var title: String
        var detail: String
        var fix: Fix?
        /// Shown even in the compact (recording) view when it is OK.
        var alwaysShow = false
        /// Neutral information rather than a pass/fail check.
        var isInfo = false
    }

    @Published private(set) var checks: [Check] = []

    var overall: Status {
        if checks.contains(where: { $0.status == .problem }) { return .problem }
        if checks.contains(where: { $0.status == .warning }) { return .warning }
        return .ok
    }

    var callDeviceUID: String = "BlackHole2ch_UID"
    private var timer: Timer?

    func start() {
        refresh()
        guard timer == nil else { return }
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func apply(_ fix: Fix) {
        switch fix {
        case .setOutputToCallDevice:
            if let id = AudioDevices.device(forUID: callDeviceUID) {
                AudioDevices.setDefault(id, input: false)
            }
        case .setInput(let id, _):
            AudioDevices.setDefault(id, input: true)
        case .raiseInputVolume(let id):
            AudioDevices.setInputVolume(id, Self.fixedInputVolume)
        }
        refresh()
    }

    // MARK: - Checks

    func refresh() {
        var result: [Check] = []
        let callDevice = AudioDevices.device(forUID: callDeviceUID)
        let callName = callDevice.map(AudioDevices.name) ?? "BlackHole 2ch"

        // 1. Loopback device installed
        guard let callDevice else {
            checks = [Check(id: "device", status: .problem, title: "\(callName) saknas",
                            detail: "Installera BlackHole 2ch – samtalsläget spelar in motparten därifrån.",
                            fix: nil)]
            return
        }

        // 2. Output routed to the loopback device
        let output = AudioDevices.defaultDevice(input: false)
        if output == callDevice {
            result.append(Check(id: "output", status: .ok, title: "Utgång: \(callName)",
                                detail: "Samtalet hamnar där MeetingScribe spelar in det.", fix: nil))
        } else {
            let name = output.map(AudioDevices.name) ?? "okänd"
            result.append(Check(id: "output", status: .problem, title: "Utgång: \(name)",
                                detail: "Ska vara \(callName) innan samtalet börjar, annars spelas motparten inte in.",
                                fix: .setOutputToCallDevice))
        }

        // 3. Input is a real microphone
        let input = AudioDevices.defaultDevice(input: true)
        let inputName = input.map(AudioDevices.name) ?? "ingen"
        if let input, input != callDevice, !AudioDevices.isAggregate(input) {
            if let volume = AudioDevices.inputVolume(input), volume < Self.minInputVolume {
                result.append(Check(
                    id: "input", status: .warning,
                    title: "Mikrofon: \(inputName), volym \(Int((volume * 100).rounded())) %",
                    detail: "Låg ingångsvolym – motparten hör dig svagt.",
                    fix: .raiseInputVolume(input)))
            } else {
                result.append(Check(id: "input", status: .ok, title: "Mikrofon: \(inputName)",
                                    detail: "Din röst spelas in härifrån.", fix: nil))
            }
        } else {
            let suggestion = AudioDevices.preferredMicrophone(excluding: callDevice)
            result.append(Check(
                id: "input", status: .problem, title: "Mikrofon: \(inputName)",
                detail: input == nil
                    ? "Ingen ingång vald – din röst spelas inte in."
                    : "Innehåller \(callName) – samtalet skulle spelas in som din röst.",
                fix: suggestion.map { .setInput($0, name: AudioDevices.name($0)) }))
        }

        // 4. Something plays the loopback device on a headset
        let processes = AudioDevices.runningProcesses()
        let monitor = processes.first { p in
            p.pid != getpid() && p.inputDevices.contains(callDevice)
                && p.outputDevices.contains(where: { $0 != callDevice })
        }
        if let monitor {
            let to = monitor.outputDevices.filter { $0 != callDevice }.map(AudioDevices.name)
            result.append(Check(id: "monitor", status: .ok,
                                title: "Medhörning: \(to.joined(separator: ", "))",
                                detail: "Du hör motparten via \(monitor.label).", fix: nil))
        } else {
            result.append(Check(id: "monitor", status: .warning, title: "Ingen medhörning",
                                detail: "Du kommer inte att höra motparten. Kör tools/call/start.command.",
                                fix: nil))
        }

        // 5. A call in progress: is it really going to the loopback device?
        let call = processes.first { $0.bundleID == "com.apple.avconferenced" && $0.isRunningOutput }
        if call == nil {
            // The Phone app keeps its mic choice private; it only shows once the
            // call is using it.
            result.append(Check(id: "callmic", status: .ok, title: "Samtalets mikrofon visas när samtalet pågår",
                                detail: "Väljs i Telefon-appen › Video › Mikrofon.", fix: nil, isInfo: true))
        }
        if let call {
            // The mic the call itself uses (the Phone app picks its own, under
            // Video › Mikrofon) decides how loud the other side hears you.
            let callMics = call.inputDevices.filter {
                $0 != callDevice && !call.outputDevices.contains($0) && !AudioDevices.isAggregate($0)
            }
            let micNames = callMics.map(AudioDevices.name).joined(separator: ", ")
            let lowMic = callMics.first {
                (AudioDevices.inputVolume($0) ?? 1) < Self.minInputVolume
            }
            if let lowMic {
                let volume = Int(((AudioDevices.inputVolume(lowMic) ?? 0) * 100).rounded())
                result.append(Check(
                    id: "callmic", status: .warning,
                    title: "Samtalets mikrofon: \(AudioDevices.name(lowMic)), volym \(volume) %",
                    detail: "Motparten hör dig svagt.", fix: .raiseInputVolume(lowMic), alwaysShow: true))
            } else {
                result.append(Check(
                    id: "callmic", status: .ok,
                    title: "Samtalets mikrofon: \(micNames.isEmpty ? "okänd" : micNames)",
                    detail: "Den mikrofon motparten hör. Ändras i Telefon-appen › Video › Mikrofon.",
                    fix: nil, alwaysShow: true))
            }
            if call.outputDevices.contains(callDevice) {
                result.append(Check(id: "call", status: .ok, title: "Samtal pågår via \(callName)",
                                    detail: "Motparten spelas in.", fix: nil))
            } else {
                let to = call.outputDevices.map(AudioDevices.name).joined(separator: ", ")
                result.append(Check(id: "call", status: .problem,
                                    title: "Samtalet går till \(to.isEmpty ? "okänd enhet" : to)",
                                    detail: "Motparten spelas inte in. Lägg på, rätta utgången och ring igen.",
                                    fix: nil))
            }
        }

        if result != checks { checks = result }
    }
}

// MARK: - Core Audio helpers

enum AudioDevices {

    struct Process {
        var pid: pid_t
        var bundleID: String
        var isRunningOutput: Bool
        var inputDevices: [AudioDeviceID]
        var outputDevices: [AudioDeviceID]
        var label: String { bundleID.isEmpty ? "process \(pid)" : bundleID }
    }

    private static let system = AudioObjectID(kAudioObjectSystemObject)

    private static func address(_ selector: AudioObjectPropertySelector,
                                _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal)
        -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private static func ids(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                            _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal)
        -> [AudioObjectID] {
        var a = address(selector, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &a, 0, nil, &size) == noErr, size > 0
        else { return [] }
        var list = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &a, 0, nil, &size, &list) == noErr else { return [] }
        return list
    }

    private static func uint32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32 {
        var a = address(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        AudioObjectGetPropertyData(object, &a, 0, nil, &size, &value)
        return value
    }

    private static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String {
        var a = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<CFString>.size)
        guard AudioObjectGetPropertyData(object, &a, 0, nil, &size, &value) == noErr else { return "" }
        return (value?.takeRetainedValue() as String?) ?? ""
    }

    static func name(_ device: AudioDeviceID) -> String {
        string(device, kAudioObjectPropertyName)
    }

    static func device(forUID uid: String) -> AudioDeviceID? {
        ids(system, kAudioHardwarePropertyDevices).first {
            string($0, kAudioDevicePropertyDeviceUID) == uid
        }
    }

    static func defaultDevice(input: Bool) -> AudioDeviceID? {
        let id = ids(system, input ? kAudioHardwarePropertyDefaultInputDevice
                                   : kAudioHardwarePropertyDefaultOutputDevice).first
        return id == kAudioObjectUnknown ? nil : id
    }

    static func setDefault(_ device: AudioDeviceID, input: Bool) {
        var a = address(input ? kAudioHardwarePropertyDefaultInputDevice
                              : kAudioHardwarePropertyDefaultOutputDevice)
        var value = device
        AudioObjectSetPropertyData(system, &a, 0, nil,
                                   UInt32(MemoryLayout<AudioDeviceID>.size), &value)
    }

    private static func inputVolumeAddress(_ device: AudioDeviceID) -> [AudioObjectPropertyAddress] {
        var main = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar,
                                              mScope: kAudioObjectPropertyScopeInput,
                                              mElement: kAudioObjectPropertyElementMain)
        if AudioObjectHasProperty(device, &main) { return [main] }
        // Some devices only expose per-channel volume.
        return [1, 2].map {
            AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar,
                                       mScope: kAudioObjectPropertyScopeInput, mElement: $0)
        }.filter { var a = $0; return AudioObjectHasProperty(device, &a) }
    }

    static func inputVolume(_ device: AudioDeviceID) -> Float? {
        guard var a = inputVolumeAddress(device).first else { return nil }
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(device, &a, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    static func setInputVolume(_ device: AudioDeviceID, _ volume: Float) {
        for var a in inputVolumeAddress(device) {
            var value = Float32(volume)
            AudioObjectSetPropertyData(device, &a, 0, nil, UInt32(MemoryLayout<Float32>.size), &value)
        }
    }

    static func isAggregate(_ device: AudioDeviceID) -> Bool {
        uint32(device, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeAggregate
    }

    private static func hasInput(_ device: AudioDeviceID) -> Bool {
        !ids(device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput).isEmpty
    }

    /// A real microphone to offer as a fix: a headset first, then any
    /// non-virtual input, never the loopback device or an aggregate.
    static func preferredMicrophone(excluding callDevice: AudioDeviceID) -> AudioDeviceID? {
        let candidates = ids(system, kAudioHardwarePropertyDevices).filter {
            $0 != callDevice && hasInput($0) && !isAggregate($0)
                && uint32($0, kAudioDevicePropertyTransportType) != kAudioDeviceTransportTypeVirtual
        }
        return candidates.first {
            uint32($0, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeBluetooth
        } ?? candidates.first {
            uint32($0, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeBuiltIn
        } ?? candidates.first
    }

    /// Processes currently doing audio I/O (macOS 14+ process objects).
    static func runningProcesses() -> [Process] {
        ids(system, kAudioHardwarePropertyProcessObjectList).compactMap { object in
            let runningIn = uint32(object, kAudioProcessPropertyIsRunningInput) != 0
            let runningOut = uint32(object, kAudioProcessPropertyIsRunningOutput) != 0
            guard runningIn || runningOut else { return nil }
            return Process(
                pid: pid_t(bitPattern: uint32(object, kAudioProcessPropertyPID)),
                bundleID: string(object, kAudioProcessPropertyBundleID),
                isRunningOutput: runningOut,
                inputDevices: runningIn
                    ? ids(object, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeInput) : [],
                outputDevices: runningOut
                    ? ids(object, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput) : [])
        }
    }
}
