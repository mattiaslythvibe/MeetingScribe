// audiodev: small Core Audio helper for the call-recording scripts.
//
//   audiodev get-output | get-input        print the default device's UID
//   audiodev set-output <UID>              make it the default output
//   audiodev set-input <UID>               make it the default input
//   audiodev input-for <output UID>        UID of the input device with the same
//                                          name (a headset's microphone), if any
//   audiodev name <UID>                    device name
//   audiodev input-volume <UID> [0...1]    read, or set, a device's input volume
//   audiodev raise-mics <min> <target>     every real microphone (not virtual, not
//                                          aggregate) below <min> is set to <target>
//   audiodev list                          all devices: UID, in/out, name
//   audiodev procs                         processes doing audio I/O and their devices
import CoreAudio
import Foundation

let system = AudioObjectID(kAudioObjectSystemObject)

func address(_ selector: AudioObjectPropertySelector,
             _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
  AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

func ids(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
         _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
  var a = address(selector, scope)
  var size: UInt32 = 0
  guard AudioObjectGetPropertyDataSize(object, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
  var list = [AudioObjectID](repeating: 0, count: Int(size) / 4)
  guard AudioObjectGetPropertyData(object, &a, 0, nil, &size, &list) == noErr else { return [] }
  return list
}

func uint32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32 {
  var a = address(selector); var v: UInt32 = 0; var s: UInt32 = 4
  AudioObjectGetPropertyData(object, &a, 0, nil, &s, &v); return v
}

func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String {
  var a = address(selector); var v: Unmanaged<CFString>?; var s = UInt32(MemoryLayout<CFString>.size)
  guard AudioObjectGetPropertyData(object, &a, 0, nil, &s, &v) == noErr else { return "" }
  return (v?.takeRetainedValue() as String?) ?? ""
}

func devices() -> [AudioObjectID] { ids(system, kAudioHardwarePropertyDevices) }
func uid(_ d: AudioObjectID) -> String { string(d, kAudioDevicePropertyDeviceUID) }
func name(_ d: AudioObjectID) -> String { string(d, kAudioObjectPropertyName) }
func hasStreams(_ d: AudioObjectID, input: Bool) -> Bool {
  !ids(d, kAudioDevicePropertyStreams, input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput).isEmpty
}
func device(_ u: String) -> AudioObjectID? { devices().first { uid($0) == u } }

func defaultDevice(input: Bool) -> AudioObjectID? {
  ids(system, input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice).first
}

func setDefault(_ u: String, input: Bool) -> Int32 {
  guard var d = device(u) else { fputs("device not found: \(u)\n", stderr); return 1 }
  var a = address(input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice)
  let st = AudioObjectSetPropertyData(system, &a, 0, nil, 4, &d)
  if st != noErr { fputs("failed (\(st))\n", stderr); return 1 }
  print("\(input ? "Input" : "Output"): \(name(d))")
  return 0
}

func inputVolumeAddresses(_ d: AudioObjectID) -> [AudioObjectPropertyAddress] {
  var main = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar,
                                        mScope: kAudioObjectPropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
  if AudioObjectHasProperty(d, &main) { return [main] }
  // Some devices only expose per-channel volume (elements 1, 2).
  return [UInt32(1), 2].map {
    AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar,
                               mScope: kAudioObjectPropertyScopeInput, mElement: $0)
  }.filter { var a = $0; return AudioObjectHasProperty(d, &a) }
}

func inputVolume(_ d: AudioObjectID) -> Float32? {
  guard var a = inputVolumeAddresses(d).first else { return nil }
  var v: Float32 = 0; var size: UInt32 = 4
  return AudioObjectGetPropertyData(d, &a, 0, nil, &size, &v) == noErr ? v : nil
}

func setInputVolume(_ d: AudioObjectID, _ value: Float32) {
  for var a in inputVolumeAddresses(d) { var v = value; AudioObjectSetPropertyData(d, &a, 0, nil, 4, &v) }
}

let args = Array(CommandLine.arguments.dropFirst())
let arg = args.count > 1 ? args[1] : ""

switch args.first {
case "get-output": if let d = defaultDevice(input: false) { print(uid(d)) } else { exit(1) }
case "get-input": if let d = defaultDevice(input: true) { print(uid(d)) } else { exit(1) }
case "set-output": exit(setDefault(arg, input: false))
case "set-input": exit(setDefault(arg, input: true))
case "name": if let d = device(arg) { print(name(d)) } else { exit(1) }
case "input-volume":
  guard let d = device(arg) else { fputs("device not found: \(arg)\n", stderr); exit(1) }
  if args.count > 2, let value = Float32(args[2]) { setInputVolume(d, value) }
  if let v = inputVolume(d) { print(String(format: "%.2f", v)) } else { print("n/a") }
case "raise-mics":
  guard args.count > 2, let minimum = Float32(args[1]), let target = Float32(args[2]) else {
    print("usage: audiodev raise-mics <min> <target>"); exit(1)
  }
  for d in devices() where hasStreams(d, input: true) {
    let transport = uint32(d, kAudioDevicePropertyTransportType)
    guard transport != kAudioDeviceTransportTypeVirtual, transport != kAudioDeviceTransportTypeAggregate,
          let v = inputVolume(d), v < minimum - 0.005 else { continue }
    setInputVolume(d, target)
    print("Mic volume \(name(d)): \(String(format: "%.2f", v)) → \(String(format: "%.2f", inputVolume(d) ?? -1))")
  }
case "input-for":
  guard let out = device(arg) else { exit(1) }
  if hasStreams(out, input: true) { print(arg); exit(0) }
  if let mic = devices().first(where: { $0 != out && name($0) == name(out) && hasStreams($0, input: true) }) {
    print(uid(mic))
  } else { exit(1) }
case "list":
  for d in devices() {
    let io = (hasStreams(d, input: true) ? "in" : "  ") + (hasStreams(d, input: false) ? "/out" : "    ")
    print("\(io)  \(uid(d))  \(name(d))")
  }
case "procs":
  for p in ids(system, kAudioHardwarePropertyProcessObjectList) {
    let ro = uint32(p, kAudioProcessPropertyIsRunningOutput), ri = uint32(p, kAudioProcessPropertyIsRunningInput)
    if ro == 0 && ri == 0 { continue }
    let pid = Int32(bitPattern: uint32(p, kAudioProcessPropertyPID))
    let outs = ids(p, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput).map(name)
    let ins = ids(p, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeInput).map(name)
    let bundle = string(p, kAudioProcessPropertyBundleID)
    print("\(bundle.isEmpty ? "-" : bundle) pid \(pid)  out: \(ro) \(outs)  in: \(ri) \(ins)")
  }
default:
  print("usage: audiodev get-output|get-input|set-output UID|set-input UID|input-for UID|name UID|input-volume UID [v]|raise-mics MIN TARGET|list|procs")
  exit(1)
}
