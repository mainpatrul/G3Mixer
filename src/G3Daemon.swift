// G3Daemon: maps G3 faders/buttons to per-app volume, mutes, shell actions and profiles.

import Foundation
import AppKit
import CoreAudio

final class G3Daemon {
    var config: G3Config
    var profileIndex = 0
    var mixer = AppMixer()
    var hid = G3HID()
    var watchOnly = false
    private var refreshTimer: DispatchSourceTimer?

    // per profile: volumes for fader slots (0...1)
    var faderState: [[Float]]
    // per profile: per-slot app mute state is global in mixer; profiles just point at apps

    init(config: G3Config, watchOnly: Bool) {
        self.config = config
        self.watchOnly = watchOnly
        self.faderState = config.profiles.map { _ in [Float](repeating: 1, count: 4) }
    }

    var profile: G3Profile {
        config.profiles[min(profileIndex, config.profiles.count - 1)]
    }

    func start() {
        logLine("g3d: profile \"\(profile.name)\" (\(profileIndex + 1)/\(config.profiles.count))")
        logProfile()
        // HID callbacks arrive on IOKit's thread; AppMixer state must stay on main.
        hid.onEvent = { [weak self] ev in
            DispatchQueue.main.async { [weak self] in self?.handle(ev) }
        }
        hid.onConnect = { [weak self] in
            DispatchQueue.main.async { [weak self] in self?.applyProfileVolumes() }
        }
        hid.onDisconnect = {}
        hid.start()

        // Same reason as in the GUI: a RunLoop timer can silently stop firing.
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "g3.refresh"))
        timer.schedule(deadline: .now() + 2.0, repeating: 2.0)
        timer.setEventHandler { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.watchOnly else { return }
                var names = Set<String>()
                for p in self.config.profiles {
                    for n in p.faders where !n.isEmpty { names.insert(n) }
                }
                self.mixer.refresh(names: Array(names))
            }
        }
        timer.resume()
        refreshTimer = timer
    }

    func stop() {
        refreshTimer?.cancel()
        refreshTimer = nil
        mixer.stopAll()
    }

    func logProfile() {
        let p = profile
        logLine("  faders: \(p.faders.map { $0.isEmpty ? "—" : $0 }.joined(separator: " | "))")
        let pads = p.pads.enumerated().filter { !$0.element.isEmpty }.map { "\($0.offset + 1): \($0.element)" }
        if !pads.isEmpty { logLine("  pads:   " + pads.joined(separator: " ; ")) }
    }

    func handle(_ ev: G3Event) {
        switch ev {
        case .fader(let index, let value):
            let slot = index - 1
            guard slot >= 0, slot < 4 else {
                logLine("fader? index=\(index) value=\(value)")
                return
            }
            let app = profile.faders[slot]
            let raw = Float(value) / 100
            let v = raw * raw          // square law: 50% ≈ −12 dB, feels natural
            faderState[profileIndex][slot] = v
            logLine("FADER \(index) = \(value)  → \(app.isEmpty ? "(no app)" : app)")
            guard !watchOnly, !app.isEmpty else { return }
            if app.lowercased() == "system" { g3setSystemVolume(v) }
            else if app.lowercased() == "pc2", let pc2 = g3deviceNamed("G3 PC-2") { g3setDeviceVolume(pc2, v) }
            else { mixer.setVolume(app, v) }

        case .button(let btn, let pressed):
            guard pressed else { return }
            handlePress(btn)

        case .unknown(let s):
            logLine("event: \(s)")
        }
    }

    func handlePress(_ btn: G3Button) {
        let p = profile
        logLine("BUTTON \(btn.rawValue)")

        switch btn {
        case .mute1, .mute2, .mute3, .mute4:
            let idx = Int(btn.rawValue.suffix(1))! - 1
            let app = p.faders[idx]
            guard !app.isEmpty, !watchOnly else { return }
            if app.lowercased() == "system" {
                let now = !g3isSystemMuted()
                g3setSystemMuted(now)
                logLine("  system mute → \(now)")
            } else if app.lowercased() == "pc2", let pc2 = g3deviceNamed("G3 PC-2") {
                // The daemon has no UI state; use the current mute state as the toggle source.
                var a = g3addr(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput)
                var value: UInt32 = 0
                var size = UInt32(MemoryLayout<UInt32>.size)
                AudioObjectGetPropertyData(pc2, &a, 0, nil, &size, &value)
                let now = value == 0
                g3setDeviceMuted(pc2, now)
                logLine("  pc2 mute → \(now)")
            } else {
                let now = mixer.toggleMuted(app)
                logLine("  \(app) mute → \(now)")
            }

        case .pad1, .pad2, .pad3, .pad4:
            let idx = Int(btn.rawValue.suffix(1))! - 1
            guard idx < p.pads.count else { return }
            run(p.pads[idx], slot: idx + 1)

        case .mode:
            guard !watchOnly else { return }
            profileIndex = (profileIndex + 1) % config.profiles.count
            logLine("MODE → profile \"\(profile.name)\" (\(profileIndex + 1)/\(config.profiles.count))")
            logProfile()
            applyProfileVolumes()

        case .monitor, .noise:
            break
        }
    }

    func applyProfileVolumes() {
        guard !watchOnly else { return }
        let p = profile
        for (i, app) in p.faders.enumerated() where !app.isEmpty {
            let v = faderState[profileIndex][i]
            if app.lowercased() == "system" { g3setSystemVolume(v) }
            else if app.lowercased() == "pc2", let pc2 = g3deviceNamed("G3 PC-2") { g3setDeviceVolume(pc2, v) }
            else { mixer.setVolume(app, v) }
        }
    }

    func run(_ command: String, slot: Int? = nil) {
        guard !command.isEmpty else { return }
        guard !watchOnly else { logLine("  (watch) would run: \(command)"); return }
        logLine("  run: \(command)")
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/zsh")
            p.arguments = ["-lc", command]
            var env = ProcessInfo.processInfo.environment
            env["G3_PROFILE"] = self.profile.name
            if let slot { env["G3_SLOT"] = String(slot) }
            p.environment = env
            do { try p.run() } catch { logLine("  shell failed: \(error)") }
        }
    }
}
