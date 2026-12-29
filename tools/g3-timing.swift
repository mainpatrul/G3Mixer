import Foundation
import CoreAudio

// Observe hardware timestamps only. Never copy or save input samples.
final class Timing {
    var count = 0, gaps = 0, lastFrames = 0
    var next:Double?
    var minSpan = Double.infinity, maxSpan = 0.0, sum = 0.0
    func tick(_ input:AudioTimeStamp,_ output:AudioTimeStamp,_ frames:Int) {
        guard input.mFlags.contains(.sampleTimeValid),output.mFlags.contains(.sampleTimeValid) else {return}
        if let next, abs(input.mSampleTime-next)>0.5 {gaps += 1}
        next = input.mSampleTime + Double(frames)
        let span = output.mSampleTime-input.mSampleTime
        minSpan = min(minSpan,span); maxSpan = max(maxSpan,span); sum += span
        count += 1; lastFrames = frames
    }
}
@main struct TimingTest {
    static func main() {
        var a = AudioObjectPropertyAddress(mSelector:kAudioHardwarePropertyDevices,mScope:kAudioObjectPropertyScopeGlobal,mElement:0)
        var size:UInt32=0
        guard AudioObjectGetPropertyDataSize(1,&a,0,nil,&size)==0 else {exit(1)}
        var devices = [UInt32](repeating:0,count:Int(size/4))
        guard AudioObjectGetPropertyData(1,&a,0,nil,&size,&devices)==0 else {exit(1)}
        a.mSelector = kAudioDevicePropertyDeviceUID
        guard let id = devices.first(where:{ id in
            var ref:Unmanaged<CFString>?
            var n = UInt32(MemoryLayout<CFString?>.size)
            guard AudioObjectGetPropertyData(id,&a,0,nil,&n,&ref)==0,let ref else {return false}
            let uid = ref.takeRetainedValue() as String
            return uid.hasPrefix("AppleUSBAudioEngine:Maono:G3:") && uid.hasSuffix(":1,2")
        }) else {exit(2)}
        a.mSelector = kAudioDevicePropertyNominalSampleRate
        var rate:Double=0; size=8
        guard AudioObjectGetPropertyData(id,&a,0,nil,&size,&rate)==0,rate>0 else {exit(3)}
        let state = Timing()
        var token:AudioDeviceIOProcID?
        let block:AudioDeviceIOBlock = { _,input,tIn,output,tOut in
            for b in UnsafeMutableAudioBufferListPointer(output) { if let p=b.mData {memset(p,0,Int(b.mDataByteSize))} }
            let buf = input.pointee.mBuffers
            state.tick(tIn.pointee,tOut.pointee,Int(buf.mDataByteSize)/4/max(1,Int(buf.mNumberChannels)))
        }
        guard AudioDeviceCreateIOProcIDWithBlock(&token,id,nil,block)==0,let token else {exit(4)}
        defer {AudioDeviceDestroyIOProcID(id,token)}
        guard AudioDeviceStart(id,token)==0 else {exit(5)}
        Thread.sleep(forTimeInterval:Double(CommandLine.arguments.dropFirst().first ?? "") ?? 60)
        AudioDeviceStop(id,token)
        guard state.count>0 else {exit(6)}
        print("Hz",rate,"frames",state.lastFrames,"callbacks",state.count,"timestamp_gaps",state.gaps,"IO timestamp span (ms, min/avg/max)",state.minSpan*1000/rate,state.sum*1000/rate/Double(state.count),state.maxSpan*1000/rate)
    }
}
