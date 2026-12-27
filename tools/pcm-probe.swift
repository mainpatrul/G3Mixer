import Foundation
import CoreAudio

// Read-only hardware capture. No HID writes, no output rendering, no audio files.
@main struct PCMProbe {
    static func main() {
        var probes: [Probe] = []
        for name in ["G3", "G3 PC-2"] {
            guard let dev = g3exactDevice(name) else { print("missing: \(name)"); continue }
            let p = Probe(name, dev)
            if p.start() { probes.append(p) }
        }
        let duration = CommandLine.arguments.dropFirst().first.flatMap(Double.init) ?? 10
        let deadline = Date().addingTimeInterval(duration)
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(1))
            for p in probes { print(p.read()) }
            fflush(stdout)
        }
        probes.forEach { $0.stop() }
    }
}

func g3exactDevice(_ name: String) -> AudioObjectID? {
    var a = g3addr(kAudioHardwarePropertyDevices)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(G3_SYSTEM, &a, 0, nil, &size) == 0 else { return nil }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / 4)
    guard AudioObjectGetPropertyData(G3_SYSTEM, &a, 0, nil, &size, &ids) == 0 else { return nil }
    return ids.first { g3deviceName($0) == name }
}

final class Probe {
    let name: String
    let device: AudioObjectID
    var proc: AudioDeviceIOProcID?
    let lock = NSLock()
    var peak: Float = 0
    var samples = 0
    var energy: Double = 0
    var calls = 0
    init(_ name: String, _ device: AudioObjectID) { self.name = name; self.device = device }
    func start() -> Bool {
        var a = g3addr(kAudioDevicePropertyStreamFormat, kAudioObjectPropertyScopeInput)
        var fmt = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout.size(ofValue: fmt))
        let err = AudioObjectGetPropertyData(device, &a, 0, nil, &size, &fmt)
        print("\(name): ASBD err=\(err), rate=\(fmt.mSampleRate) channels=\(fmt.mChannelsPerFrame) bits=\(fmt.mBitsPerChannel) flags=\(fmt.mFormatFlags)")
        guard err == 0, fmt.mBitsPerChannel == 32, fmt.mFormatFlags & kAudioFormatFlagIsFloat != 0 else { return false }
        let block: AudioDeviceIOBlock = { [weak self] _, input, _, output, _ in
            guard let self else { return }
            for b in UnsafeMutableAudioBufferListPointer(output) { if let p = b.mData { memset(p, 0, Int(b.mDataByteSize)) } }
            var peak: Float = 0; var sum: Double = 0; var n = 0
            for b in UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)) {
                guard let p = b.mData?.assumingMemoryBound(to: Float.self) else { continue }
                for i in 0..<Int(b.mDataByteSize / 4) { peak = max(peak, abs(p[i])); sum += Double(p[i]) * Double(p[i]); n += 1 }
            }
            if self.lock.try() { self.peak = max(self.peak, peak); self.energy += sum; self.samples += n; self.calls += 1; self.lock.unlock() }
        }
        guard AudioDeviceCreateIOProcIDWithBlock(&proc, device, nil, block) == 0, let proc else { return false }
        let status = AudioDeviceStart(device, proc)
        print("\(name): start=\(status)")
        if status != 0 { stop(); return false }
        return true
    }
    func read() -> String {
        lock.lock(); defer { lock.unlock() }
        let result = "\(name): callbacks=\(calls) peak=\(peak) rms=\(sqrt(energy / Double(max(1, samples))))"
        peak = 0; samples = 0; energy = 0
        return result
    }
    func stop() { if let p = proc { AudioDeviceStop(device, p); AudioDeviceDestroyIOProcID(device, p) }; proc = nil }
}
