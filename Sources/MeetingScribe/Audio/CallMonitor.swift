import AVFoundation
import CoreAudio

/// Plays the loopback device (BlackHole) on the headset so you hear a call
/// that is routed into BlackHole for recording — the in-app version of
/// `tools/call/call-monitor`.
///
/// Automatic gain, up to a maximum (Settings, default +36 dB), with a soft
/// limiter: a call reaches BlackHole around -50 dBFS, macOS ducks this playback
/// while the call uses the headset's own microphone, and the volume keys
/// control BlackHole rather than the headset while BlackHole is the output.
final class CallMonitor: @unchecked Sendable {

    private let lock = NSLock()
    private var inEngine: AVAudioEngine?
    private var outEngine: AVAudioEngine?
    private var startedAt = Date.distantPast
    private let ring = StereoRing(frames: 48_000)
    private var observer: NSObjectProtocol?

    private(set) var loopbackUID = ""
    private(set) var headsetUID = ""
    private var gain: Float = 1

    var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return (inEngine?.isRunning ?? false) && (outEngine?.isRunning ?? false)
    }

    func start(loopbackUID: String, headsetUID: String, gainDB: Float) throws {
        stop()
        lock.lock()
        self.loopbackUID = loopbackUID
        self.headsetUID = headsetUID
        gain = powf(10, gainDB / 20)
        lock.unlock()

        guard let input = DeviceCapture.deviceID(forUID: loopbackUID) else {
            throw DeviceCapture.CaptureError.deviceNotFound(loopbackUID)
        }
        guard let output = DeviceCapture.deviceID(forUID: headsetUID) else {
            throw DeviceCapture.CaptureError.deviceNotFound(headsetUID)
        }

        let ie = AVAudioEngine()
        try select(input, on: ie.inputNode.audioUnit)
        let hardware = ie.inputNode.inputFormat(forBus: 0)
        guard let tapFormat = AVAudioFormat(standardFormatWithSampleRate: hardware.sampleRate,
                                            channels: max(1, hardware.channelCount)),
              let playFormat = AVAudioFormat(standardFormatWithSampleRate: hardware.sampleRate,
                                             channels: 2)
        else { throw DeviceCapture.CaptureError.cannotSelectDevice(-1) }
        let ring = self.ring
        ie.inputNode.installTap(onBus: 0, bufferSize: 256, format: tapFormat) { buffer, _ in
            guard let ch = buffer.floatChannelData else { return }
            let right = buffer.format.channelCount > 1 ? ch[1] : ch[0]
            ring.write(ch[0], right, Int(buffer.frameLength))
        }

        let oe = AVAudioEngine()
        try select(output, on: oe.outputNode.audioUnit)
        let maxGain = self.gain
        let agc = AutoGain(maxGain: maxGain, sampleRate: Float(playFormat.sampleRate))
        let source = AVAudioSourceNode(format: playFormat) { _, _, frames, list -> OSStatus in
            let buffers = UnsafeMutableAudioBufferListPointer(list)
            guard let l = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                  let r = (buffers.count > 1 ? buffers[1] : buffers[0]).mData?
                    .assumingMemoryBound(to: Float.self) else { return noErr }
            let n = Int(frames)
            ring.read(l, r, n)
            let gain = agc.gain(forBlock: l, r, n)
            for i in 0..<n {
                l[i] = softLimit(l[i] * gain)
                if r != l { r[i] = softLimit(r[i] * gain) }
            }
            return noErr
        }
        oe.attach(source)
        oe.connect(source, to: oe.mainMixerNode, format: playFormat)

        try ie.start()
        do { try oe.start() } catch { ie.stop(); throw error }

        lock.lock()
        inEngine = ie
        outEngine = oe
        startedAt = Date()
        lock.unlock()

        // A device switching profile (AirPods going into call mode) stops the
        // engines; the owner's watchdog notices via isRunning and restarts us.
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil
        ) { [weak self] note in
            guard let self, let engine = note.object as? AVAudioEngine else { return }
            self.lock.lock()
            let ours = engine === self.inEngine || engine === self.outEngine
            let settling = Date().timeIntervalSince(self.startedAt) < 2
            self.lock.unlock()
            // Selecting devices on fresh engines posts changes of its own.
            if ours, !settling { engine.stop() }
        }
    }

    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        lock.lock()
        let ie = inEngine, oe = outEngine
        inEngine = nil
        outEngine = nil
        lock.unlock()
        ie?.inputNode.removeTap(onBus: 0)
        ie?.stop()
        oe?.stop()
    }

    private func select(_ device: AudioDeviceID, on unit: AudioUnit?) throws {
        guard let unit else { throw DeviceCapture.CaptureError.cannotSelectDevice(-1) }
        var id = device
        let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                                          kAudioUnitScope_Global, 0, &id,
                                          UInt32(MemoryLayout<AudioDeviceID>.size))
        guard status == noErr else { throw DeviceCapture.CaptureError.cannotSelectDevice(status) }
    }
}

