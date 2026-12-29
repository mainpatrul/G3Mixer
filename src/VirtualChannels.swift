import Foundation
import CoreAudio

// The installed HAL plug-ins publish an AudioBox even when its devices are absent.
enum VirtualChannels {
    static let router = "G3Router_UID"
    static let uids:Set<String> = [router,"G3Stream_UID","G3Chat_UID"]
    private static func address(_ selector:UInt32) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector:selector,mScope:kAudioObjectPropertyScopeGlobal,mElement:0)
    }
    private static func ids(_ selector:UInt32) -> [UInt32] {
        var a = address(selector), n:UInt32 = 0
        guard AudioObjectGetPropertyDataSize(1,&a,0,nil,&n) == noErr, n > 0 else { return [] }
        var values = [UInt32](repeating:0,count:Int(n/4))
        guard AudioObjectGetPropertyData(1,&a,0,nil,&n,&values) == noErr else { return [] }
        return Array(values.prefix(Int(n/4)))
    }
    private static func uid(_ id:UInt32,_ selector:UInt32) -> String? {
        var a = address(selector), n = UInt32(MemoryLayout<CFString?>.size)
        var ref:Unmanaged<CFString>?
        guard AudioObjectGetPropertyData(id,&a,0,nil,&n,&ref) == noErr else { return nil }
        return ref?.takeRetainedValue() as String?
    }
    private static func number(_ id:UInt32,_ selector:UInt32) -> UInt32? {
        var a = address(selector), n:UInt32 = 4, v:UInt32 = 0
        return AudioObjectGetPropertyData(id,&a,0,nil,&n,&v) == noErr ? v : nil
    }
    static func installed() -> Set<String> {
        Set(ids(kAudioHardwarePropertyBoxList).compactMap { uid($0,kAudioBoxPropertyBoxUID) }).intersection(uids)
    }
    static func output() -> String? {
        guard let id = number(1,kAudioHardwarePropertyDefaultOutputDevice), id != 0 else { return nil }
        return uid(id,kAudioDevicePropertyDeviceUID)
    }
    struct OutputCandidate {
        let id: UInt32
        let uid: String
        let name: String
        let transport: UInt32
    }
    static func destinations(current: String, previous: String?, available: [OutputCandidate]) -> [UInt32] {
        guard uids.contains(current) else { return [] }
        let physical = available.filter { !uids.contains($0.uid) }
        let g3 = physical.first { $0.transport == kAudioDeviceTransportTypeUSB && $0.name == "G3" }
        let prior = physical.first { $0.uid == previous }
        let builtIn = physical.first { $0.transport == kAudioDeviceTransportTypeBuiltIn }
        var result = [UInt32]()
        for device in [g3, prior, builtIn].compactMap({ $0 }) where !result.contains(device.id) {
            result.append(device.id)
        }
        return result
    }
    static func fallback(previous: String? = nil) -> Bool {
        guard let current = output(), uids.contains(current) else { return true }
        let available = ids(kAudioHardwarePropertyDevices).compactMap { id -> OutputCandidate? in
            guard number(id,kAudioDevicePropertyDeviceIsAlive) == 1,
                  let deviceUID = uid(id,kAudioDevicePropertyDeviceUID),
                  let transport = number(id,kAudioDevicePropertyTransportType) else { return nil }
            var a = address(kAudioDevicePropertyStreams), n:UInt32 = 0
            a.mScope = kAudioDevicePropertyScopeOutput
            guard AudioObjectGetPropertyDataSize(id,&a,0,nil,&n) == noErr, n > 0 else { return nil }
            return OutputCandidate(id:id, uid:deviceUID, name:uid(id,kAudioObjectPropertyName) ?? "", transport:transport)
        }
        for var id in destinations(current:current, previous:previous, available:available) {
            guard let target = uid(id,kAudioDevicePropertyDeviceUID) else { continue }
            guard output() == current else { return true }
            var a = address(kAudioHardwarePropertyDefaultOutputDevice)
            guard AudioObjectSetPropertyData(1,&a,0,nil,4,&id) == noErr else { continue }
            // Wait for HAL to switch before removing the virtual endpoint.
            for _ in 0..<40 {
                if let selected = output(), selected == target || !uids.contains(selected) { return true }
                Thread.sleep(forTimeInterval:0.02)
            }
        }
        return false
    }
    // Called only during startup, before the aggregate is built. HAL can publish
    // a working 12ch stream with an unusable custom property after a rapid reattach.
    static func recoverRouter() -> Bool {
        guard let current = output(), !uids.contains(current),
              let box = ids(kAudioHardwarePropertyBoxList).first(where:{ uid($0,kAudioBoxPropertyBoxUID) == router }) else { return false }
        var a = address(kAudioBoxPropertyAcquired)
        var off:UInt32 = 0
        guard AudioObjectSetPropertyData(box,&a,0,nil,4,&off) == noErr else { return false }
        Thread.sleep(forTimeInterval:0.65)
        var on:UInt32 = 1
        for _ in 0..<3 {
            if AudioObjectSetPropertyData(box,&a,0,nil,4,&on) == noErr {
                Thread.sleep(forTimeInterval:0.65)
                if number(box,kAudioBoxPropertyAcquired) == 1 { return true }
            }
        }
        return false
    }
    @discardableResult static func publish(_ enabled:Bool) -> Bool {
        if !enabled { _ = fallback() }
        var requested:UInt32 = enabled ? 1 : 0
        for _ in 0..<20 {
            var ready = true
            for box in ids(kAudioHardwarePropertyBoxList) {
                guard let name = uid(box,kAudioBoxPropertyBoxUID), uids.contains(name) else { continue }
                if number(box,kAudioBoxPropertyAcquired) != requested {
                    var a = address(kAudioBoxPropertyAcquired)
                    _ = AudioObjectSetPropertyData(box,&a,0,nil,4,&requested)
                    ready = false
                }
            }
            let visible = Set(ids(kAudioHardwarePropertyDevices).compactMap { uid($0,kAudioDevicePropertyDeviceUID) }).intersection(uids)
            if ready && visible == (enabled ? installed() : []) { return true }
            Thread.sleep(forTimeInterval:0.05)
        }
        return false
    }
}
