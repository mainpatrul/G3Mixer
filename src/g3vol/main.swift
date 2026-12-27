import Foundation
import AppKit
import CoreAudio
import AudioToolbox

// tiny test/utility CLI for the audio engine
let args = Array(CommandLine.arguments.dropFirst())

func usage() {
    print("usage:")
    print("  g3vol list                 list running apps + audio process objects")
    print("  g3vol test <app> [volume]  tap the app, print input peak every second")
    print("  g3vol set <app> <volume>   tap the app and keep running with that volume")
    print("  g3vol devinfo              dump default output device streams/controls")
    print("  g3vol processes            list Core Audio process objects")
    print("  g3vol sysvol [0-100|mute]  read/write system volume")
}

guard let cmd = args.first else { usage(); exit(1) }

switch cmd {
case "list":
    for a in g3runningApps() {
        let mark = a.processObject != nil ? "*" : "-"
        let bundle = a.bundleID ?? "-"
        print(mark + " " + a.name + "  [" + bundle + "] pid=" + String(a.pid))
    }
    exit(0)

case "pid":
    guard args.count >= 2, let pid = pid_t(args[1]) else { usage(); exit(1) }
    let vol = args.count >= 3 ? (Float(args[2]) ?? 100) / 100 : 0.5
    guard let proc = g3pidToProcessObject(pid) else { print("pid has no audio process"); exit(2) }
    print("tapping pid " + String(pid) + " (obj " + String(proc) + "), volume " + String(Int(vol * 100)) + "%")
    let tap = AppTap(name: "pid\(pid)", bundleID: nil, processIDs: [proc])
    tap.volume = vol
    guard tap.start() else { print("tap failed"); exit(3) }
    let mixer = TapMixer()
    guard mixer.start([tap]) else { print("mixer failed"); exit(3) }
    let t2 = Timer(timeInterval: 1.0, repeats: true) { _ in
        let perIn = "  cb=" + String(tap.renderCount) + "  in=" + String(format: "%.3f", tap.inPeak)
        print(String(format: "peak %.3f  vol %.0f%%  running=%@", tap.peak, tap.volume * 100, (tap.isRunning || mixer.isRunning) ? "yes" : "no") + perIn + "  " + mixer.stats())
        fflush(stdout)
    }
    RunLoop.main.add(t2, forMode: .common)
    RunLoop.main.run()

case "mixapps":
    // g3vol mixapps <app>... — tap apps exactly like the GUI does (bundle id + bundle path)
    let queries = Array(args.dropFirst())
    guard !queries.isEmpty else { usage(); exit(1) }
    var taps: [AppTap] = []
    for q in queries {
        guard let app = g3findApp(q) else { print("not running: " + q); continue }
        let ids = g3processObjects(forApp: app)
        guard !ids.isEmpty else { print("no audio processes: " + q); continue }
        let t = AppTap(name: app.name, bundleID: app.bundleID, processIDs: ids)
        guard t.start() else { print("tap failed: " + q); continue }
        print("tap \(app.name): \(ids.count) process(es)")
        taps.append(t)
    }
    guard !taps.isEmpty else { exit(2) }
    if let g = ProcessInfo.processInfo.environment["G3_GAP"], let secs = Double(g) {
        let deadline = Date().addingTimeInterval(secs)
        while Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
    }
    let mixer = TapMixer()
    guard mixer.start(taps) else { print("mixer failed"); exit(3) }
    let timer = Timer(timeInterval: 1.0, repeats: true) { _ in
        let parts = taps.map { "\($0.appName):in=\(String(format: "%.3f", $0.inPeak))" }
        print(mixer.stats() + "  " + parts.joined(separator: "  "))
        fflush(stdout)
    }
    RunLoop.main.add(timer, forMode: .common)
    signal(SIGINT) { _ in exit(0) }
    RunLoop.main.run()

case "mixpid":
    // g3vol mixpid <pid> [pid...] — tap several processes in ONE mixer (diagnostics)
    let pids = args.dropFirst().compactMap { pid_t($0) }
    guard !pids.isEmpty else { usage(); exit(1) }
    var taps: [AppTap] = []
    for p in pids {
        guard let obj = g3pidToProcessObject(p) else { print("pid \(p): no audio process"); continue }
        let t = AppTap(name: "pid\(p)", bundleID: nil, processIDs: [obj])
        guard t.start() else { print("pid \(p): tap failed"); continue }
        taps.append(t)
    }
    guard !taps.isEmpty else { exit(2) }
    // Simulate the GUI, where taps are created now but the aggregate starts on the next tick.
    if let g = ProcessInfo.processInfo.environment["G3_GAP"], let secs = Double(g) {
        let deadline = Date().addingTimeInterval(secs)
        while Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        print("gap \(secs)s elapsed")
    }
    let mixer = TapMixer()
    guard mixer.start(taps) else { print("mixer failed"); exit(3) }
    print("tapping \(taps.count) process(es) in one aggregate")
    let timer = Timer(timeInterval: 1.0, repeats: true) { _ in
        let parts = taps.map { "\($0.appName):in=\(String(format: "%.3f", $0.inPeak))/out=\(String(format: "%.3f", $0.peak))" }
        print(mixer.stats() + "  " + parts.joined(separator: "  "))
        fflush(stdout)
    }
    RunLoop.main.add(timer, forMode: .common)
    signal(SIGINT) { _ in exit(0) }
    RunLoop.main.run()

case "devices":
    var a = g3addr(kAudioHardwarePropertyDevices)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(G3_SYSTEM, &a, 0, nil, &size) == noErr else { exit(1) }
    let n = Int(size) / MemoryLayout<AudioObjectID>.size
    var devs = [AudioObjectID](repeating: 0, count: n)
    guard AudioObjectGetPropertyData(G3_SYSTEM, &a, 0, nil, &size, &devs) == noErr else { exit(1) }
    let defaultOut = g3defaultOutputDevice()
    for d in devs {
        let ins = g3streamCount(d, scope: kAudioObjectPropertyScopeInput)
        let outs = g3streamCount(d, scope: kAudioObjectPropertyScopeOutput)
        var aa = g3addr(kAudioAggregateDevicePropertyFullSubDeviceList)
        let isAgg = AudioObjectHasProperty(d, &aa)
        let mark = d == defaultOut ? "*" : " "
        print("\(mark) \(d)\t\(g3deviceName(d) ?? "-")\tin=\(ins) out=\(outs)\(isAgg ? " (aggregate)" : "")")
        print("      uid: \(g3deviceUID(d) ?? "-")")
    }
    exit(0)

case "devinfo":
    var dev: AudioObjectID
    if args.count >= 2 {
        var a = g3addr(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        AudioObjectGetPropertyDataSize(G3_SYSTEM, &a, 0, nil, &size)
        let n = Int(size) / MemoryLayout<AudioObjectID>.size
        var devs = [AudioObjectID](repeating: 0, count: n)
        AudioObjectGetPropertyData(G3_SYSTEM, &a, 0, nil, &size, &devs)
        let q = args[1].lowercased()
        guard let found = devs.first(where: { d in
            (g3deviceName(d) ?? "").lowercased().contains(q) || (g3deviceUID(d) ?? "").lowercased().contains(q) || String(d) == q
        }) else { print("device not found: " + args[1]); exit(1) }
        dev = found
    } else {
        guard let d = g3defaultOutputDevice() else { print("no default output"); exit(1) }
        dev = d
    }
    print("default output: \(g3deviceName(dev) ?? "-")  id=\(dev)  uid=\(g3deviceUID(dev) ?? "-")")
    var aggAddr = g3addr(kAudioObjectPropertyClass)
    var cls: UInt32 = 0
    var clsSize = UInt32(4)
    AudioObjectGetPropertyData(dev, &aggAddr, 0, nil, &clsSize, &cls)
    print("  class: \(String(format: "%08x", cls))")
    // aggregate detection
    var aa = g3addr(kAudioAggregateDevicePropertyFullSubDeviceList)
    print("  is aggregate: \(AudioObjectHasProperty(dev, &aa) ? "yes" : "no")")
    g3dumpStreams(dev, label: "dev")
    g3dumpControls(dev, label: "dev")
    exit(0)

case "processes":
    print("obj    pid     playing  bundle / exe")
    for p in g3audioProcesses().sorted(by: { $0.pid < $1.pid }) {
        let exe = g3executablePath(p.pid) ?? "-"
        print(String(format: "%-6d %-7d %-8@ %@", p.object, p.pid, p.playing ? "yes" : "no", (p.bundleID ?? "-") + "  " + exe))
    }
    exit(0)

case "sysvol":
    // g3vol sysvol            print current system volume / mute
    // g3vol sysvol <0..100>   set it
    // g3vol sysvol mute|unmute
    if args.count >= 2 {
        let a = args[1].lowercased()
        if a == "mute" { g3setSystemMuted(true) }
        else if a == "unmute" { g3setSystemMuted(false) }
        else if let v = Float(a) { g3setSystemVolume(v / 100) }
    }
    let muted = g3isSystemMuted()
    print(String(format: "volume %.0f%%  muted=%@", g3getSystemVolume() * 100, muted ? "yes" : "no"))
    exit(0)

case "test", "set":
    guard args.count >= 2 else { usage(); exit(1) }
    let query = args[1]
    let vol = args.count >= 3 ? (Float(args[2]) ?? 100) / 100 : 0.5
    guard let app = g3findApp(query), let bundle = app.bundleID else {
        print("app not found or has no bundle id: " + query)
        exit(2)
    }
    let procs = g3processObjects(forApp: app)
    guard !procs.isEmpty else { print("no audio processes for " + app.name); exit(2) }
    print("tapping " + app.name + " (" + bundle + "), " + String(procs.count) + " process(es), volume " + String(Int(vol * 100)) + "%")
    let tap = AppTap(name: app.name, bundleID: bundle, processIDs: procs)
    tap.volume = vol
    guard tap.start() else { print("tap failed"); exit(3) }
    let mixer = TapMixer()
    guard mixer.start([tap]) else { print("mixer failed"); exit(3) }

    let timer = Timer(timeInterval: 1.0, repeats: true) { _ in
        let perIn = "  cb=" + String(tap.renderCount) + "  in=" + String(format: "%.3f", tap.inPeak)
        let line = String(format: "peak %.3f  vol %.0f%%  running=%@", tap.peak, tap.volume * 100, (tap.isRunning || mixer.isRunning) ? "yes" : "no") + perIn + "  " + mixer.stats()
        print(line)
        fflush(stdout)
    }
    RunLoop.main.add(timer, forMode: .common)
    signal(SIGINT) { _ in exit(0) }
    RunLoop.main.run()

default:
    usage()
}
