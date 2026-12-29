import Foundation
import CoreAudio

// Offline stress test. Reuse buffers and DSP state. No devices or profile files.
@main struct MixerBench {
    static func main() {
        let seconds = Int(CommandLine.arguments.dropFirst().first ?? "") ?? 600
        precondition((1...3600).contains(seconds))
        for frames in [128, 256, 512] {
            let names = ["mic","pc2","music","chat","browser","game"]
            var config = MatrixSettings()
            for name in names {
                for bus in MixBus.allCases {
                    config.addChannel(name,on:bus)
                    config.set(name,bus,MatrixRoute(level:1))
                }
            }
            let engine = MatrixEngine()
            let data = names.map { _ in [Float](repeating:0.01,count:frames*2) }
            let blocks = seconds*48000/frames
            var times = [UInt64]()
            times.reserveCapacity(blocks)
            var bad = 0
            let start = ProcessInfo.processInfo.systemUptime
            _ = engine.testProcess(data,names:names,value:config,monitor:true,allowed:true,blocks:blocks) { ns,outputs in
                times.append(ns)
                for i in 0..<3 {
                    let p = outputs[i].mData!.assumingMemoryBound(to:Float.self)
                    if !(abs(p[0]-0.06)<0.00001 && abs(p[frames*2-1]-0.06)<0.00001) { bad += 1 }
                }
            }
            let wall = ProcessInfo.processInfo.systemUptime-start
            times.sort()
            let deadline = UInt64(frames)*1_000_000_000/48000
            print("frames",frames,"blocks",blocks,"wall_s",wall,"median_us",times[blocks/2]/1000,"p99_us",times[blocks*99/100]/1000,"max_us",times.last!/1000,"over_budget",times.filter{$0>deadline}.count,"bad",bad)
            precondition(bad == 0 && engine.renderHealth() == (blocks,0))
            var impulse = [Float](repeating:0,count:2*frames)
            impulse[0] = 0.1
            let out = MatrixEngine().testProcess([impulse],names:["mic"],value:config,monitor:true,allowed:true)
            for bus in 0..<3 { precondition(out[bus] == impulse) }
            print("Dry XLR impulse: 0 added frames in software")
        }
    }
}
