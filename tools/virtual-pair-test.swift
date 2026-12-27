import Foundation
import CoreAudio

// Exercise only idle, non-default G3 virtual devices. No hardware capture or files.
final class PairProbe {
    let device: AudioDeviceID
    let name: String
    var proc: AudioDeviceIOProcID?
    let lock = NSLock()
    var tone = false
    var peak: Float = 0
    var count = 0
    var phase: Float = 0
    init(_ bus: String) {
        name = "G3 " + bus
        let uid = "G3" + bus + "_UID"
        guard let id = matrixDevices().first(where:{g3deviceUID($0) == uid}),
              g3getU32(id,kAudioDevicePropertyDeviceIsRunningSomewhere) == 0,
              ![kAudioHardwarePropertyDefaultInputDevice,kAudioHardwarePropertyDefaultOutputDevice,kAudioHardwarePropertyDefaultSystemOutputDevice].contains(where:{g3getU32(G3_SYSTEM,$0)==id})
        else { print("Skip missing, active or default",uid); exit(2) }
        device = id
    }
    func start() {
        let block: AudioDeviceIOBlock = { [weak self] _, input, _, output, _ in
            guard let self else { return }
            let target = UnsafeMutableAudioBufferListPointer(output)[0]
            guard let dst = target.mData?.assumingMemoryBound(to:Float.self) else { return }
            memset(dst,0,Int(target.mDataByteSize))
            guard self.lock.try() else { return }
            defer { self.lock.unlock() }
            if self.tone && target.mNumberChannels == 2 {
                for f in 0..<Int(target.mDataByteSize/8) {
                    let sample = 0.001 * sinf(self.phase)
                    dst[f*2] = sample; dst[f*2+1] = sample
                    self.phase += 0.125
                }
            }
            for b in UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating:input)) {
                if let p = b.mData?.assumingMemoryBound(to:Float.self) {
                    for i in 0..<Int(b.mDataByteSize/4) { self.peak = max(self.peak,abs(p[i])) }
                    self.count += 1
                }
            }
        }
        guard AudioDeviceCreateIOProcIDWithBlock(&proc,device,nil,block)==0,let proc,
              AudioDeviceStart(device,proc)==0 else {exit(3)}
    }
    func stop() { if let proc { AudioDeviceStop(device,proc); AudioDeviceDestroyIOProcID(device,proc) } }
    func reset(_ active:Bool) { lock.lock(); tone = active; peak = 0; count = 0; lock.unlock() }
    func check(_ active:Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        print(name,count,peak)
        return count > 0 && (active ? peak > 0.0007 : peak < 0.00001)
    }
}
@main struct VirtualPairTest {
    static func main() {
        let pair = [PairProbe("Chat"),PairProbe("Stream")]
        pair.forEach { $0.start() }
        var success = true
        for active in pair {
            pair.forEach { $0.reset($0 === active) }
            Thread.sleep(forTimeInterval:0.25)
            pair.forEach { $0.reset($0 === active) }
            Thread.sleep(forTimeInterval:0.45)
            for device in pair where !device.check(device === active) { success = false }
        }
        pair.forEach { $0.stop() }
        if !success { exit(4) }
        print("PASS isolated HAL stereo loopbacks")
    }
}
