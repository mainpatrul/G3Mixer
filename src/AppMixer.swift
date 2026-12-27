// AppMixer: keeps one process tap per configured app and tracks volume/mute.
//
// All taps are read by a single TapMixer (one aggregate for the output device), because
// several private aggregates on the same device fight over the hardware clock and the
// taps of all but the first one stay silent.

import Foundation
import CoreAudio

final class AppMixer {
    private var taps: [String: AppTap] = [:]
    private var order: [String] = []
    private let mixer = TapMixer()

    private var desiredVolume: [String: Float] = [:]
    private var mutedApps: Set<String> = []
    private var outputID: AudioObjectID? = g3defaultOutputDevice()
    private var bundles: [String: String] = [:]
    private var tickCount = 0
    private var needsRestart = false

    func volume(of app: String) -> Float { desiredVolume[app] ?? 1 }
    func isMuted(_ app: String) -> Bool { mutedApps.contains(app) }

    func setVolume(_ app: String, _ v: Float) {
        let clamped = max(0, min(1, v))
        desiredVolume[app] = clamped
        if let tap = taps[app] {
            tap.volume = clamped
        } else {
            ensureTap(app)
        }
    }

    func setMuted(_ app: String, _ m: Bool) {
        if m { mutedApps.insert(app) } else { mutedApps.remove(app) }
        taps[app]?.muted = m
        if m { ensureTap(app) }
    }

    @discardableResult
    func toggleMuted(_ app: String) -> Bool {
        let next = !mutedApps.contains(app)
        setMuted(app, next)
        return next
    }

    /// All audio process objects that belong to the configured app (main + helpers).
    func targetProcesses(_ name: String) -> [AudioObjectID] {
        if let bundle = bundles[name] {
            let ids = g3processObjects(forBundle: bundle)
            if !ids.isEmpty { return ids }
        }
        guard let app = g3findApp(name) else { return [] }
        if let bundle = app.bundleID { bundles[name] = bundle }
        return g3processObjects(forApp: app)
    }

    func ensureTap(_ name: String) {
        guard !name.isEmpty, name.lowercased() != "system" else { return }

        let ids = targetProcesses(name)
        guard !ids.isEmpty else {
            if taps[name] != nil {
                // App quit: drop the tap so the aggregate is rebuilt without it.
                removeTap(name)
            }
            return
        }

        if let tap = taps[name] {
            if tap.covers(ids) { return }
            // Its helper set changed (Chromium opens/closes audio processes) — recreate it.
            removeTap(name)
        }

        let tap = AppTap(name: name, bundleID: bundles[name], processIDs: ids)
        tap.volume = desiredVolume[name] ?? 1
        tap.muted = mutedApps.contains(name)
        guard tap.start() else { return }

        taps[name] = tap
        order.append(name)
        needsRestart = true
    }

    private func removeTap(_ name: String) {
        guard let tap = taps.removeValue(forKey: name) else { return }
        order.removeAll { $0 == name }
        // Destroy the aggregate first, then the tap it referenced.
        mixer.stop()
        tap.stop()
        needsRestart = true
    }

    /// Keep taps in sync with what is actually running, and rebuild if the output device changed.
    func refresh(names: [String]) {
        let dev = g3defaultOutputDevice()
        if dev != outputID {
            outputID = dev
            logLine("audio: output device changed → rebuilding mixer")
            needsRestart = true
        }

        let wanted = Set(names.filter { !$0.isEmpty && $0.lowercased() != "system" })
        for name in taps.keys where !wanted.contains(name) {
            removeTap(name)
        }
        for name in wanted.sorted() { ensureTap(name) }

        logLine("audio: refresh taps=\(taps.count) restart=\(needsRestart) run=\(mixer.isRunning) healthy=\(mixer.isHealthy)")
        if taps.isEmpty {
            if mixer.isRunning { mixer.stop() }
        } else if needsRestart || !mixer.isRunning || !mixer.isHealthy {
            restartMixer()
        }

        tickCount += 1
        if tickCount % 4 == 0 {
            logLine("audio: mixer \(mixer.stats())")
            for name in order {
                guard let tap = taps[name] else { continue }
                logLine("audio[\(name)]: healthy=\(tap.isHealthy ? "yes" : "NO") tapIn=\(String(format: "%.3f", tap.inPeak)) out=\(String(format: "%.3f", tap.peak)) vol=\(String(format: "%.2f", tap.volume))\(tap.muted ? " muted" : "")")
            }
        }
    }

    private func restartMixer() {
        needsRestart = false
        let list = order.compactMap { taps[$0] }.filter { $0.isRunning }
        guard !list.isEmpty else {
            mixer.stop()
            return
        }
        if !mixer.isRunning || !mixer.isHealthy {
            mixer.start(list)
        } else {
            // Same taps, different device or process set: recreate the aggregate.
            mixer.start(list)
        }
    }

    func stopAll() {
        mixer.stop()
        for (_, tap) in taps { tap.stop() }
        taps.removeAll()
        order.removeAll()
    }
}
