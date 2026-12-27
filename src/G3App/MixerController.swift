// MixerController: GUI state + HID + per-app audio engine.

import Foundation
import AppKit
import CoreAudio
import SwiftUI

struct PickerApp: Identifiable, Hashable {
    let id: String     // value stored in config (bundle id, "system", …)
    let name: String   // what the picker shows
}

final class MixerController: ObservableObject {
    @Published var config: G3Config
    @Published var profileIndex: Int = 0
    @Published var faderLevel: [Double] = [100, 100, 100, 100]   // raw 0…100 from hardware
    @Published var mutedNow: [Bool] = [false, false, false, false]
    @Published var apps: [PickerApp] = []
    @Published var live: Set<String> = []      // targets with a running tap
    @Published var enabled: Bool = true {
        didSet { UserDefaults.standard.set(enabled, forKey: "g3.enabled") }
    }
    @Published var status: String = "…"

    private let mixer = AppMixer()
    private let hid = G3HID()
    private var tickTimer: DispatchSourceTimer?
    private var saveWork: DispatchWorkItem?

    init() {
        config = g3loadConfig()
        if UserDefaults.standard.object(forKey: "g3.enabled") != nil {
            enabled = UserDefaults.standard.bool(forKey: "g3.enabled")
        }
        for i in 0..<4 { faderLevel[i] = profile.volume(i) * 100 }
    }

    // MARK: - profile access

    var profile: G3Profile { config.profiles[min(profileIndex, max(0, config.profiles.count - 1))] }

    /// Profile switch from the picker or the Mode key: restore saved fader
    /// positions and apply them to the new profile's targets.
    func selectProfile(_ index: Int) {
        guard config.profiles.indices.contains(index), index != profileIndex else { return }
        profileIndex = index
        for i in 0..<4 { faderLevel[i] = profile.volume(i) * 100 }
        applyAllVolumes()
        status = "Профиль: \(profile.name)"
    }

    func updateProfile(_ body: (inout G3Profile) -> Void) {
        guard config.profiles.indices.contains(profileIndex) else { return }
        body(&config.profiles[profileIndex])
        persist()
    }

    func faderTarget(_ slot: Int) -> String { profile.faders.indices.contains(slot) ? profile.faders[slot] : "" }
    func padCommand(_ slot: Int) -> String { profile.pads.indices.contains(slot) ? profile.pads[slot] : "" }

    func setFaderTarget(_ slot: Int, _ target: String) {
        updateProfile { p in if p.faders.indices.contains(slot) { p.faders[slot] = target } }
        applyVolume(slot: slot, raw: faderLevel[slot])
    }


    func setPadCommand(_ slot: Int, _ cmd: String) {
        updateProfile { p in if p.pads.indices.contains(slot) { p.pads[slot] = cmd } }
    }

    func padFile(_ slot: Int) -> String { profile.padFile(slot) }

    func setPadFile(_ slot: Int, _ path: String) {
        updateProfile { p in
            var files = p.padFiles ?? ["", "", "", ""]
            while files.count < 4 { files.append("") }
            files[slot] = path
            p.padFiles = files
        }
    }

    @discardableResult
    func playSound(_ path: String) -> Bool {
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
        p.arguments = [path]
        do { try p.run(); return true } catch { logLine("afplay failed: \(error)"); return false }
    }


    func setProfileName(_ name: String) { updateProfile { $0.name = name } }

    func setEnabled(_ value: Bool) {
        enabled = value
        if value { applyAllVolumes() } else { mixer.stopAll() }
        status = value ? "G3 запущен" : "управление выключено"
    }

    func runCommand(_ command: String, label: String) { run(command, label: label) }

    // MARK: - lifecycle

    func start() {
        // IOKit delivers HID callbacks on its own thread. AppMixer's tap/aggregate
        // state is not thread-safe, so move every event onto the main queue.
        hid.onEvent = { [weak self] event in
            DispatchQueue.main.async { [weak self] in self?.handle(event) }
        }
        hid.onConnect = { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.status = "G3 подключён"
                self.refreshApps()
                self.applyAllVolumes()
            }
        }
        hid.onDisconnect = { [weak self] in
            DispatchQueue.main.async { [weak self] in
                self?.status = "G3 не подключён — вставь PC-1 в мак"
            }
        }
        hid.start()

        refreshApps()
        applyAllVolumes()

