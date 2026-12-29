// G3HID: reads Maono G3 control frames from the HID interface and emits events.
//
// Frame: C4 len 00 00 type payload... csum(LE, 16 bit, over C4..payload)
//   type 2 = ack, 3 = notify, 4 = read reply, 6 = range reply
//   type 3 with one addr/value pair  -> button (2 = press, 1 = release)
//   type 3 with two addr/value pairs -> fader (both addrs, same value 0..100)

import Foundation
import IOKit.hid

enum G3Button: String {
    case mute1, mute2, mute3, mute4
    case pad1, pad2, pad3, pad4
    case mode, monitor, noise
}

enum G3Event {
    case fader(index: Int, value: Int)          // 1...4 (5 = paired rotary report)
    case button(G3Button, pressed: Bool)
    case unknown(String)
}

let g3FaderNames: [UInt16: (Int, String)] = [
    0x202d: (1, "FADER 1"), 0x202e: (1, "FADER 1"),
    0x2030: (2, "FADER 2"), 0x2031: (2, "FADER 2"),
    0x2033: (3, "FADER 3"), 0x2034: (3, "FADER 3"),
    0x2036: (4, "FADER 4"), 0x2037: (4, "FADER 4"),
    0x2039: (5, "KNOB"),    0x203a: (5, "KNOB"),
]

let g3ButtonNames: [UInt16: G3Button] = [
    0x203f: .mute1, 0x2042: .mute2, 0x2045: .mute3, 0x2048: .mute4,
    0x204b: .pad1, 0x204e: .pad2, 0x2051: .pad3, 0x2054: .pad4,
    0x202b: .mode, 0x2059: .monitor, 0x205f: .noise,
]

/// Companion "state" addresses that travel with button packets (LED / toggle state).
let g3StateAddresses: Set<UInt16> = [
    0x203e, 0x2041, 0x2044, 0x2047,     // mute states
    0x204a, 0x204d, 0x2050, 0x2053,     // pad states
    0x202a,                              // mode state
    0x2058, 0x205e,                      // monitor / NR states
]

