// Read-only by default. --routes file.json changes only G3 Router's app->lane table.
// No default-device selection, hardware writes, audio playback or recording.
import Foundation
import CoreAudio

func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
}
func fail(_ message: String) -> Never { fputs(message + "\n", stderr); exit(1) }
func name(_ id: AudioObjectID) -> String {
    var a = address(kAudioObjectPropertyName), n = UInt32(MemoryLayout<CFString>.size)
    var value: Unmanaged<CFString>?
    let result = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(id, &a, 0, nil, &n, $0) }
    return result == 0 ? (value?.takeRetainedValue() as String? ?? "?") : "?"
}
var a = address(kAudioHardwarePropertyDevices), size: UInt32 = 0
let system = AudioObjectID(kAudioObjectSystemObject)
guard AudioObjectGetPropertyDataSize(system, &a, 0, nil, &size) == 0 else { fail("Device list unavailable") }
var devices = [AudioObjectID](repeating: 0, count: Int(size) / 4)
guard AudioObjectGetPropertyData(system, &a, 0, nil, &size, &devices) == 0 else { fail("Device list unavailable") }
guard let device = devices.first(where: { name($0) == "G3 Router" }) else {
    print("G3 Router is not installed. Prototype bundle: build/router/G3Router.driver")
    exit(0)
}
print("G3 Router device=\(device)")
let labels = ["System", "Game", "Music", "Browser", "Chat", "Virtual"]
for scope in [kAudioObjectPropertyScopeInput, kAudioObjectPropertyScopeOutput] {
    var p = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var n: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(device, &p, 0, nil, &n) == 0 else { fail("No streams") }
    var streams = [AudioObjectID](repeating: 0, count: Int(n) / 4)
    guard AudioObjectGetPropertyData(device, &p, 0, nil, &n, &streams) == 0, streams.count == 1 else { fail("Expected one interleaved stream per scope") }
    var fmt = AudioStreamBasicDescription(), fa = address(kAudioStreamPropertyVirtualFormat)
    var fs = UInt32(MemoryLayout.size(ofValue: fmt))
    guard AudioObjectGetPropertyData(streams[0], &fa, 0, nil, &fs, &fmt) == 0 else { fail("ASBD read failed") }
    guard fmt.mChannelsPerFrame == 12, fmt.mBitsPerChannel == 32, fmt.mBytesPerFrame == 48,
          fmt.mFormatFlags & kAudioFormatFlagIsFloat != 0, fmt.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0 else { fail("Unsupported router ASBD: \(fmt)") }
    print("\(scope == kAudioObjectPropertyScopeInput ? "input" : "output"): \(fmt.mSampleRate) Hz, 12ch interleaved Float32")
}
var property = address(0x6772746D) // 'grtm': CFPropertyList, declared by custom-property metadata
if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--routes" {
    let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
    guard let map = try JSONSerialization.jsonObject(with: data) as? [String: Int], map.count <= 64,
          map.allSatisfy({ !$0.key.isEmpty && $0.key.utf8.count < 256 && (0..<6).contains($0.value) }) else { fail("Expected JSON object: bundle ID -> integer lane 0...5; maximum 64 entries") }
    let value = map as CFDictionary
    var reference = Unmanaged.passUnretained(value)
    let bytes = UInt32(MemoryLayout.size(ofValue: reference))
    let error = withExtendedLifetime(value) {
        withUnsafePointer(to: &reference) { AudioObjectSetPropertyData(device, &property, 0, nil, bytes, $0) }
    }
    guard error == 0 else { fail("Set route map failed: \(error)") }
} else if CommandLine.arguments.count != 1 { fail("Usage: g3router-probe [--routes map.json]") }
var value: Unmanaged<CFPropertyList>?
size = UInt32(MemoryLayout.size(ofValue: value))
let result = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(device, &property, 0, nil, &size, $0) }
guard result == 0, let map = value?.takeRetainedValue() as? [String: Int] else { fail("Get route map failed: \(result)") }
for (bundle, route) in map.sorted(by: { $0.key < $1.key }) {
    let lane = route & 255, attenuation = route >> 8
    guard labels.indices.contains(lane), (0...100).contains(attenuation) else { fail("Invalid router value") }
    print("\(bundle) -> \(labels[lane]) (channels \(lane * 2 + 1)-\(lane * 2 + 2), \(100-attenuation)%)")
}
print("Unassigned bundles -> System. No audio devices were selected or G3 commands sent.")
