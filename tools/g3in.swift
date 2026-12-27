// g3in: print the peak level of an input device once per second.
// Usage: g3in "<device name substring>" [seconds]

import Foundation
import CoreAudio
import AudioToolbox

let args = Array(CommandLine.arguments.dropFirst())
guard let query = args.first else {
    print("usage: g3in \"<device name or uid>\" [seconds]")
    exit(1)
}
let seconds = args.count > 1 ? (Double(args[1]) ?? 5) : 5

var listAddr = AudioObjectPropertyAddress(
    mSelector: kAudioHardwarePropertyDevices,
    mScope: kAudioObjectPropertyScopeGlobal,
    mElement: kAudioObjectPropertyElementMain)

var size: UInt32 = 0
AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &listAddr, 0, nil, &size)
let n = Int(size) / MemoryLayout<AudioObjectID>.size
var devs = [AudioObjectID](repeating: 0, count: n)
AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &listAddr, 0, nil, &size, &devs)

func nameOf(_ d: AudioObjectID) -> String {
    var a = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName,
                                       mScope: kAudioObjectPropertyScopeGlobal,
                                       mElement: kAudioObjectPropertyElementMain)
    var v: CFString = "" as CFString
    var s = UInt32(MemoryLayout<CFString>.size)
    let err = withUnsafeMutablePointer(to: &v) { AudioObjectGetPropertyData(d, &a, 0, nil, &s, $0) }
    return err == noErr ? (v as String) : "?"
}

let q = query.lowercased()
guard let dev = devs.first(where: { nameOf($0).lowercased().contains(q) }) else {
    print("no device matching \(query)")
    exit(2)
}

var peak: Float = 0
var proc: AudioDeviceIOProcID?
let block: AudioDeviceIOBlock = { _, inData, _, _, _ in
    let ins = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
    var m: Float = 0
    for b in ins {
        guard let p = b.mData else { continue }
        let count = Int(b.mDataByteSize) / 4
        let s = p.assumingMemoryBound(to: Float.self)
        for i in 0..<count {
            let a = abs(s[i])
            if a > m { m = a }
        }
    }
    if m > peak { peak = m }
}

let err = AudioDeviceCreateIOProcIDWithBlock(&proc, dev, nil, block)
guard err == noErr, let proc else { print("ioproc failed: \(err)"); exit(3) }
let se = AudioDeviceStart(dev, proc)
print("capturing \"\(nameOf(dev))\" id=\(dev) start=\(se)")
guard se == noErr else { exit(4) }

let start = Date()
var last = Date()
while Date().timeIntervalSince(start) < seconds {
    RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    if Date().timeIntervalSince(last) >= 1.0 {
        last = Date()
        print(String(format: "t=%4.1f  peak %.4f", Date().timeIntervalSince(start), peak))
        fflush(stdout)
        peak = 0
    }
}
AudioDeviceStop(dev, proc)
AudioDeviceDestroyIOProcID(dev, proc)