final class G3HID {
    private(set) var isConnected = false
    var onEvent: ((G3Event) -> Void)?
    // Separate readback from input gestures. Reading a button must never trigger it.
    static let positions: [UInt16] = [0x202e,0x2031,0x2034,0x2037]
    static let lighting:[UInt16] = [0x2022,0x2023,0x2024,0x2027,0x2029,0x2028,0x203b,0x203c,0x2049,0x204c,0x204f,0x2052,0x2056,0x205b]
    static let reads = positions + [0x2058,0x205e] + lighting
    static func valid(_ address:UInt16, _ value:Int) -> Bool {
        guard reads.contains(address) else { return false }
        let maxValue: Int
        switch address {
        case 0x2058,0x2022,0x2056,0x205b: maxValue = 1
        case 0x205e: maxValue = 3
        case 0x2024: maxValue = 10
        case 0x2023: maxValue = 100
        default: maxValue = positions.contains(address) ? 100 : 7
        }
        return (0...maxValue).contains(value)
    }
    static func query(_ address: UInt16) -> [UInt8]? {
        guard reads.contains(address) else { return nil }
        var packet: [UInt8] = [0xc4,9,0,0,4,UInt8(truncatingIfNeeded:address),UInt8(address >> 8)]
        let sum = -packet.reduce(0) { $0 + Int($1) }
        packet += [UInt8(truncatingIfNeeded:sum),UInt8(truncatingIfNeeded:sum >> 8)]
        return packet + Array(repeating:0,count:55)
    }
    // 0x1401359D0 in Arena 3.3.2, verified against six USB captures.
    static let versionQuery: [UInt8] = [0xc4,11,0,0,6,3,0,26,0,14,255] + Array(repeating:0,count:53)
    var onVersion: ((String)->Void)?
    func requestVersion() {
        guard let device = attached else { return }
        readsQueue.async {
            _ = Self.versionQuery.withUnsafeBufferPointer {
                IOHIDDeviceSetReport(device,kIOHIDReportTypeOutput,0,$0.baseAddress!,$0.count)
            }
        }
    }
    var onCandidate: ((UInt16,Int)->Void)?
    var onRead: ((UInt16,Int)->Void)?
    private var attached: IOHIDDevice?
    private var requestID = 0
    private var pending = Set<UInt16>()
    private let readsQueue = DispatchQueue(label:"g3.readback")
    private var nextPosition = 0
    private var pollID = 0
    private var polling: UInt16?
    // One outstanding read at a time. A newer physical report supersedes the reply.
    func pollPosition() {
        guard let device = attached, !Self.positions.contains(where:pending.contains), polling == nil else { return }
        let address = Self.positions[nextPosition]
        nextPosition = (nextPosition + 1) % Self.positions.count
        polling = address
        pollID += 1
        let cycle = pollID
        let bytes = Self.query(address)!
        readsQueue.async { [weak self] in
            _ = bytes.withUnsafeBufferPointer {
                IOHIDDeviceSetReport(device,kIOHIDReportTypeOutput,0,$0.baseAddress!,$0.count)
            }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.12) { [weak self] in
                if self?.pollID == cycle && self?.polling == address { self?.polling = nil }
            }
        }
    }
    private var refreshTokens = [UInt16:Int]()
    func refreshControl(_ address: UInt16) {
        guard address == 0x2058 || address == 0x205e, let device = attached,
              let bytes = Self.query(address) else { return }
        let cycle = requestID
        refreshTokens[address,default:0] += 1
        let token = refreshTokens[address]
        pending.remove(address)
        DispatchQueue.main.asyncAfter(deadline:.now()+0.09) { [weak self] in
            guard let self, self.requestID == cycle, self.refreshTokens[address] == token else { return }
            self.pending.insert(address)
            self.readsQueue.async {
                _ = bytes.withUnsafeBufferPointer {
                    IOHIDDeviceSetReport(device,kIOHIDReportTypeOutput,0,$0.baseAddress!,$0.count)
                }
            }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.25) { [weak self] in
                if self?.requestID == cycle && self?.refreshTokens[address] == token { self?.pending.remove(address) }
            }
        }
    }
    func requestState() {
        guard let device = attached, onRead != nil else { return }
        requestID += 1
        let cycle = requestID
        polling = nil
        lastFader.removeAll()
        pending = Set(Self.reads)
        for attempt in 0...1 {
            for (index,address) in Self.reads.enumerated() {
                DispatchQueue.main.asyncAfter(deadline:.now()+0.88*Double(attempt)+0.04*Double(index)) { [weak self] in
                    guard let self, self.requestID == cycle, self.pending.contains(address),
                          let bytes = Self.query(address) else { return }
                    self.readsQueue.async {
                        _ = bytes.withUnsafeBufferPointer {
                            IOHIDDeviceSetReport(device,kIOHIDReportTypeOutput,0,$0.baseAddress!,$0.count)
                        }
                    }
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+1.85) { [weak self] in
            if self?.requestID == cycle { self?.pending.removeAll() }
        }
    }
    var onConnect: (() -> Void)?
    var onDisconnect: (() -> Void)?

    private var manager: IOHIDManager?
    private var lastFader: [Int: Int] = [:]
    private let reportBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)

    func start() {
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        manager = m
        IOHIDManagerSetDeviceMatching(m, [
            kIOHIDVendorIDKey as String: 0x352f,
            kIOHIDProductIDKey as String: 0x0010,
            kIOHIDPrimaryUsagePageKey as String: 12,
            kIOHIDPrimaryUsageKey as String: 1,
        ] as CFDictionary)

        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(m, { ctx, _, _, device in
            guard let ctx else { return }
            let me = Unmanaged<G3HID>.fromOpaque(ctx).takeUnretainedValue()
            let r = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
            logLine("hid: G3 connected (open=\(String(r, radix: 16)))")
            guard r == kIOReturnSuccess else { return }
            me.lastFader.removeAll()
            me.attached = device
            me.isConnected = true
            IOHIDDeviceRegisterInputReportCallback(device, me.reportBuffer, 4096, { ctx, _, _, _, _, report, len in
                guard let ctx else { return }
                let me = Unmanaged<G3HID>.fromOpaque(ctx).takeUnretainedValue()
                me.handle(report, len)
            }, ctx)
            me.onConnect?()
        }, ctx)

        IOHIDManagerRegisterDeviceRemovalCallback(m, { ctx, _, _, _ in
            guard let ctx else { return }
            let me = Unmanaged<G3HID>.fromOpaque(ctx).takeUnretainedValue()
            logLine("hid: G3 disconnected")
            me.attached = nil
            me.requestID += 1
            me.polling = nil
            me.pending.removeAll()
            me.isConnected = false
            me.lastFader.removeAll()
            me.onDisconnect?()
        }, ctx)

        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetCurrent(), CFRunLoopMode.commonModes.rawValue)
        let r = IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
        if r != kIOReturnSuccess {
            logLine("hid: manager open failed: \(String(r, radix: 16)) (Input Monitoring?)")
        }
    }

    func handle(_ report: UnsafePointer<UInt8>, _ len: Int) {
        guard len >= 8, report[0] == 0xC4 else { return }
        let n = Int(report[1]) | (Int(report[2]) << 8)
        guard n >= 11, n <= len, (n - 7) % 4 == 0 else { return }

        var sum = 0
        for i in 0..<(n - 2) { sum += Int(report[i]) }
        let cs = Int(report[n - 2]) | (Int(report[n - 1]) << 8)
        guard ((-sum) & 0xFFFF) == cs else { return }

        if report[4] == 6 {
            func word(_ i:Int) -> Int { Int(report[i]) | (Int(report[i+1]) << 8) }
            guard n == 63, word(5) == 3, word(7) == 26, word(9) == 0x3347,
                  word(47) == 0x352f, word(49) == 16 else { return }
            func version(_ i:Int) -> String { "\(word(i)).\(word(i+2)).\(word(i+4))" }
            onVersion?("MCU \(version(25)) (\(word(31)))   ·   OTG \(version(35))   ·   DSP \(version(41))")
            return
        }
        if report[4] == 4 {
            guard n == 11 else { return }
            let address = UInt16(report[5]) | UInt16(report[6]) << 8
            let value = Int(report[7]) | Int(report[8]) << 8
            guard Self.valid(address,value),
                  manager == nil || polling == address || pending.remove(address) != nil else { return }
            if polling == address { polling = nil }
            if let i = Self.positions.firstIndex(of:address) { lastFader[i+1] = value }
            onRead?(address,value)
            return
        }
        guard report[4] == 3 else { return }
        var words: [UInt16] = []
        var i = 5
        while i + 1 < n - 2 {
            words.append(UInt16(report[i]) | (UInt16(report[i + 1]) << 8))
            i += 2
        }

        // A packet is a list of (address, value) pairs. Faders arrive as two pairs with the
        // same value (both addresses of one fader); button releases arrive as a state pair
        // followed by the button pair. Handle every pair independently.
        var unknown: [String] = []
        var i2 = 0
        while i2 + 1 < words.count {
            let addr = words[i2], value = words[i2 + 1]
            i2 += 2
            if let (idx, _) = g3FaderNames[addr] {
                // Arena 3.3.2 DeviceFaderSync reads 202e + 3*i. The preceding
                // register is the software target and must not defeat pickup.
                if idx <= 4 && Int(addr) != 0x202e + 3 * (idx - 1) { continue }
                if idx == 5 {
                    // The Windows trace contains 58 paired absolute reports. Ignore lone writes.
                    guard addr == 0x203a, value <= 100, words.count == 4,
                          words[2] == 0x2039, words[3] == value else { continue }
                }
                guard value <= 100 else { continue }
                if polling == addr { polling = nil }
                pending.remove(addr)
                let v = min(100, Int(value))
                if lastFader[idx] != v {
                    lastFader[idx] = v
                    onEvent?(.fader(index: idx, value: v))
                }
            } else if let btn = g3ButtonNames[addr] {
                guard value == 1 || value == 2 else { continue }
                onEvent?(.button(btn, pressed: value == 2))
            } else if (addr == 0x2058 || addr == 0x205e || Self.lighting.contains(addr)) && Self.valid(addr,Int(value)) {
                pending.remove(addr)
                onRead?(addr,Int(value))
            } else if g3StateAddresses.contains(addr) {
                // state mirrors (button LED state etc.) — not interesting
            } else {
                if (0x2000...0x20ff).contains(addr), !Self.reads.contains(addr), value == 1 || value == 2 {
                    onCandidate?(addr,Int(value))
                }
                unknown.append(String(format: "0x%04x=%d", addr, value))
            }

        }
        if !unknown.isEmpty {
            onEvent?(.unknown("unmapped " + unknown.joined(separator: " ")))
        }
    }

}

// Learn only unknown, checksum-validated notifications. Require two complete cycles.
struct EncoderLearner {
    private var down:UInt16?
    private var prior:UInt16?
    mutating func released(_ address:UInt16,_ value:Int) -> Bool {
        if value == 2 { down = address; return false }
        defer { down = nil }
        return value == 1 && down == address
    }
    mutating func accept(_ address:UInt16,_ value:Int) -> Bool {
        guard released(address,value) else { return false }
        defer { prior = address }
        return prior == address
    }
}

// Arena 3.3.2 at 0x140138803: only a press advances the standard DSP cycle.
struct G3NoiseButton {
    private var held = false
    private var waiting = 0
    mutating func receive(_ pressed: Bool) {
        if pressed && !held { waiting = (waiting + 1) % 3 }
        held = pressed
    }
    mutating func next(from value: Int?) -> Int? {
        guard waiting > 0, let value else { return nil }
        defer { waiting = 0 }
        return ((value == 3 ? 2 : value) + waiting) % 3
    }
}
