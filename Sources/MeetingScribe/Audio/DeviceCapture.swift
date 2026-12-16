import AVFoundation
import CoreAudio

/// Records one Core Audio input device (e.g. BlackHole 2ch) straight to a file.
///
/// Used by call mode: a phone call played by `avconferenced` cannot be reached
/// through ScreenCaptureKit, and anything that re-plays it on the headset is
/// ducked by the call's voice processing. Reading the loopback device's input
/// side gets the far end at full level.
///
/// The file is kept on the host clock — the same clock ScreenCaptureKit's
/// presentation timestamps use — by padding silence whenever the device
/// delivers less audio than the time that has passed (an engine restart after
/// a device change, a dropped buffer). That keeps the call track aligned with
/// the microphone track for the whole recording.
final class DeviceCapture: @unchecked Sendable {

    enum CaptureError: LocalizedError {
        case deviceNotFound(String)
        case cannotSelectDevice(OSStatus)

        var errorDescription: String? {
            switch self {
            case .deviceNotFound(let uid):
                return "Hittar inte ljudenheten för samtalsläget (\(uid)). Är BlackHole 2ch installerat?"
            case .cannotSelectDevice(let status):
                return "Kunde inte välja ljudenheten för samtalsläget (fel \(status))."
            }
        }
    }

    private let deviceUID: String
    private let url: URL
    private let lock = NSLock()

    private var engine: AVAudioEngine?
    private var file: AVAudioFile?
    private var firstHostSeconds: Double?
    private var framesWritten: AVAudioFramePosition = 0
    private var stopped = false
    private var configObserver: NSObjectProtocol?
    private var engineStartedAt = Date.distantPast
    private var restartPending = false

    /// Gaps shorter than this are left alone (10 ms at 48 kHz) so ordinary
    /// buffer jitter never inserts clicks.
    private let gapTolerance: AVAudioFramePosition = 480

    var onError: ((Error) -> Void)?
    /// RMS of the incoming call audio, 0...1 on the same scale as the mic meter.
    var onLevel: ((Float) -> Void)?

    /// Counters for the headless capture test.
    private(set) var tapCount = 0
    private(set) var restartCount = 0
    private(set) var lastFormat = ""
    var diagnostics: String {
        lock.lock(); defer { lock.unlock() }
        return "taps=\(tapCount) restarts=\(restartCount) frames=\(framesWritten) format=\(lastFormat)"
    }

    init(deviceUID: String, url: URL) {
        self.deviceUID = deviceUID
        self.url = url
    }

