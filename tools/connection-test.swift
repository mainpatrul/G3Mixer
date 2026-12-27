import AppKit
// Requires a connected G3. Never start the mixer or change audio routing.
@main struct ConnectionTest {
    @MainActor static func main() {
        _ = NSApplication.shared
        let controller = ArenaController()
        controller.setup()
        defer { controller.shutdown() }
        func waitForEvents() { RunLoop.main.run(until: Date(timeIntervalSinceNow:1.3)) }
        waitForEvents()
        precondition(controller.connected && controller.offerConnection && !controller.running)
        controller.dismissConnection()
        waitForEvents()
        precondition(!controller.offerConnection && !controller.running)
        let center = NSWorkspace.shared.notificationCenter
        center.post(name:NSWorkspace.willSleepNotification, object:nil)
        center.post(name:NSWorkspace.didWakeNotification, object:nil)
        waitForEvents()
        precondition(controller.connected && !controller.offerConnection && !controller.running)
        print("PASS G3 detected, deferred, no repeat after simulated wake")
    }
}
