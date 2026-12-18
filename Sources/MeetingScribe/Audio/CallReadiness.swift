import AppKit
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
        case startMonitor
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
    /// Maximum automatic monitoring boost in dB (Settings).
    var monitorGainDB: Float = 36
    private var timer: Timer?

    /// In-app play-through of the loopback device to the headset.
    private let monitor = CallMonitor()
    private var lastMonitorAttempt = Date.distantPast
    private var monitorError: String?
    private var monitorStarts = 0
    /// Latest automatic action, shown in the checklist ("Kopplade om …").
    @Published private(set) var lastAction: String?

    /// The headset the call should be heard on: the output that was active
    /// before routing to the loopback device. Kept across launches.
    private var headsetUID: String? {
        get { UserDefaults.standard.string(forKey: "callHeadsetUID") }
        set { UserDefaults.standard.set(newValue, forKey: "callHeadsetUID") }
    }

    init() {
        // Quitting with the output still on BlackHole would leave the Mac silent.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.disengage() }
        }
    }

    /// Call mode switched on: route, monitor, and keep it that way.
    func start() {
        engage(initial: true)
        refresh()
        guard timer == nil else { return }
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.engage()
                self?.refresh()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Call mode switched off: stop monitoring and give the output back.
    func stop() {
        timer?.invalidate()
        timer = nil
        disengage()
    }

    // MARK: - Routing

    /// Routes the Mac for a call and keeps it routed: output to the loopback
    /// device, input to the headset's microphone, every microphone at a usable
    /// volume, and the in-app monitor playing the loopback device on the
    /// headset. Runs on every refresh as a watchdog — the output flips back to
    /// AirPods when they reconnect, and the monitor stops when a device changes.
    private func engage(initial: Bool = false) {
        guard let callDevice = AudioDevices.device(forUID: callDeviceUID) else { return }
        let callActive = AudioDevices.runningProcesses().contains {
            $0.bundleID == "com.apple.avconferenced" && $0.isRunningOutput
        }

        if let output = AudioDevices.defaultDevice(input: false), output != callDevice {
            // Whatever the output is now is the headset to monitor on.
            if !AudioDevices.isAggregate(output) {
                headsetUID = AudioDevices.uid(output)
            }
            // During a call macOS keeps the call on its device; switching here
            // would only fight it every second. The checklist shows it red.
            if !callActive {
                if let mic = AudioDevices.microphone(matching: output) {
                    AudioDevices.setDefault(mic, input: true)
                }
                AudioDevices.setDefault(callDevice, input: false)
                CallMonitor.log.notice("route: output was \(AudioDevices.name(output), privacy: .public), set back to \(AudioDevices.name(callDevice), privacy: .public)")
                lastAction = initial ? nil : "Utgången hade bytts till \(AudioDevices.name(output)) – kopplade om till \(AudioDevices.name(callDevice))."
            }
        }
        if initial {
            AudioDevices.raiseMicrophones(below: Self.minInputVolume, to: Self.fixedInputVolume)
        }

        ensureMonitor(callDevice: callDevice)
    }

    private func ensureMonitor(callDevice: AudioDeviceID) {
        guard let headsetUID, AudioDevices.device(forUID: headsetUID) != nil else {
            monitor.stop()
            return
        }
        // Someone else (tools/call/start.command) already plays it: don't double up.
        if !monitor.isRunning, externalMonitor(callDevice: callDevice) != nil { return }
        let current = monitor.isRunning && monitor.headsetUID == headsetUID
            && monitor.loopbackUID == callDeviceUID
        guard !current, Date().timeIntervalSince(lastMonitorAttempt) > 2 else { return }
        lastMonitorAttempt = Date()
        monitorStarts += 1
        CallMonitor.log.notice("monitor: (re)start #\(self.monitorStarts, privacy: .public), was running=\(self.monitor.isRunning, privacy: .public)")
        do {
            try monitor.start(loopbackUID: callDeviceUID, headsetUID: headsetUID, gainDB: monitorGainDB)
            monitorError = nil
        } catch {
            monitorError = error.localizedDescription
            CallMonitor.log.error("monitor: start failed: \(String(describing: error), privacy: .public)")
        }
    }

    private func externalMonitor(callDevice: AudioDeviceID) -> AudioDevices.Process? {
        AudioDevices.runningProcesses().first { p in
            p.pid != getpid() && p.inputDevices.contains(callDevice)
                && p.outputDevices.contains(where: { $0 != callDevice })
        }
    }

    private func disengage() {
        monitor.stop()
        lastAction = nil
        guard let callDevice = AudioDevices.device(forUID: callDeviceUID),
              AudioDevices.defaultDevice(input: false) == callDevice,
              let headsetUID, let headset = AudioDevices.device(forUID: headsetUID)
        else { return }
        AudioDevices.setDefault(headset, input: false)
    }

    /// One-line description of the current routing, for diagnostics files.
    func routingSnapshot() -> String {
        let out = AudioDevices.defaultDevice(input: false).map(AudioDevices.name) ?? "none"
        let inp = AudioDevices.defaultDevice(input: true).map(AudioDevices.name) ?? "none"
        let procs = AudioDevices.runningProcesses().map { p in
            "\(p.label)[in:\(p.inputDevices.map(AudioDevices.name)) out:\(p.outputDevices.map(AudioDevices.name))]"
        }.joined(separator: " ")
        return "output=\(out) input=\(inp) monitor=\(monitor.isRunning) restarts=\(monitorStarts) procs: \(procs)"
    }

    /// Restart monitoring with a new gain (Settings).
    func restartMonitor() {
        guard timer != nil else { return }
        monitor.stop()
        lastMonitorAttempt = .distantPast
        if let callDevice = AudioDevices.device(forUID: callDeviceUID) {
            ensureMonitor(callDevice: callDevice)
        }
    }

    func apply(_ fix: Fix) {
        switch fix {
        case .setOutputToCallDevice:
            if let id = AudioDevices.device(forUID: callDeviceUID) {
                AudioDevices.setDefault(id, input: false)
            }
        case .startMonitor:
            restartMonitor()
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
        if monitor.isRunning, let headsetUID, let headset = AudioDevices.device(forUID: headsetUID) {
            result.append(Check(id: "monitor", status: .ok,
                                title: "Medhörning: \(AudioDevices.name(headset))",
                                detail: "MeetingScribe spelar upp samtalet i dina hörlurar.", fix: nil))
        } else if let external = externalMonitor(callDevice: callDevice) {
            let to = external.outputDevices.filter { $0 != callDevice }.map(AudioDevices.name)
            result.append(Check(id: "monitor", status: .ok,
                                title: "Medhörning: \(to.joined(separator: ", "))",
                                detail: "Du hör motparten via \(external.label).", fix: nil))
        } else {
            let reason = headsetUID.flatMap(AudioDevices.device(forUID:)) == nil
                ? "Anslut hörlurarna och välj dem som utgång – då startar medhörningen."
                : (monitorError ?? "Medhörningen startar om automatiskt.")
            result.append(Check(id: "monitor", status: .warning, title: "Ingen medhörning",
                                detail: reason, fix: .startMonitor))
        }
        if let lastAction {
            result.append(Check(id: "action", status: .ok, title: "Automatisk omkoppling",
                                detail: lastAction, fix: nil, isInfo: true))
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
            // Video › Mikrofon) decides what – and how loud – the other side hears.
            let callMics: [AudioDeviceID]
            switch Self.classifyCallMicrophone(inputs: call.inputDevices, outputs: call.outputDevices,
                                               callDevice: callDevice, isAggregate: AudioDevices.isAggregate) {
            case .loopback(let device):
                // The Phone app can pick BlackHole as its mic once BlackHole is the
                // output. The call then sends its own playback back, echo
                // cancellation removes it and the other side hears silence –
                // while the recording, which reads the system input, sounds fine.
                result.append(Check(
                    id: "callmic", status: .problem,
                    title: "Samtalets mikrofon: \(AudioDevices.name(device)) – motparten hör dig inte",
                    detail: "Välj din headset-mikrofon i Telefon-appen › Video › Mikrofon.",
                    fix: nil, alwaysShow: true))
                callMics = []
            case .none:
                result.append(Check(
                    id: "callmic", status: .warning,
                    title: "Samtalet läser ingen mikrofon",
                    detail: "Motparten hör dig inte, om du inte själv har stängt av mikrofonen i samtalet.",
                    fix: nil, alwaysShow: true))
                callMics = []
            case .microphones(let mics):
                callMics = mics
            }
            let micNames = callMics.map(AudioDevices.name).joined(separator: ", ")
            let lowMic = callMics.first {
                (AudioDevices.inputVolume($0) ?? 1) < Self.minInputVolume
            }
            if callMics.isEmpty {
                // Reported above.
            } else if let lowMic {
                let volume = Int(((AudioDevices.inputVolume(lowMic) ?? 0) * 100).rounded())
                result.append(Check(
                    id: "callmic", status: .warning,
                    title: "Samtalets mikrofon: \(AudioDevices.name(lowMic)), volym \(volume) %",
                    detail: "Motparten hör dig svagt.", fix: .raiseInputVolume(lowMic), alwaysShow: true))
            } else {
                result.append(Check(
                    id: "callmic", status: .ok,
                    title: "Samtalets mikrofon: \(micNames)",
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

    enum CallMicrophone: Equatable {
        /// Real microphones the call reads (never the loopback device).
        case microphones([AudioDeviceID])
        /// The call reads only the loopback device: the other side hears the
        /// call's own playback (cancelled to silence), not you.
        case loopback(AudioDeviceID)
        /// The call reads no input at all.
        case none
    }

    /// Which microphone the call daemon reads. Pure, so the self-test can cover it.
    nonisolated static func classifyCallMicrophone(
        inputs: [AudioDeviceID], outputs: [AudioDeviceID], callDevice: AudioDeviceID,
        isAggregate: (AudioDeviceID) -> Bool
    ) -> CallMicrophone {
        let mics = inputs.filter { $0 != callDevice && !outputs.contains($0) && !isAggregate($0) }
        if !mics.isEmpty { return .microphones(mics) }
        if inputs.contains(callDevice) { return .loopback(callDevice) }
        // An aggregate may or may not hold a mic; name it rather than guess.
        let aggregates = inputs.filter { !outputs.contains($0) && isAggregate($0) }
        return aggregates.isEmpty ? .none : .microphones(aggregates)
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

    static func uid(_ device: AudioDeviceID) -> String {
        string(device, kAudioDevicePropertyDeviceUID)
    }

    /// The microphone belonging to an output device: the device itself if it
    /// has input streams, else an input device with the same name (AirPods
    /// show up as two devices).
    static func microphone(matching output: AudioDeviceID) -> AudioDeviceID? {
        if hasInput(output) { return output }
        let target = name(output)
        return ids(system, kAudioHardwarePropertyDevices).first {
            $0 != output && name($0) == target && hasInput($0)
        }
    }

    /// Raises every real microphone (not virtual, not aggregate) below `minimum`.
    static func raiseMicrophones(below minimum: Float, to target: Float) {
        for device in ids(system, kAudioHardwarePropertyDevices) where hasInput(device) {
            let transport = uint32(device, kAudioDevicePropertyTransportType)
            guard transport != kAudioDeviceTransportTypeVirtual,
                  transport != kAudioDeviceTransportTypeAggregate,
                  let volume = inputVolume(device), volume < minimum else { continue }
            setInputVolume(device, target)
        }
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
