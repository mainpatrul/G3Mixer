// g3d: Maono G3 control daemon for macOS.
//
//   g3d            run with the saved config
//   g3d --watch    print events only, change nothing
//   g3d --list     list running apps and exit
//   g3d --applescript-test  (unused, reserved)

import Foundation
import AppKit

let args = Array(CommandLine.arguments.dropFirst())
let watchOnly = args.contains("--watch")
var signalHandlers: [DispatchSourceSignal] = []

if args.contains("--list") {
    for a in g3runningApps() {
        let mark = a.processObject != nil ? "*" : "-"
        print(mark + " " + a.name + "  [" + (a.bundleID ?? "-") + "] pid=" + String(a.pid))
    }
    exit(0)
}

if args.contains("--help") || args.contains("-h") {
    print("""
    g3d — Maono G3 controls for macOS

      g3d          run the daemon (per-app faders, buttons, profiles)
      g3d --watch  log events only, don't touch audio
      g3d --list   list running apps that can be controlled

    config: ~/.config/g3d/config.json
    """)
    exit(0)
}

let config = g3loadConfig()
let daemon = G3Daemon(config: config, watchOnly: watchOnly)

// Stop taps on the main queue so app audio is restored cleanly.
signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
for sig in [SIGINT, SIGTERM] {
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler {
        logLine("g3d: stopping")
        daemon.stop()
        exit(0)
    }
    src.resume()
    signalHandlers.append(src)
}

logLine("g3d: starting" + (watchOnly ? " (watch only)" : ""))
daemon.start()

// Log which configured apps are actually running, so mismatched names are obvious.
var configured: [String] = []
for p in config.profiles {
    configured.append(contentsOf: p.faders)
}
let names = Set(configured.filter { !$0.isEmpty && $0.lowercased() != "system" })
if names.isEmpty {
    logLine("config: no app names set yet — edit " + g3ConfigURL.path)
} else {
    for name in names.sorted() {
        if let app = g3findApp(name) {
            let audio = app.processObject != nil ? "audio ok" : "no audio process yet"
            logLine("config: \"" + name + "\" → " + app.name + " (" + audio + ")")
        } else {
            logLine("config: \"" + name + "\" → NOT RUNNING")
        }
    }
}

RunLoop.main.run()
