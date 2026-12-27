// TapMixer: one aggregate device that reads every app tap and mixes them into the output.
//
// Why one aggregate: several private aggregates that all use the same output device fight
// over the device clock. The first one keeps the hardware, the others still get callbacks
// but their taps stay silent — exactly the "sound disappeared" symptom. A single aggregate
// owns the output device once, and every app tap is just another input stream of it.

import Foundation
import CoreAudio

/// A process tap: captures the audio of one app. It does not play anything by itself —
/// `TapMixer` reads all taps and writes the mixed result to the output device.
final class AppTap {
    let appName: String
    private(set) var bundleID: String?
    private(set) var processIDs: [AudioObjectID]

    /// Written from the UI thread, read from the audio thread (single word, benign race).
    var volume: Float = 1.0
    var muted: Bool = false
    var silenceOriginal = true

    private var tapID: AudioObjectID = 0
    private var tapDescription: CATapDescription?
    private(set) var uuid = ""
    private(set) var isRunning = false

    // Statistics, written by TapMixer on the audio thread.
    var peak: Float = 0        // peak written to the output (after the fader)
    var inPeak: Float = 0      // peak arriving from the tap (before the fader)
    var renderCount = 0
    var inPeaks: [Float] { [inPeak] }

    init(name: String, bundleID: String?, processIDs: [AudioObjectID]) {
        self.appName = name
        self.bundleID = bundleID
        self.processIDs = processIDs
    }

    /// True when the tap already covers exactly this set of audio processes.
    func covers(_ ids: [AudioObjectID]) -> Bool {
        !ids.isEmpty && Set(ids) == Set(processIDs) && isRunning
    }

    func start(restore: Bool = false) -> Bool {
        guard !isRunning else { return true }
        guard #available(macOS 14.4, *) else {
            logLine("audio[\(appName)]: process taps need macOS 14.4")
            return false
        }
        guard !processIDs.isEmpty || (restore && bundleID != nil) else { return false }

        let desc = CATapDescription(stereoMixdownOfProcesses: processIDs)
        if #available(macOS 26, *), restore, let bundleID {
            desc.bundleIDs = Array(Set([bundleID] + processIDs.compactMap(g3processBundleID)))
            desc.isProcessRestoreEnabled = true
        }
        desc.uuid = UUID()
        // The app owns the replacement route through the aggregate, so avoid hearing the
        // source twice.  The app bundle declares NSAudioCaptureUsageDescription; without
        // that declaration macOS 27 gives process taps silent buffers.
        desc.muteBehavior = silenceOriginal ? .mutedWhenTapped : .unmuted
        desc.isPrivate = true

        var tap: AudioObjectID = 0
        let err = AudioHardwareCreateProcessTap(desc, &tap)
        guard err == noErr, tap != 0 else {
            logLine("audio[\(appName)]: create tap failed: \(err)")
            return false
        }

        tapID = tap
        tapDescription = desc
        uuid = desc.uuid.uuidString
        isRunning = true
        logLine("audio[\(appName)]: tap created for process object(s) \(processIDs.map(String.init).joined(separator: ","))")
        return true
    }

    // A renderer or browser helper may acquire its own bundle ID after launch.
    @available(macOS 26, *)
    func refreshClients(_ ids:[AudioObjectID]) -> Bool {
        guard isHealthy, let desc = tapDescription else { return false }
        guard !ids.isEmpty, Set(ids) != Set(processIDs) else { return true }
        let updated = CATapDescription(stereoMixdownOfProcesses:ids)
        updated.uuid = desc.uuid
        updated.isPrivate = true
        updated.muteBehavior = desc.muteBehavior
        updated.isProcessRestoreEnabled = true
        updated.bundleIDs = Array(Set([appName] + ids.compactMap(g3processBundleID)))
        var property = g3addr(kAudioTapPropertyDescription)
        var ref = Unmanaged.passUnretained(updated)
        let size = UInt32(MemoryLayout.size(ofValue:ref))
        let status = withUnsafePointer(to:&ref) { AudioObjectSetPropertyData(tapID,&property,0,nil,size,$0) }
        guard status == noErr else { return false }
        processIDs = ids
        tapDescription = updated
        return true
    }

    var isHealthy: Bool {
        guard isRunning, tapID != 0 else { return false }
        var a = g3addr(kAudioTapPropertyFormat)
        return AudioObjectHasProperty(tapID, &a)
    }

    func stop() {
        if tapID != 0 { AudioHardwareDestroyProcessTap(tapID) }
        tapID = 0
        tapDescription = nil
        isRunning = false
    }

    deinit { stop() }
}