        // A RunLoop Timer can stop firing in a SwiftUI app (run-loop mode changes /
        // App Nap): the first tick happens, then the mixer is never refreshed again.
        // A dispatch source timer keeps ticking; the work still runs on main.
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "g3.tick"))
        t.schedule(deadline: .now() + 1.5, repeating: 1.5)
        t.setEventHandler { [weak self] in
            DispatchQueue.main.async { [weak self] in self?.tick() }
        }
        t.resume()
        tickTimer = t
        status = "G3 запущен"
        logLine("ui: started (\(g3ConfigURL.path))")
    }

    func stop() {
        tickTimer?.cancel()
        tickTimer = nil
        mixer.stopAll()
    }

    // MARK: - events

    private func handle(_ event: G3Event) {
        switch event {
        case .fader(let index, let value):
            guard index >= 1, index <= 4 else { return }
            let slot = index - 1
            faderLevel[slot] = Double(value)
            if enabled { applyVolume(slot: slot, raw: Double(value)) }
            saveVolumesSoon()

        case .button(let btn, let pressed):
            guard pressed, enabled else { return }
            press(btn)

        case .unknown:
            break
        }
    }

    private func press(_ btn: G3Button) {
        switch btn {
        case .mute1, .mute2, .mute3, .mute4:
            let slot = Int(btn.rawValue.suffix(1))! - 1
            // M1–M4 always mute the matching F1–F4 target.
            let target = faderTarget(slot)
            guard !target.isEmpty else { return }
            if target.lowercased() == "system" {
                let next = !g3isSystemMuted()
                g3setSystemMuted(next)
                mutedNow[slot] = next
            } else if target.lowercased() == "pc2" {
                status = "PC-2: аппаратный канал — управление с macOS отключено"
            } else {
                let next = mixer.toggleMuted(target)
                mutedNow[slot] = next
            }
            status = "Mute \(slot + 1): \(g3targetName(target)) → \(mutedNow[slot] ? "muted" : "on")"

        case .pad1, .pad2, .pad3, .pad4:
            let slot = Int(btn.rawValue.suffix(1))! - 1
            let file = padFile(slot)
            if playSound(file) {
                status = "Pad \(slot + 1): \((file as NSString).lastPathComponent)"
            } else {
                run(padCommand(slot), label: "Pad \(slot + 1)")
            }

        case .mode:
            selectProfile((profileIndex + 1) % max(1, config.profiles.count))

        case .monitor, .noise:
            break
        }
    }

    private func run(_ command: String, label: String) {
        guard !command.isEmpty else { status = "\(label): действие не задано"; return }
        status = "\(label): \(command)"
        let env = ProcessInfo.processInfo.environment
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/zsh")
            p.arguments = ["-lc", command]
            p.environment = env
            do { try p.run() } catch { logLine("shell failed: \(error)") }
        }
    }

    // MARK: - audio

    private func applyVolume(slot: Int, raw: Double) {
        let target = faderTarget(slot)
        guard !target.isEmpty else { return }
        let linear = Float(max(0, min(1, raw / 100)))
        if target.lowercased() == "system" {
            g3setSystemVolume(linear)
        } else if target.lowercased() == "pc2" {
            // No writes: the captured Arena state updates are not a safe PS5 gain API.
            return
        } else {
            mixer.setVolume(target, linear)
        }
    }

    func setFaderLevel(_ slot: Int, _ raw: Double) {
        faderLevel[slot] = raw
        applyVolume(slot: slot, raw: raw)
        saveVolumesSoon()
    }

    func applyAllVolumes() {
        guard enabled else { return }
        for slot in 0..<4 { applyVolume(slot: slot, raw: faderLevel[slot]) }
    }

    private func saveVolumesSoon() {
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.updateProfile { p in p.volumes = self.faderLevel.map { $0 / 100 } }
        }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    // MARK: - app list

    func refreshApps() {
        var list: [PickerApp] = [
            PickerApp(id: "", name: "— не назначено —"),
            PickerApp(id: "system", name: "System output"),
        ]
        if g3deviceNamed("G3 PC-2") != nil {
            list.append(PickerApp(id: "pc2", name: "PC-2"))
        }
        var seen = Set<String>()
        for app in g3runningApps() {
            guard let bundle = app.bundleID, !seen.contains(bundle) else { continue }
            seen.insert(bundle)
            list.append(PickerApp(id: bundle, name: app.name))
        }
        // keep configured targets visible even when the app is closed
        for target in allTargets() where !target.isEmpty && target.lowercased() != "system" && !seen.contains(target) {
            seen.insert(target)
            list.append(PickerApp(id: target, name: g3targetName(target) + " (не запущено)"))
        }
        apps = list
    }

    private func allTargets() -> [String] {
        var out: [String] = []
        for p in config.profiles {
            out.append(contentsOf: p.faders)
        }
        return out
    }

    private func tick() {
        logLine("ui: tick")
        refreshApps()
        // A process tap mutes the original process while it is being re-mixed.  When
        // audio management is off (for example before a Discord screen share), do
        // not recreate taps on the periodic refresh: Discord must receive the apps'
        // normal system-audio path.
        if enabled {
            mixer.refresh(names: allTargets().filter { !$0.isEmpty && $0.lowercased() != "system" })
        }
        live = Set(allTargets().filter { target in
            !target.isEmpty && target.lowercased() != "system" && (g3findApp(target)?.processObject != nil)
        })
        if !status.hasPrefix("Mute") && !status.hasPrefix("Профиль") {
            status = hid.isConnected ? "G3 подключён" : "G3 не подключён"
        }
        logLine("ui: tick end")
    }

    private func persist() {
        g3saveConfig(config)
    }
}
