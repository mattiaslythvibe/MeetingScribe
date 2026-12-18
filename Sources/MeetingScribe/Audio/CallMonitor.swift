import AVFoundation
import CoreAudio
import os

/// Plays the loopback device (BlackHole) on the headset so you hear a call
/// that is routed into BlackHole for recording — the in-app version of
/// `tools/call/call-monitor`.
///
/// Automatic gain, up to a maximum (Settings, default +36 dB), with a soft
/// limiter: a call reaches BlackHole around -50 dBFS, macOS ducks this playback
/// while the call uses the headset's own microphone, and the volume keys
/// control BlackHole rather than the headset while BlackHole is the output.
final class CallMonitor: @unchecked Sendable {

    static let log = Logger(subsystem: "se.gradientvibe.meetingscribe", category: "callmode")

    private let lock = NSLock()
    private var reader: HALUnit?
    private var writer: HALUnit?
    private let ring = StereoRing(frames: 48_000)

    private(set) var loopbackUID = ""
    private(set) var headsetUID = ""
    private var gain: Float = 1

    var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return (reader?.isRunning ?? false) && (writer?.isRunning ?? false)
    }

    /// Both sides use a bare HAL unit pinned to one device, never AVAudioEngine.
    /// An engine's input node opens the *default* devices as an aggregate – the
    /// AirPods mic once call mode has made it the system input – and often
    /// refuses the switch to BlackHole ('nope'); its output node keeps falling
    /// back to the default output. Each restart on the AirPods makes macOS take
    /// them over as the output, the watchdog routes back to BlackHole, the
    /// engines reconfigure and restart, and the Mac flips output every second.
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

        let ring = self.ring
        let reader = try HALUnit(device: input, direction: .input, channels: 2) { l, r, n in
            ring.write(l, r, n)
        }
        let agc = AutoGain(maxGain: gain, sampleRate: Float(reader.sampleRate))
        let writer = try HALUnit(device: output, direction: .output, channels: 2,
                                 sampleRate: reader.sampleRate) { l, r, n in
            ring.read(l, r, n)
            let gain = agc.gain(forBlock: l, r, n)
            for i in 0..<n {
                l[i] = softLimit(l[i] * gain)
                r[i] = softLimit(r[i] * gain)
            }
        }
        do {
            try reader.start()
            try writer.start()
        } catch {
            Self.log.error("monitor: start failed: \(String(describing: error), privacy: .public)")
            reader.stop(); writer.stop()
            throw error
        }
        Self.log.notice("monitor: started \(loopbackUID, privacy: .public) -> \(headsetUID, privacy: .public)")

        lock.lock()
        self.reader = reader
        self.writer = writer
        lock.unlock()
    }

    func stop() {
        lock.lock()
        let reader = self.reader, writer = self.writer
        self.reader = nil
        self.writer = nil
        lock.unlock()
        reader?.stop()
        writer?.stop()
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

/// A bare HAL output unit pinned to one device, for input or output only, with
/// non-interleaved stereo Float32 on the app side. Unlike AVAudioEngine it never
/// opens or follows the default devices.
private final class HALUnit: @unchecked Sendable {
    enum Direction { case input, output }
    typealias Block = (UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>, Int) -> Void

    private var unit: AudioUnit?
    private let device: AudioDeviceID
    private let direction: Direction
    private let channels: Int
    private let block: Block
    let sampleRate: Double
    private var left = [Float](repeating: 0, count: 8192)
    private var right = [Float](repeating: 0, count: 8192)

    /// `sampleRate` nil: use the device's own rate.
    init(device: AudioDeviceID, direction: Direction, channels: Int,
         sampleRate: Double? = nil, block: @escaping Block) throws {
        self.device = device
        self.direction = direction
        self.block = block
        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &desc) else {
            throw DeviceCapture.CaptureError.cannotSelectDevice(-1)
        }
        var made: AudioUnit?
        try Self.check(AudioComponentInstanceNew(component, &made))
        guard let unit = made else { throw DeviceCapture.CaptureError.cannotSelectDevice(-1) }
        self.unit = unit

        // Element 1 is the input side, element 0 the output side.
        var inOn: UInt32 = direction == .input ? 1 : 0
        var outOn: UInt32 = direction == .output ? 1 : 0
        try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO,
                                            kAudioUnitScope_Input, 1, &inOn, 4))
        try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO,
                                            kAudioUnitScope_Output, 0, &outOn, 4))
        var id = device
        try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                                            kAudioUnitScope_Global, 0, &id, 4))

        // The device-facing side carries the hardware format.
        var hardware = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let hardwareScope = direction == .input ? kAudioUnitScope_Input : kAudioUnitScope_Output
        let element: AudioUnitElement = direction == .input ? 1 : 0
        try Self.check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat,
                                            hardwareScope, element, &hardware, &size))
        let rate = sampleRate ?? (hardware.mSampleRate > 0 ? hardware.mSampleRate : 48_000)
        self.sampleRate = rate
        // Input: take one or two channels from the device. Output: always stereo.
        self.channels = direction == .input
            ? max(1, min(channels, Int(hardware.mChannelsPerFrame))) : channels

        var client = AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: UInt32(self.channels), mBitsPerChannel: 32, mReserved: 0)
        let clientScope = direction == .input ? kAudioUnitScope_Output : kAudioUnitScope_Input
        try Self.check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat,
                                            clientScope, element, &client, size))

        var callback = AURenderCallbackStruct(
            inputProc: { refCon, flags, time, bus, frames, data in
                let me = Unmanaged<HALUnit>.fromOpaque(refCon).takeUnretainedValue()
                return me.direction == .input
                    ? me.pull(flags, time, bus, frames)
                    : me.fill(frames, data)
            },
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        try Self.check(AudioUnitSetProperty(
            unit, direction == .input ? kAudioOutputUnitProperty_SetInputCallback
                                      : kAudioUnitProperty_SetRenderCallback,
            direction == .input ? kAudioUnitScope_Global : kAudioUnitScope_Input, 0,
            &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)))
        try Self.check(AudioUnitInitialize(unit))
    }

    func start() throws {
        guard let unit else { return }
        try Self.check(AudioOutputUnitStart(unit))
    }

    /// Running, and the device is still there (AirPods can go away).
    var isRunning: Bool {
        guard let unit else { return false }
        var running: UInt32 = 0
        var size = UInt32(4)
        guard AudioUnitGetProperty(unit, kAudioOutputUnitProperty_IsRunning,
                                   kAudioUnitScope_Global, 0, &running, &size) == noErr,
              running != 0 else { return false }
        var alive: UInt32 = 0
        var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsAlive,
                                           mScope: kAudioObjectPropertyScopeGlobal,
                                           mElement: kAudioObjectPropertyElementMain)
        size = 4
        return AudioObjectGetPropertyData(device, &a, 0, nil, &size, &alive) == noErr && alive != 0
    }

    func stop() {
        guard let unit else { return }
        self.unit = nil
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
    }

    /// Input callback: render the device's audio into our buffers, hand it on.
    private func pull(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                      _ time: UnsafePointer<AudioTimeStamp>, _ bus: UInt32,
                      _ frames: UInt32) -> OSStatus {
        guard let unit, Int(frames) <= left.count else { return noErr }
        let n = Int(frames)
        return left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in
                guard let lp = l.baseAddress, let rp = r.baseAddress else { return noErr }
                let list = AudioBufferList.allocate(maximumBuffers: channels)
                defer { list.unsafeMutablePointer.deallocate() }
                list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(n * 4), mData: lp)
                if channels > 1 {
                    list[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(n * 4), mData: rp)
                }
                let status = AudioUnitRender(unit, flags, time, bus, frames, list.unsafeMutablePointer)
                guard status == noErr else { return status }
                if channels == 1 { rp.update(from: lp, count: n) }
                block(lp, rp, n)
                return noErr
            }
        }
    }

    /// Render callback: let the block fill the device's buffers.
    private func fill(_ frames: UInt32, _ data: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
        guard let data else { return noErr }
        let buffers = UnsafeMutableAudioBufferListPointer(data)
        guard let l = buffers[0].mData?.assumingMemoryBound(to: Float.self),
              let r = (buffers.count > 1 ? buffers[1] : buffers[0]).mData?
                .assumingMemoryBound(to: Float.self) else { return noErr }
        block(l, r, Int(frames))
        return noErr
    }

    private static func check(_ status: OSStatus) throws {
        guard status == noErr else { throw DeviceCapture.CaptureError.cannotSelectDevice(status) }
    }

    deinit { stop() }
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
