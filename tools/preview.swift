import SwiftUI
import AppKit
@main struct Preview {
 static func main() {
    _ = NSApplication.shared
    let view = NSHostingView(rootView: ArenaView())
    let w = NSWindow(contentRect: NSRect(origin:.zero,size:view.fittingSize), styleMask:[.borderless],backing:.buffered,defer:false)
    w.contentView = view
    view.layoutSubtreeIfNeeded()
    print(view.bounds)
    let bitmap = view.bitmapImageRepForCachingDisplay(in:view.bounds)!
    view.cacheDisplay(in:view.bounds,to:bitmap)
    try! bitmap.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:"build/console/preview.png"))
 }
}
