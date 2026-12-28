import Foundation
import CoreAudio

// Opt-in integration test. Run only on an idle Mac with the three drivers installed.
@main struct VirtualSessionTest {
    static func main() throws {
        guard CommandLine.arguments.count == 2, VirtualChannels.installed() == VirtualChannels.uids,
              let original = VirtualChannels.output(), !VirtualChannels.uids.contains(original) else {
            throw NSError(domain:"Requires a physical output and a path to g3-host-guard",code:1)
        }
        func visible() -> Set<String> {
            Set(matrixDevices().compactMap(g3deviceUID)).intersection(VirtualChannels.uids)
        }
        let initial = visible()
        precondition(initial.isEmpty || initial == VirtualChannels.uids)
        defer { VirtualChannels.publish(!initial.isEmpty) }
        let child = Process(), pipe = Pipe()
        child.standardInput = pipe
        child.executableURL = URL(fileURLWithPath:CommandLine.arguments[1])
        child.arguments = ["--channels"]
        try child.run()
        for _ in 0..<50 {
            if visible() == VirtualChannels.uids { break }
            Thread.sleep(forTimeInterval:0.05)
        }
        precondition(visible() == VirtualChannels.uids)
        try pipe.fileHandleForWriting.close()
        child.waitUntilExit()
        for _ in 0..<50 {
            if visible().isEmpty { break }
            Thread.sleep(forTimeInterval:0.05)
        }
        precondition(visible().isEmpty && original == VirtualChannels.output())
        print("PASS G3 Router, Chat, Stream publish and cleanup after EOF")
    }
}