    static func deviceID(forUID uid: String) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var cfUID = uid as CFString
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafePointer(to: &cfUID) { uidPointer in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                       UInt32(MemoryLayout<CFString>.size), uidPointer,
                                       &size, &device)
        }
        guard status == noErr, device != kAudioObjectUnknown else { return nil }
        return device
    }

    // MARK: - Lifecycle

    func start() throws {
        try startEngine()
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil
        ) { [weak self] note in
            guard let self, let changed = note.object as? AVAudioEngine,
                  changed === self.currentEngine() else { return }
            // Selecting the device on a fresh engine posts a configuration
            // change of its own; restarting on that would loop forever.
            if Date().timeIntervalSince(self.engineStartedAt) < 2, changed.isRunning { return }
            self.restart()
        }
    }

    /// - Returns: host-clock seconds of the first sample, if anything arrived.
    func stop() -> Double? {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        lock.lock()
        stopped = true
        let engine = self.engine
        self.engine = nil
        lock.unlock()

        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()

        lock.lock()
        defer { lock.unlock() }
        file = nil
        return firstHostSeconds
    }

    // MARK: - Engine

    private func currentEngine() -> AVAudioEngine? {
        lock.lock()
        defer { lock.unlock() }
        return engine
    }

    private func startEngine() throws {
        guard let deviceID = Self.deviceID(forUID: deviceUID) else {
            throw CaptureError.deviceNotFound(deviceUID)
        }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        guard let unit = input.audioUnit else { throw CaptureError.cannotSelectDevice(-1) }
        var device = deviceID
        let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                                          kAudioUnitScope_Global, 0, &device,
                                          UInt32(MemoryLayout<AudioDeviceID>.size))
        guard status == noErr else { throw CaptureError.cannotSelectDevice(status) }

        // After switching device the node's output format can still describe
        // the previous default input (e.g. a 1-channel mic); build the tap
        // format from the selected device's own hardware format instead.
        let hardware = input.inputFormat(forBus: 0)
        let format = AVAudioFormat(standardFormatWithSampleRate: hardware.sampleRate,
                                   channels: max(1, hardware.channelCount))
            ?? input.outputFormat(forBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, time in
            self?.write(buffer, at: time)
        }
        lastFormat = "\(format.channelCount)ch \(Int(format.sampleRate))Hz dev=\(deviceID)"
        try engine.start()

        lock.lock()
        self.engine = engine
        engineStartedAt = Date()
        restartPending = false
        lock.unlock()
    }

    private func restart() {
        lock.lock()
        if restartPending { lock.unlock(); return }
        restartPending = true
        restartCount += 1
        let old = engine
        engine = nil
        let isStopped = stopped
        lock.unlock()
        old?.inputNode.removeTap(onBus: 0)
        old?.stop()
        guard !isStopped else { return }

        // The device may still be settling; retry briefly before giving up.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            do {
                try self.startEngine()
            } catch {
                self.onError?(error)
            }
        }
    }

    // MARK: - Writing

    private func write(_ buffer: AVAudioPCMBuffer, at time: AVAudioTime) {
        lock.lock()
        defer { lock.unlock() }
        tapCount += 1
        guard !stopped, buffer.frameLength > 0 else { return }

        do {
            if file == nil {
                file = try AVAudioFile(forWriting: url, settings: buffer.format.settings,
                                       commonFormat: .pcmFormatFloat32, interleaved: false)
            }
            guard let file else { return }

            // Some devices hand the tap no host time; the callback runs right
            // after the buffer arrives, so "now" is a close enough stand-in.
            let hostTime = time.isHostTimeValid ? time.hostTime : mach_absolute_time()
            do {
                let hostSeconds = AVAudioTime.seconds(forHostTime: hostTime)
                if let first = firstHostSeconds {
                    let expected = AVAudioFramePosition(
                        ((hostSeconds - first) * buffer.format.sampleRate).rounded())
                    let gap = expected - framesWritten
                    if gap > gapTolerance {
                        try writeSilence(frames: gap, format: buffer.format, to: file)
                    }
                } else {
                    firstHostSeconds = hostSeconds
                }
            }

            try file.write(from: buffer)
            framesWritten += AVAudioFramePosition(buffer.frameLength)
            if let onLevel, let data = buffer.floatChannelData?[0] {
                let count = Int(buffer.frameLength)
                var sum: Float = 0
                for i in 0..<count { sum += data[i] * data[i] }
                let db = 20 * log10(max((sum / Float(count)).squareRoot(), 1e-9))
                onLevel(Self.meterLevel(db: db))
            }
        } catch {
            onError?(error)
        }
    }

    /// Maps a buffer's RMS in dBFS onto the 0...1 meter.
    ///
    /// The far end of a call reaches the loopback device very quietly — speech
    /// at around -55 dBFS is normal (the mixer levels it up afterwards) — so
    /// the mic meter's -50...0 dB range would leave this meter at zero for the
    /// whole call. Use -75...-15 dB instead: silence on BlackHole sits below
    /// -80 dB, quiet call speech lands at about a third, loud speech near full.
    static func meterLevel(db: Float) -> Float {
        max(0, min(1, (db + 75) / 60))
    }

    private func writeSilence(frames: AVAudioFramePosition, format: AVAudioFormat,
                              to file: AVAudioFile) throws {
        var remaining = frames
        let chunk: AVAudioFrameCount = 4800
        guard let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else { return }
        while remaining > 0 {
            let count = AVAudioFrameCount(min(remaining, AVAudioFramePosition(chunk)))
            silence.frameLength = count
            if let data = silence.floatChannelData {
                for c in 0..<Int(format.channelCount) {
                    data[c].update(repeating: 0, count: Int(count))
                }
            }
            try file.write(from: silence)
            framesWritten += AVAudioFramePosition(count)
            remaining -= AVAudioFramePosition(count)
        }
    }
}
