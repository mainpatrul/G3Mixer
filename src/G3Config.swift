// G3Config: JSON config for g3d / G3Mixer.

import Foundation

struct G3Profile: Codable {
    var name: String
    var faders: [String]   // target per fader 1..4: bundle id, "system", "pc2", or "" (none)
    var pads: [String]     // shell commands for sound keys 1..4
    var volumes: [Double]? // last fader positions 0..1 (optional, GUI remembers them)
    var padFiles: [String]? // audio files played by SoundPad 1..4 (optional)

    static func empty(_ name: String) -> G3Profile {
        G3Profile(name: name, faders: ["", "", "", ""],
                  pads: ["", "", "", ""],
                  volumes: nil, padFiles: nil)
    }

    func padFile(_ slot: Int) -> String {
        guard let f = padFiles, slot >= 0, slot < f.count else { return "" }
        return f[slot]
    }

    func volume(_ slot: Int) -> Double {
        guard let v = volumes, slot >= 0, slot < v.count else { return 1 }
        return v[slot]
    }
}

struct G3Config: Codable {
    var profiles: [G3Profile]
}

let g3ConfigDir = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".config/g3d", isDirectory: true)
let g3ConfigURL = g3ConfigDir.appendingPathComponent("config.json")

/// Old configs stored display names ("Brave Browser"). Store bundle ids instead:
/// names change with the UI language, bundle ids don't.
func g3normalizeTarget(_ t: String) -> String {
    guard !t.isEmpty, t.lowercased() != "system" else { return t }
    if let app = g3findApp(t), let bundle = app.bundleID, !bundle.isEmpty { return bundle }
    return t
}

func g3normalizeConfig(_ cfg: inout G3Config) {
    for i in cfg.profiles.indices {
        for j in cfg.profiles[i].faders.indices { cfg.profiles[i].faders[j] = g3normalizeTarget(cfg.profiles[i].faders[j]) }
    }
}

func g3loadConfig() -> G3Config {
    if let data = try? Data(contentsOf: g3ConfigURL),
       var cfg = try? JSONDecoder().decode(G3Config.self, from: data),
       !cfg.profiles.isEmpty {
        let before = cfg
        g3normalizeConfig(&cfg)
        if let a = try? JSONEncoder().encode(before), let b = try? JSONEncoder().encode(cfg), a != b {
            g3saveConfig(cfg)
            logLine("config: targets migrated to bundle ids")
        }
        return cfg
    }
    let cfg = G3Config(profiles: [.empty("default")])
    g3saveConfig(cfg)
    logLine("config: created \(g3ConfigURL.path) — fill in app names, then rerun")
    return cfg
}

func g3saveConfig(_ cfg: G3Config) {
    try? FileManager.default.createDirectory(at: g3ConfigDir, withIntermediateDirectories: true)
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? enc.encode(cfg) {
        try? data.write(to: g3ConfigURL)
    }
}

/// Human readable name for a fader target ("system", bundle id, or old-style app name).
func g3targetName(_ target: String) -> String {
    if target.isEmpty { return "—" }
    if target.lowercased() == "system" { return "System output" }
    if target.lowercased() == "pc2" { return "PC-2" }
    if let app = g3findApp(target) { return app.name }
    // shows the last path component of a bundle id when the app is not running
    if target.contains(".") {
        return target.split(separator: ".").last.map(String.init) ?? target
    }
    return target
}
