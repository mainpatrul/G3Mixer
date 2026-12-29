// G3Audio: per-app volume control via Core Audio process taps (macOS 14.4+).
// One private aggregate device per app (tap + current default output), IOProc scales the tap.

import Foundation
import CoreAudio
import AudioToolbox
import AppKit

let G3_SYSTEM = AudioObjectID(kAudioObjectSystemObject)

@inline(__always) func g3addr(_ sel: AudioObjectPropertySelector,
                              _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                              _ elem: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: elem)
}

func g3getU32(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> UInt32? {
    var a = g3addr(sel)
    var v: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    return AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &v) == noErr ? v : nil
}

func g3getF64(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> Float64? {
    var a = g3addr(sel)
    var v: Float64 = 0
    var size = UInt32(MemoryLayout<Float64>.size)
    return AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &v) == noErr ? v : nil
}

func g3getString(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
    var a = g3addr(sel)
    var v: CFString = "" as CFString
    var size = UInt32(MemoryLayout<CFString>.size)
    let err = withUnsafeMutablePointer(to: &v) {
        AudioObjectGetPropertyData(obj, &a, 0, nil, &size, $0)
    }
    return err == noErr ? (v as String) : nil
}

func g3defaultOutputDevice() -> AudioObjectID? {
    guard let id = g3getU32(G3_SYSTEM, kAudioHardwarePropertyDefaultOutputDevice), id != 0 else { return nil }
    return AudioObjectID(id)
}

func g3deviceUID(_ id: AudioObjectID) -> String? { g3getString(id, kAudioDevicePropertyDeviceUID) }
func g3deviceName(_ id: AudioObjectID) -> String? { g3getString(id, kAudioObjectPropertyName) }

/// Finds a device by (case-insensitive) name substring.
func g3deviceNamed(_ query: String) -> AudioObjectID? {
    var a = g3addr(kAudioHardwarePropertyDevices)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(G3_SYSTEM, &a, 0, nil, &size) == noErr else { return nil }
    let n = Int(size) / MemoryLayout<AudioObjectID>.size
    var devs = [AudioObjectID](repeating: 0, count: n)
    guard AudioObjectGetPropertyData(G3_SYSTEM, &a, 0, nil, &size, &devs) == noErr else { return nil }
    let q = query.lowercased()
    return devs.first { (g3deviceName($0) ?? "").lowercased().contains(q) }
}

func g3streamCount(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
    var a = g3addr(kAudioDevicePropertyStreams, scope)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr else { return 0 }
    return Int(size) / MemoryLayout<AudioStreamID>.size
}

func g3pidToProcessObject(_ pid: pid_t) -> AudioObjectID? {
    var a = g3addr(kAudioHardwarePropertyTranslatePIDToProcessObject)
    var p = pid
    var out: AudioObjectID = 0
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    let err = AudioObjectGetPropertyData(G3_SYSTEM, &a, UInt32(MemoryLayout<pid_t>.size), &p, &size, &out)
    return (err == noErr && out != 0) ? out : nil
}

/// Process object id -> pid (to identify taps we no longer need).
func g3processPID(_ obj: AudioObjectID) -> pid_t? {
    guard let pid = g3getU32(obj, kAudioProcessPropertyPID) else { return nil }
    return pid_t(bitPattern: pid)
}

// MARK: - audio process objects (an app may own several: main + helpers)

