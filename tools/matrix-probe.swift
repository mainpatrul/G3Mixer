import Foundation
import CoreAudio

@main struct MatrixProbe {
    static func main() {
        DispatchQueue.global().asyncAfter(deadline: .now() + 25) {
            fputs("matrix-probe: HAL timeout; no HID writes were made\n", stderr); exit(2)
        }
        DispatchQueue.global().async {
            do { try run(); exit(0) } catch { fputs("matrix-probe: \(error)\n", stderr); exit(1) }
        }
        RunLoop.main.run()
    }
    static func run() throws {
        var s = MatrixSettings()
        if CommandLine.arguments.count > 1, !CommandLine.arguments[1].hasPrefix("--") { s.slots[1] = CommandLine.arguments[1] }
        // Route only PC-2 to Stream; do not render to physical headphones.
        s.set("pc2", .stream, MatrixRoute(level: 0.25))
        s.set("mic", .stream, MatrixRoute(level: 0))
        let engine = MatrixEngine()
        try engine.start(s, monitor: CommandLine.arguments.contains("--monitor-dry"))
        defer { engine.stop() }
        for i in 0..<12 {
            Thread.sleep(forTimeInterval: 1)
            let stats = engine.stats()
            print("matrix: \(stats)"); fflush(stdout)
            if i == 5 { s.set("pc2", .stream, MatrixRoute(level: 0.25, muted: true)); engine.update(s); print("Stream muted") }
            if i == 8 { try engine.play("/System/Library/Sounds/Pop.aiff"); print("SoundPad PCM -> Stream") }
        }
        guard engine.isAlive else { throw MatrixError.message("device died") }
        guard engine.stats().0 > 0 else { throw MatrixError.message("no callbacks") }
    }
}
