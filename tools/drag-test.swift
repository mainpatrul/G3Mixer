import SwiftUI
import AppKit

// Compile with STUDIO_PREVIEW. Send events only to this test's own window.
@main struct DragTest {
    @MainActor static func main() {
        if CommandLine.arguments.contains("--eq-test") { testEQ(); return }
        precondition(CommandLine.arguments.contains("--drag-test"))
        _ = NSApplication.shared
        let view = NSHostingView(rootView:ArenaView())
        let w = NSWindow(contentRect:NSRect(origin:.zero,size:view.fittingSize),
                         styleMask:[.titled],backing:.buffered,defer:false)
        w.contentView = view
        NSApp.setActivationPolicy(.accessory); NSApp.finishLaunching(); NSApp.activate(ignoringOtherApps:true); w.makeKeyAndOrderFront(nil)
        view.layoutSubtreeIfNeeded()
        var result = [String]()
        let token = NotificationCenter.default.addObserver(forName:Notification.Name("testBinding"),object:nil,queue:nil) {
            result = $0.object as? [String] ?? []
        }
        defer { NotificationCenter.default.removeObserver(token) }
        RunLoop.main.run(until:Date(timeIntervalSinceNow:0.25))
        func drag(_ x:Double,_ y:Double,_ end:Double) {
            for n in 0...12 {
                let t = Double(n)/12
                let pos = NSPoint(x:x+(end-x)*t,y:view.bounds.height-(y))
                let type:NSEvent.EventType = n == 0 ? .leftMouseDown : n == 12 ? .leftMouseUp : .leftMouseDragged
                let event = NSEvent.mouseEvent(with:type,location:pos,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:w.windowNumber,context:nil,eventNumber:n,clickCount:1,pressure:1)!
                w.sendEvent(event)
                RunLoop.main.run(until:Date(timeIntervalSinceNow:0.02))
            }
            print("Slots",result)
        }
        func handles(_ node:NSView) -> [NSView] {
            if String(reflecting:type(of:node)).contains("DragHandle"), node.bounds.height < 50 { return [node] }
            return node.subviews.flatMap(handles)
        }
        let points = handles(view).map { $0.convert(NSPoint(x:$0.bounds.midX,y:$0.bounds.midY),to:nil) }.sorted { $0.x < $1.x }
        print("Handles",points)
        guard points.count == 5 else { exit(5) }
        let y = view.bounds.height - points[0].y
        drag(points[4].x,y,points[1].x)
        guard result == ["mic","mix.Chat","pc2","soundpad"] else { exit(1) }
        drag(points[1].x,y,points[4].x)
        guard result == ["mic","pc2","soundpad","mix.Game"] else { exit(2) }
        drag(points[0].x,y,15)
        guard result == ["mic","pc2","soundpad","mix.Game"] else { exit(3) }
        print("PASS SwiftUI drag from fifth channel to F2 and back")
    }

    // SwiftUI gestures require a running AppKit event loop. Events stay in this process.
    @MainActor static func testEQ() {
        _ = NSApplication.shared
        var bands = [Float](repeating:0,count:10)
        let graph = BandGraph(bands:Binding(get:{bands},set:{bands=$0})).frame(width:614)
        let view = NSHostingView(rootView:graph)
        let window = NSWindow(contentRect:NSRect(origin:.zero,size:view.fittingSize),
                              styleMask:[.titled],backing:.buffered,defer:false)
        window.contentView = view
        NSApp.setActivationPolicy(.regular)
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps:true)
            window.center()
            window.makeKeyAndOrderFront(nil)
            view.layoutSubtreeIfNeeded()
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+0.6) {
            guard window.isKeyWindow else { print("EQ test window inactive"); exit(2) }
            for (step,band) in [(0,12),(4,-12),(9,6)].enumerated() {
                let (index,db) = band
                for n in 0...10 {
                    let delay = Double(step)*0.5 + Double(n)*0.03
                    DispatchQueue.main.asyncAfter(deadline:.now()+delay) {
                        let shift = Double(db)*5*Double(min(n,9))/9
                        let pt = CGPoint(x:37+60*Double(index),y:view.bounds.height-85+shift)
                        let type:NSEvent.EventType = n == 0 ? .leftMouseDown : n == 10 ? .leftMouseUp : .leftMouseDragged
                        let event = NSEvent.mouseEvent(with:type,location:pt,modifierFlags:[],
                            timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,
                            context:nil,eventNumber:n,clickCount:1,pressure:1)!
                        NSApp.postEvent(event,atStart:false)
                    }
                }
            }
            DispatchQueue.main.asyncAfter(deadline:.now()+1.8) {
                guard bands == [12,0,0,0,-12,0,0,0,0,6] else { print("Unexpected bands",bands); exit(1) }
                print("PASS EQ gestures at 31 Hz, 500 Hz and 16 kHz")
                exit(0)
            }
        }
        NSApp.run()
    }
}