func g3processObjects() -> [AudioObjectID] {
    var a = g3addr(kAudioHardwarePropertyProcessObjectList)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(G3_SYSTEM, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
    let n = Int(size) / MemoryLayout<AudioObjectID>.size
    var arr = [AudioObjectID](repeating: 0, count: n)
    guard AudioObjectGetPropertyData(G3_SYSTEM, &a, 0, nil, &size, &arr) == noErr else { return [] }
    return arr
}

func g3processBundleID(_ obj: AudioObjectID) -> String? {
    g3getString(obj, kAudioProcessPropertyBundleID)
}

func g3processIsRunningOutput(_ obj: AudioObjectID) -> Bool {
    (g3getU32(obj, kAudioProcessPropertyIsRunningOutput) ?? 0) != 0
}

func g3processIsRunning(_ obj: AudioObjectID) -> Bool {
    (g3getU32(obj, kAudioProcessPropertyIsRunning) ?? 0) != 0
}

struct G3AudioProcess {
    let object: AudioObjectID
    let pid: pid_t
    let bundleID: String?
    let playing: Bool
}

func g3audioProcesses() -> [G3AudioProcess] {
    g3processObjects().compactMap { obj in
        guard let pid = g3processPID(obj) else { return nil }
        return G3AudioProcess(object: obj, pid: pid,
                              bundleID: g3processBundleID(obj),
                              playing: g3processIsRunningOutput(obj))
    }
}

/// Full executable path of a pid (works for helper processes too).
func g3executablePath(_ pid: pid_t) -> String? {
    var buf = [CChar](repeating: 0, count: 4096)
    let n = proc_pidpath(pid, &buf, UInt32(buf.count))
    guard n > 0 else { return nil }
    return String(cString: buf)
}

/// Audio processes whose executable lives inside the app bundle (catches helpers that
/// report no bundle id, e.g. Chromium/Electron audio processes).
func g3processObjects(forBundlePath path: String) -> [AudioObjectID] {
    guard !path.isEmpty else { return [] }
    return g3audioProcesses().compactMap { p in
        guard let exe = g3executablePath(p.pid) else { return nil }
        return exe.hasPrefix(path + "/") ? p.object : nil
    }
}

/// All process objects that belong to a bundle id (main process + audio helpers).
func g3processObjects(forBundle bundleID: String) -> [AudioObjectID] {
    let target = bundleID.lowercased()
    var out: [AudioObjectID] = []
    for p in g3audioProcesses() {
        guard let b = p.bundleID?.lowercased(), !b.isEmpty else { continue }
        if b == target || b.hasPrefix(target + ".") { out.append(p.object) }
    }
    return out
}


/// Debug helper: dump an aggregate's streams with direction and terminal type.
func g3dumpStreams(_ dev: AudioObjectID, label: String) {
    for (scopeName, scope) in [("in", kAudioObjectPropertyScopeInput), ("out", kAudioObjectPropertyScopeOutput)] {
        var a = g3addr(kAudioDevicePropertyStreams, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(dev, &a, 0, nil, &size) == noErr, size > 0 else {
            logLine("  \(label) \(scopeName): no streams")
            continue
        }
        let n = Int(size) / MemoryLayout<AudioStreamID>.size
        var streams = [AudioStreamID](repeating: 0, count: n)
        guard AudioObjectGetPropertyData(dev, &a, 0, nil, &size, &streams) == noErr else { continue }
        for s in streams {
            var term: UInt32 = 0
            var ta = g3addr(kAudioStreamPropertyTerminalType)
            var ts = UInt32(4)
            AudioObjectGetPropertyData(s, &ta, 0, nil, &ts, &term)
            var fmt = AudioStreamBasicDescription()
            var fa = g3addr(kAudioStreamPropertyVirtualFormat)
            var fs = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            let ok = AudioObjectGetPropertyData(s, &fa, 0, nil, &fs, &fmt) == noErr
            let fourcc = String(bytes: [UInt8((term >> 24) & 0xff), UInt8((term >> 16) & 0xff),
                                        UInt8((term >> 8) & 0xff), UInt8(term & 0xff)], encoding: .ascii) ?? "?"
            logLine("  \(label) \(scopeName) stream \(s) '\(fourcc)' ch=\(ok ? fmt.mChannelsPerFrame : 0) rate=\(ok ? fmt.mSampleRate : 0) flags=0x\(ok ? String(fmt.mFormatFlags, radix: 16) : "-")")
        }
    }
}

/// Debug helper: dump controls (volume/mute) with their channel map.
func g3dumpControls(_ dev: AudioObjectID, label: String) {
    var a = g3addr(kAudioObjectPropertyControlList)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(dev, &a, 0, nil, &size) == noErr, size > 0 else {
        logLine("  \(label): no controls")
        return
    }
    let n = Int(size) / MemoryLayout<AudioObjectID>.size
    var ids = [AudioObjectID](repeating: 0, count: n)
    guard AudioObjectGetPropertyData(dev, &a, 0, nil, &size, &ids) == noErr else { return }
    for c in ids {
        guard let cls = g3getU32(c, kAudioObjectPropertyClass) else { continue }
        let cc = String(bytes: [UInt8((cls >> 24) & 0xff), UInt8((cls >> 16) & 0xff),
                                UInt8((cls >> 8) & 0xff), UInt8(cls & 0xff)], encoding: .ascii) ?? "?"
        var where_: [String] = []
        for (scopeName, scope) in [("out", kAudioObjectPropertyScopeOutput), ("in", kAudioObjectPropertyScopeInput), ("glob", kAudioObjectPropertyScopeGlobal)] {
            for elem: AudioObjectPropertyElement in [0, 1, 2, 3, 4] {
                var va = g3addr(kAudioLevelControlPropertyScalarValue, scope, elem)
                if AudioObjectHasProperty(c, &va) {
                    var v: Float32 = 0
                    var vs = UInt32(4)
                    AudioObjectGetPropertyData(c, &va, 0, nil, &vs, &v)
                    where_.append("\(scopeName).\(elem)=\(String(format: "%.2f", v))")
                }
            }
        }
        logLine("  \(label) control \(c) '\(cc)' [\(where_.joined(separator: " "))]")
    }
}

/// Per-app tap: captures app audio, re-emits it scaled by `volume` into the default output.
// MARK: - app/pid helpers

struct RunningAudioApp {
    let name: String
    let bundleID: String?
    let pid: pid_t
    let processObject: AudioObjectID?
    let bundlePath: String?
}

func g3runningApps() -> [RunningAudioApp] {
    NSWorkspace.shared.runningApplications
        .filter { $0.activationPolicy == .regular && $0.processIdentifier > 0 }
        .map {
            RunningAudioApp(name: $0.localizedName ?? $0.bundleIdentifier ?? "pid \($0.processIdentifier)",
                            bundleID: $0.bundleIdentifier,
                            pid: $0.processIdentifier,
                            processObject: g3pidToProcessObject($0.processIdentifier),
                            bundlePath: $0.bundleURL?.path)
        }
}

/// Every audio process of a running app: bundle id matches + processes inside its bundle.
func g3processObjects(forApp app: RunningAudioApp) -> [AudioObjectID] {
    var ids = Set<AudioObjectID>()
    if let bundle = app.bundleID { ids.formUnion(g3processObjects(forBundle: bundle)) }
    if let path = app.bundlePath { ids.formUnion(g3processObjects(forBundlePath: path)) }
    if ids.isEmpty, let single = app.processObject { ids.insert(single) }
    return Array(ids)
}

/// Finds an app by display name (case-insensitive, prefix allowed) or bundle id.
func g3findApp(_ query: String) -> RunningAudioApp? {
    let q = query.lowercased()
    let apps = g3runningApps()
    if let exact = apps.first(where: { ($0.bundleID ?? "").lowercased() == q || $0.name.lowercased() == q }) {
        return exact
    }
    return apps.first { $0.name.lowercased().hasPrefix(q) || ($0.bundleID ?? "").lowercased().contains(q) }
}

private let g3LogURL: URL = {
    let dir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent("G3Mixer.log")
}()

private let g3LogHandle: FileHandle? = {
    let url = g3LogURL
    if let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int,
       size > 2_000_000 {
        try? FileManager.default.removeItem(at: url)
    }
    if !FileManager.default.fileExists(atPath: url.path) {
        FileManager.default.createFile(atPath: url.path, contents: nil)
    }
    return try? FileHandle(forWritingTo: url)
}()

func logLine(_ s: String) {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss"
    let line = "[\(f.string(from: Date()))] \(s)\n"
    FileHandle.standardError.write(line.data(using: .utf8)!)
    if let h = g3LogHandle {
        h.seekToEndOfFile()
        h.write(line.data(using: .utf8)!)
    }
}

// MARK: - system volume/mute

func g3setSystemVolume(_ v: Float) {
    guard let dev = g3defaultOutputDevice() else { return }
    g3setDeviceVolume(dev, v, scopes: [kAudioObjectPropertyScopeOutput])
}

/// G3 PC-2 is a separate USB audio function.  Its PS5 stream is not an app process
/// tap, so it must be adjusted through the device's own Core Audio controls.
func g3setDeviceVolume(_ dev: AudioObjectID, _ v: Float,
                       scopes: [AudioObjectPropertyScope] = [kAudioObjectPropertyScopeOutput,
                                                               kAudioObjectPropertyScopeInput]) {
    var val = max(0, min(1, v))
    for scope in scopes {
        var main = g3addr(kAudioDevicePropertyVolumeScalar, scope)
        if AudioObjectHasProperty(dev, &main),
           AudioObjectSetPropertyData(dev, &main, 0, nil, 4, &val) == noErr { continue }
        for ch: AudioObjectPropertyElement in [1, 2] {
            var a = g3addr(kAudioDevicePropertyVolumeScalar, scope, ch)
            if AudioObjectHasProperty(dev, &a) {
                AudioObjectSetPropertyData(dev, &a, 0, nil, 4, &val)
            }
        }
    }
}

func g3setDeviceMuted(_ dev: AudioObjectID, _ muted: Bool,
                      scopes: [AudioObjectPropertyScope] = [kAudioObjectPropertyScopeOutput,
                                                              kAudioObjectPropertyScopeInput]) {
    var value: UInt32 = muted ? 1 : 0
    for scope in scopes {
        var a = g3addr(kAudioDevicePropertyMute, scope)
        if AudioObjectHasProperty(dev, &a) {
            AudioObjectSetPropertyData(dev, &a, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
        }
    }
}

func g3getSystemVolume() -> Float {
    guard let dev = g3defaultOutputDevice() else { return 0 }
    var main = g3addr(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput)
    var val: Float = 0
    var size = UInt32(4)
    if AudioObjectHasProperty(dev, &main),
       AudioObjectGetPropertyData(dev, &main, 0, nil, &size, &val) == noErr { return val }
    return 0
}

func g3setSystemMuted(_ muted: Bool) {
    guard let dev = g3defaultOutputDevice() else { return }
    var val: UInt32 = muted ? 1 : 0
    var main = g3addr(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput)
    if AudioObjectHasProperty(dev, &main) {
        AudioObjectSetPropertyData(dev, &main, 0, nil, 4, &val)
    }
}

func g3isSystemMuted() -> Bool {
    guard let dev = g3defaultOutputDevice() else { return false }
    var main = g3addr(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput)
    var val: UInt32 = 0
    var size = UInt32(4)
    if AudioObjectHasProperty(dev, &main),
       AudioObjectGetPropertyData(dev, &main, 0, nil, &size, &val) == noErr { return val != 0 }
    return false
}

// Match the physical endpoints in the Windows G3 captures. Never use the
// default device here: it may be the Router, speakers or another interface.
enum G3ConnectionLevels {
    static func isMain(_ uid: String) -> Bool {
        uid.hasPrefix("AppleUSBAudioEngine:Maono:G3:") && uid.hasSuffix(":1,2")
    }
    static func apply() -> Bool {
        let matches = matrixDevices().filter { id in
            guard let uid = g3deviceUID(id), isMain(uid) else { return false }
            return g3getU32(id,kAudioDevicePropertyDeviceIsAlive) == 1
        }
        guard matches.count == 1, let id = matches.first else { return false }
        let scopes = [kAudioObjectPropertyScopeInput,kAudioObjectPropertyScopeOutput]
        func read(_ scope: UInt32) -> Float? {
            var a = g3addr(kAudioDevicePropertyVolumeDecibels,scope)
            var v:Float = 0, size:UInt32 = 4
            guard AudioObjectGetPropertyData(id,&a,0,nil,&size,&v) == noErr, v.isFinite else { return nil }
            return v
        }
        for scope in scopes {
            guard let before = read(scope) else { return false }
            if before == 0 { continue }
            var a = g3addr(kAudioDevicePropertyVolumeDecibels,scope)
            var zero:Float = 0
            guard AudioObjectSetPropertyData(id,&a,0,nil,4,&zero) == noErr else { return false }
        }
        for _ in 0..<10 {
            if scopes.allSatisfy({ read($0) == 0 }) { return true }
            Thread.sleep(forTimeInterval:0.02)
        }
        return false
    }
}