/// Owns the single aggregate (output device + all app taps) and mixes the taps.
final class TapMixer {
    private var taps: [AppTap] = []
    private var gains: [Float] = []
    private var aggregateID: AudioObjectID = 0
    private var ioProcID: AudioDeviceIOProcID?
    private var baseInput = 0
    private var callbacks = 0
    private(set) var outputPeak: Float = 0
    private(set) var isRunning = false

    var renderCount: Int { callbacks }
    var tapCount: Int { taps.count }

    var isHealthy: Bool {
        guard isRunning, aggregateID != 0 else { return false }
        var a = g3addr(kAudioDevicePropertyDeviceIsAlive)
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(aggregateID, &a, 0, nil, &size, &alive) == noErr else { return false }
        return alive != 0
    }

    func stats() -> String {
        "cb=\(callbacks) taps=\(taps.count) out=\(String(format: "%.3f", outputPeak))"
    }

    /// (Re)creates the aggregate. All taps must already exist (`tap.start()`).
    @discardableResult
    func start(_ list: [AppTap], output: AudioObjectID? = nil) -> Bool {
        stop()
        guard #available(macOS 14.4, *) else { return false }

        let live = list.filter { $0.isRunning }
        logLine("mixer: start live=\(live.count)")
        guard !live.isEmpty else { return false }
        guard let dev = output ?? g3defaultOutputDevice(), let uid = g3deviceUID(dev) else {
            logLine("audio: no output device for the mixer")
            return false
        }

        let tapList: [[String: Any]] = live.map {
            [
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: $0.uuid,
            ]
        }
        let desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "g3d-mix",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: uid,
            kAudioAggregateDeviceClockDeviceKey: uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[
                kAudioSubDeviceUIDKey: uid,
                kAudioSubDeviceDriftCompensationKey: false,
            ]],
            kAudioAggregateDeviceTapListKey: tapList,
        ]

        logLine("mixer: creating aggregate (dev uid \(uid), taps \(tapList.count))")
        var agg: AudioObjectID = 0
        let aggErr = AudioHardwareCreateAggregateDevice(desc as CFDictionary, &agg)
        logLine("mixer: aggregate created id=\(agg) err=\(aggErr)")
        guard aggErr == noErr, agg != 0 else {
            logLine("audio: create aggregate failed: \(aggErr)")
            return false
        }
        // Don't block here waiting for kAudioDevicePropertyDeviceIsAlive: on the GUI's
        // main thread that call can stall coreaudiod IPC indefinitely, leaving the app
        // alive but with no mixer and no timer ticks. If the aggregate isn't usable yet,
        // IOProc creation/start fails below and AppMixer retries on the next refresh.
        taps = live
        gains = live.map { $0.muted ? 0 : max(0, min(1, $0.volume)) }

        // kAudioAggregateDevicePropertyTapList is an NSArray of NSArrays on macOS 27;
        // the old CFString cast threw NSInvalidArgumentException here and killed the
        // mixer. The tap order is not needed for rendering — drop the check.
        let inCount = g3streamCount(agg, scope: kAudioObjectPropertyScopeInput)
        baseInput = max(0, inCount - live.count)

        var proc: AudioDeviceIOProcID?
        let block: AudioDeviceIOBlock = { [weak self] _, inData, _, outData, _ in
            self?.render(inData, outData)
        }
        logLine("mixer: creating ioproc")
        let procErr = AudioDeviceCreateIOProcIDWithBlock(&proc, agg, nil, block)
        guard procErr == noErr, let proc else {
            logLine("audio: create ioproc failed: \(procErr)")
            AudioHardwareDestroyAggregateDevice(agg)
            return false
        }

        logLine("mixer: configuring stream usage (base=\(baseInput), in=\(inCount))")
        configureStreamUsage(agg, proc, inCount: inCount)

        logLine("mixer: starting device")
        let startErr = AudioDeviceStart(agg, proc)
        guard startErr == noErr else {
            logLine("audio: mixer start failed: \(startErr)")
            AudioDeviceDestroyIOProcID(agg, proc)
            AudioHardwareDestroyAggregateDevice(agg)
            return false
        }

        aggregateID = agg
        ioProcID = proc
        isRunning = true
        for t in live { t.renderCount = 0; t.peak = 0; t.inPeak = 0 }
        logLine("audio: mixer running — \(g3deviceName(dev) ?? uid), \(live.count) tap(s), in streams=\(inCount)")
        if ProcessInfo.processInfo.environment["G3_DEBUG"] != nil {
            g3dumpStreams(agg, label: "mix")
        }
        return true
    }

    /// Only the tap streams should reach our IOProc; the mic must stay out of the mix.
    private func configureStreamUsage(_ agg: AudioObjectID, _ proc: AudioDeviceIOProcID, inCount: Int) {
        guard inCount > 0 else { return }
        let header = MemoryLayout<UnsafeMutableRawPointer>.size + MemoryLayout<UInt32>.size
        let total = header + inCount * MemoryLayout<UInt32>.size
        let raw = UnsafeMutableRawPointer.allocate(byteCount: total, alignment: 8)
        defer { raw.deallocate() }
        raw.storeBytes(of: unsafeBitCast(proc, to: UnsafeMutableRawPointer.self),
                        as: UnsafeMutableRawPointer.self)
        raw.storeBytes(of: UInt32(inCount),
                       toByteOffset: MemoryLayout<UnsafeMutableRawPointer>.size, as: UInt32.self)
        for i in 0..<inCount {
            let on: UInt32 = i >= baseInput ? 1 : 0
            raw.advanced(by: header + i * MemoryLayout<UInt32>.size).storeBytes(of: on, as: UInt32.self)
        }
        var a = g3addr(kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeInput)
        let err = AudioObjectSetPropertyData(agg, &a, 0, nil, UInt32(total), raw)
        if err != noErr { logLine("audio: stream usage not set: \(err)") }
    }

    private func render(_ inData: UnsafePointer<AudioBufferList>,
                        _ outData: UnsafeMutablePointer<AudioBufferList>) {
        let ins = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
        let outs = UnsafeMutableAudioBufferListPointer(outData)
        callbacks += 1

        for o in outs {
            if let p = o.mData { memset(p, 0, Int(o.mDataByteSize)) }
        }

        let first = ins.count - taps.count
        guard first >= 0 else { return }

        for (ti, tap) in taps.enumerated() {
            let idx = first + ti
            tap.renderCount = callbacks
            guard idx < ins.count, let inPtr = ins[idx].mData else {
                tap.inPeak = 0
                continue
            }
            let inCh = max(1, Int(ins[idx].mNumberChannels))
            let inSamples = Int(ins[idx].mDataByteSize) / 4
            guard inSamples > 0 else { continue }
            let src = inPtr.assumingMemoryBound(to: Float.self)

            var inMax: Float = 0
            for k in 0..<inSamples {
                let a = abs(src[k])
                if a > inMax { inMax = a }
            }
            tap.inPeak = inMax

            let target: Float = tap.muted ? 0 : max(0, min(1, tap.volume))
            var gain = gains[ti]
            var outMax: Float = 0

            for oi in 0..<outs.count {
                let out = outs[oi]
                guard let outPtr = out.mData else { continue }
                let outCh = max(1, Int(out.mNumberChannels))
                let outSamples = Int(out.mDataByteSize) / 4
                guard outSamples > 0 else { continue }
                let dst = outPtr.assumingMemoryBound(to: Float.self)

                let frames = min(inSamples / inCh, outSamples / outCh)
                let ch = min(inCh, outCh)
                for f in 0..<frames {
                    gain += (target - gain) * 0.004
                    let ib = f * inCh
                    let ob = f * outCh
                    for c in 0..<ch {
                        let s = src[ib + c] * gain
                        if abs(s) > outMax { outMax = abs(s) }
                        dst[ob + c] += s
                    }
                }
            }

            gains[ti] = gain
            tap.peak = outMax
        }

        var peak: Float = 0
        for o in outs {
            guard let p = o.mData else { continue }
            let n = Int(o.mDataByteSize) / 4
            let d = p.assumingMemoryBound(to: Float.self)
            for k in 0..<n {
                var v = d[k]
                if v > 1 { v = 1 } else if v < -1 { v = -1 }
                d[k] = v
                let a = abs(v)
                if a > peak { peak = a }
            }
        }
        outputPeak = peak
    }

    func stop() {
        if aggregateID != 0, let proc = ioProcID {
            AudioDeviceStop(aggregateID, proc)
            AudioDeviceDestroyIOProcID(aggregateID, proc)
        }
        if aggregateID != 0 { AudioHardwareDestroyAggregateDevice(aggregateID) }
        aggregateID = 0
        ioProcID = nil
        isRunning = false
        taps = []
        gains = []
    }

    deinit { stop() }
}
