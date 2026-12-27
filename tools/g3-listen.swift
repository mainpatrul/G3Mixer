// g3-listen: prints decoded Maono G3 control events (faders / buttons).
// Build: swiftc -O tools/g3-listen.swift -o tools/g3-listen
// Run:   ./tools/g3-listen

import Foundation
import IOKit.hid

let vendorID = 0x352f
let productID = 0x0010
let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)

let faders: [UInt16: String] = [
    0x202d: "FADER 1", 0x202e: "FADER 1",
    0x2030: "FADER 2", 0x2031: "FADER 2",
    0x2033: "FADER 3", 0x2034: "FADER 3",
    0x2036: "FADER 4", 0x2037: "FADER 4",
    0x2039: "KNOB ?", 0x203a: "KNOB ?",
]

let buttons: [UInt16: String] = [
    0x203f: "MUTE 1", 0x2042: "MUTE 2", 0x2045: "MUTE 3", 0x2048: "MUTE 4",
    0x204b: "PAD 1", 0x204e: "PAD 2", 0x2051: "PAD 3", 0x2054: "PAD 4",
    0x202b: "MODE",
    0x2059: "MONITOR", 0x2058: "MONITOR state",
    0x205f: "NOISE RED", 0x205e: "NOISE RED state",
]

let t0 = Date()
func log(_ s: String) {
    let dt = Date().timeIntervalSince(t0)
    print(String(format: "[%8.3f] %@", dt, s))
    fflush(stdout)
}

func handle(_ report: UnsafePointer<UInt8>, _ len: Int) {
    if len < 8 || report[0] != 0xC4 { return }
    let n = Int(report[1])
    if n < 8 || n > len { return }
    // checksum over bytes C4..end of payload
    var sum = 0
    for i in 0..<(n - 2) { sum += Int(report[i]) }
    let cs = Int(report[n - 2]) | (Int(report[n - 1]) << 8)
    if ((-sum) & 0xFFFF) != cs { return }

    let type = report[4]
    if type != 3 { return }               // only notifications
    let words = stride(from: 5, to: n - 2, by: 2).map {
        UInt16(report[$0]) | (UInt16(report[$0 + 1]) << 8)
    }
    if words.count == 4 {
        // fader pair: two addresses, same value
        let a = words[0], v = words[1]
        if let name = faders[a] { log("\(name) = \(v)") }
        else { log(String(format: "4-word 0x%04x=%d 0x%04x=%d", words[0], words[1], words[2], words[3])) }
    } else if words.count == 2 {
        let a = words[0], v = words[1]
        if let name = buttons[a] {
            log("\(name) \(v == 2 ? "PRESS" : v == 1 ? "RELEASE" : "= \(v)")")
        } else {
            log(String(format: "button? 0x%04x = %d", a, v))
        }
    } else if words.count == 1 {
        log(String(format: "1-word 0x%04x = %d", words[0], Int(report[6])))
    }
}

let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
IOHIDManagerSetDeviceMatching(manager, [
    kIOHIDVendorIDKey as String: vendorID,
    kIOHIDProductIDKey as String: productID,
] as CFDictionary)

IOHIDManagerRegisterDeviceMatchingCallback(manager, { _, _, _, device in
    let r = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
    log("G3 connected (open=\(String(r, radix: 16)))")
    IOHIDDeviceRegisterInputReportCallback(device, buf, 4096, { _, _, _, _, _, report, len in
        handle(report, len)
    }, nil)
}, nil)

IOHIDManagerRegisterDeviceRemovalCallback(manager, { _, _, _, _ in
    log("G3 disconnected")
}, nil)

IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
let r = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
log("manager open = \(String(r, radix: 16))")
RunLoop.current.run()