/// Slow automatic gain: follows the recent peak (about 2 s memory) and aims it
/// at -9 dBFS, never above `maxGain`. Falls quickly when the call gets louder,
/// rises slowly, and holds during silence so pauses are not pumped up.
private final class AutoGain: @unchecked Sendable {
    private let maxGain: Float
    private let decay: Float
    private var envelope: Float = 0
    private var current: Float = 1
    private let target: Float = 0.35

    init(maxGain: Float, sampleRate: Float) {
        self.maxGain = maxGain
        decay = powf(0.001, 1 / (2 * sampleRate))  // -60 dB over ~2 s
    }

    func gain(forBlock l: UnsafePointer<Float>, _ r: UnsafePointer<Float>, _ n: Int) -> Float {
        var peak: Float = 0
        for i in 0..<n { peak = max(peak, abs(l[i]), abs(r[i])) }
        envelope = max(peak, envelope * powf(decay, Float(n)))
        // Below about -75 dBFS there is nothing to follow: keep the gain.
        if envelope > 0.0002 {
            let desired = min(maxGain, max(1, target / envelope))
            let step: Float = desired < current ? 0.5 : 0.02
            current += (desired - current) * step
        }
        return current
    }
}

/// Linear up to 0.5, then a tanh curve towards 1.0 — no hard clipping.
@inline(__always) private func softLimit(_ x: Float) -> Float {
    let a = abs(x)
    if a <= 0.5 { return x }
    return (x < 0 ? -1 : 1) * (0.5 + 0.5 * tanhf((a - 0.5) / 0.5))
}

/// Interleaved stereo ring buffer, guarded by a lock; keeps latency below ~150 ms.
private final class StereoRing: @unchecked Sendable {
    private var buffer: [Float]
    private var readIndex = 0
    private var writeIndex = 0
    private var count = 0
    private let capacity: Int
    private let lock = NSLock()

    init(frames: Int) {
        capacity = frames * 2
        buffer = [Float](repeating: 0, count: capacity)
    }

    func write(_ l: UnsafePointer<Float>, _ r: UnsafePointer<Float>, _ n: Int) {
        lock.lock(); defer { lock.unlock() }
        for i in 0..<n {
            buffer[writeIndex] = l[i]
            buffer[writeIndex + 1] = r[i]
            writeIndex = (writeIndex + 2) % capacity
            if count < capacity { count += 2 } else { readIndex = (readIndex + 2) % capacity }
        }
    }

    func read(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ n: Int) {
        lock.lock(); defer { lock.unlock() }
        let maxKeep = 2 * 7200
        if count > maxKeep {
            let drop = count - maxKeep
            readIndex = (readIndex + drop) % capacity
            count -= drop
        }
        for i in 0..<n {
            if count >= 2 {
                l[i] = buffer[readIndex]
                r[i] = buffer[readIndex + 1]
                readIndex = (readIndex + 2) % capacity
                count -= 2
            } else {
                l[i] = 0
                r[i] = 0
            }
        }
    }
}
