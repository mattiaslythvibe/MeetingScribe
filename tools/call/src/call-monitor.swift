// call-monitor: plays a loopback device (BlackHole 2ch) on your headset, so you
// hear a call that is routed into BlackHole for recording.
//
//   call-monitor <headset output UID> [--gain <dB>] [--input <loopback UID>] [-v]
//
// The gain (default +12 dB, soft-limited) is there because macOS ducks this
// playback while the call itself uses the headset's microphone, and the volume
// keys control BlackHole — not the headset — while BlackHole is the output.
import AVFoundation
import CoreAudio
import Foundation

setlinebuf(stdout)
var rawArgs = Array(CommandLine.arguments.dropFirst())
var inUID = "BlackHole2ch_UID"
if let i = rawArgs.firstIndex(of: "--input"), i + 1 < rawArgs.count {
  inUID = rawArgs[i + 1]; rawArgs.removeSubrange(i...(i + 1))
}
var gainDB: Float = 12
if let i = rawArgs.firstIndex(of: "--gain"), i + 1 < rawArgs.count, let g = Float(rawArgs[i + 1]) {
  gainDB = g; rawArgs.removeSubrange(i...(i + 1))
}
let args = rawArgs.filter { $0 != "-v" }
guard let outUID = args.first else {
  print("usage: call-monitor <headset output UID> [--gain <dB>] [--input <loopback UID>] [-v]"); exit(1)
}
let gain = powf(10, gainDB / 20)
/// Soft limiter: linear up to 0.5, then a tanh curve towards 1.0 – no hard clipping.
@inline(__always) func soft(_ x: Float) -> Float {
  let a = abs(x); if a <= 0.5 { return x }
  return (x < 0 ? -1 : 1) * (0.5 + 0.5 * tanhf((a - 0.5) / 0.5))
}
let verbose = CommandLine.arguments.contains("-v")

func deviceID(_ uid: String) -> AudioDeviceID? {
  var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
  var s: UInt32 = 0; AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &s)
  var ids = [AudioObjectID](repeating: 0, count: Int(s)/4); AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &s, &ids)
  for d in ids {
    var p = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var sz = UInt32(MemoryLayout<CFString>.size); var v: Unmanaged<CFString>? = nil
    AudioObjectGetPropertyData(d, &p, 0, nil, &sz, &v)
    if (v?.takeRetainedValue() as String?) == uid { return d } }
  return nil }

func setDevice(_ unit: AudioUnit?, _ id: AudioDeviceID) -> OSStatus {
  var dev = id
  return AudioUnitSetProperty(unit!, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &dev, 4) }

// Simple stereo ring buffer (interleaved), guarded by a lock.
final class Ring {
  var buf: [Float]; var r = 0; var w = 0; var count = 0; let cap: Int; let lock = NSLock()
  init(frames: Int) { cap = frames * 2; buf = [Float](repeating: 0, count: cap) }
  func write(_ l: UnsafePointer<Float>, _ rr: UnsafePointer<Float>, _ n: Int) {
    lock.lock(); defer { lock.unlock() }
    for i in 0..<n { buf[w] = l[i]; buf[w+1] = rr[i]; w = (w + 2) % cap
      if count < cap { count += 2 } else { r = (r + 2) % cap } } }
  func read(_ l: UnsafeMutablePointer<Float>, _ rr: UnsafeMutablePointer<Float>, _ n: Int) {
    lock.lock(); defer { lock.unlock() }
    // Keep latency down: drop anything beyond ~150 ms
    let maxKeep = 2 * 7200
    if count > maxKeep { let drop = count - maxKeep; r = (r + drop) % cap; count -= drop }
    for i in 0..<n { if count >= 2 { l[i] = buf[r]; rr[i] = buf[r+1]; r = (r + 2) % cap; count -= 2 } else { l[i] = 0; rr[i] = 0 } } }
}

let ring = Ring(frames: 48000)
var inEngine: AVAudioEngine?
var outEngine: AVAudioEngine?
var peak: Float = 0
var lastStart = Date.distantPast
var pending = false

func start() {
  pending = false; lastStart = Date()
  inEngine?.stop(); outEngine?.stop()
  guard let inID = deviceID(inUID) else { print("Loopback device \(inUID) not found"); return }
  guard let outID = deviceID(outUID) else { print("Output \(outUID) not found – waiting..."); return }

  let ie = AVAudioEngine()
  let st1 = setDevice(ie.inputNode.audioUnit, inID)
  let inFmt = ie.inputNode.outputFormat(forBus: 0)
  let fmt = AVAudioFormat(standardFormatWithSampleRate: inFmt.sampleRate, channels: 2)!
  ie.inputNode.installTap(onBus: 0, bufferSize: 256, format: inFmt) { b, _ in
    guard let ch = b.floatChannelData else { return }
    let n = Int(b.frameLength); let r = b.format.channelCount > 1 ? ch[1] : ch[0]
    ring.write(ch[0], r, n)
    if verbose { for i in 0..<n { peak = max(peak, abs(ch[0][i])) } } }

  let oe = AVAudioEngine()
  let st2 = setDevice(oe.outputNode.audioUnit, outID)
  let src = AVAudioSourceNode(format: fmt) { _, _, frames, abl -> OSStatus in
    let list = UnsafeMutableAudioBufferListPointer(abl)
    let l = list[0].mData!.assumingMemoryBound(to: Float.self)
    let r = (list.count > 1 ? list[1] : list[0]).mData!.assumingMemoryBound(to: Float.self)
    ring.read(l, r, Int(frames))
    for i in 0..<Int(frames) { l[i] = soft(l[i] * gain); r[i] = soft(r[i] * gain) }
    return noErr }
  oe.attach(src); oe.connect(src, to: oe.mainMixerNode, format: fmt)
  do { try ie.start(); try oe.start()
    print("Monitoring: loopback (\(Int(inFmt.sampleRate)) Hz) → \(outUID), gain \(Int(gainDB)) dB  [status \(st1),\(st2)]")
  } catch { print("Could not start: \(error)") }
  inEngine = ie; outEngine = oe
}

// Restart when devices change (e.g. AirPods switching to their call profile)
func scheduleRestart(_ why: String) {
  if pending || Date().timeIntervalSince(lastStart) < 2 { return }
  pending = true; print("\(why) – restarting")
  DispatchQueue.main.asyncAfter(deadline: .now() + 1) { start() } }
NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { _ in
  scheduleRestart("Audio configuration changed") }
var devAddr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &devAddr, DispatchQueue.main) { _, _ in
  if outEngine?.isRunning != true || inEngine?.isRunning != true { scheduleRestart("Device list changed") } }

signal(SIGINT) { _ in exit(0) }; signal(SIGTERM) { _ in exit(0) }
start()
if verbose { Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in print(String(format: "input peak: %.3f", peak)); peak = 0 } }
RunLoop.main.run()
