import Foundation
func logLine(_ line: String) {}
@main struct Replay {
    static func main() throws {
        for file in CommandLine.arguments.dropFirst() {
            let records = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: file))) as! [[String:Any]]
            let device = G3HID()
            var version = ""
            device.onVersion = { version = $0 }
            var counts = [Int](repeating: 0, count: 5)
            var released = [String:Int]()
            device.onEvent = { event in
                switch event {
                case let .fader(i,v): precondition((0...100).contains(v)); counts[i-1] += 1
                case let .button(b,false): released[b.rawValue, default: 0] += 1
                default: break
                }
            }
            for record in records where record["endpoint"] as? String == "0x81" {
                let hex = Array((record["frame"] as! String).utf8)
                let bytes = stride(from: 0, to: hex.count, by: 2).map { UInt8(String(decoding: hex[$0...$0+1], as: UTF8.self),radix:16)! }
                device.handle(bytes, bytes.count)
            }
            if records.contains(where:{ $0["command"] as? Int == 6 && $0["endpoint"] as? String == "0x81" }) {
                precondition(version == "MCU 1.1.0 (0)   ·   OTG 1.1.0   ·   DSP 0.1.0")
                print("PASS",version)
            }
            print((file as NSString).lastPathComponent, counts, released)
            if file.contains("g3-full (2)") {
                precondition(counts.allSatisfy { $0 > 0 })
                for name in ["mute1","mute2","mute3","mute4","mode"] { precondition(released[name] != nil) }
            }
        }
        let d = G3HID()
        precondition(Array(G3HID.query(0x2058)!.prefix(9)) == [196,9,0,0,4,88,32,183,254])
        precondition(G3HID.query(0x2102) == nil)
        var snapshot = [UInt16:Int]()
        d.onRead = { snapshot[$0] = $1 }
        d.onEvent = { _ in preconditionFailure("readback triggered an input event") }
        for address in G3HID.reads {
            let frame = G3HID.query(address)!
            precondition(frame.count == 64 && frame[4] == 4)
            var reply = Array(frame.prefix(7)) + [UInt8(address == 0x2058 ? 0 : address == 0x205e ? 3 : G3HID.lighting.contains(address) ? 1 : 37),0]
            reply[1] = 11
            let sum = -reply.reduce(0) { $0 + Int($1) }
            reply += [UInt8(truncatingIfNeeded:sum),UInt8(truncatingIfNeeded:sum >> 8)]
            d.handle(reply,reply.count)
            reply[7] = 1
            d.handle(reply,reply.count)
        }
        precondition(snapshot.count == G3HID.reads.count && snapshot[0x205e] == 3 && snapshot[0x2058] == 0 && snapshot[0x2037] == 37)
        precondition(!G3HID.valid(0x2058,2) && !G3HID.valid(0x205e,4) && !G3HID.valid(0x205f,1))
        print("PASS read-only HID frames, checksum, state vs gestures")
        var values = [Int]()
        d.onEvent = { if case let .fader(_,v) = $0 { values.append(v) } }
        for address: UInt8 in [0x2d,0x2e] {
            var bytes: [UInt8] = [196,11,0,0,3,address,32,55,0]
            let sum = -bytes.reduce(0) { $0 + Int($1) }
            bytes += [UInt8(truncatingIfNeeded: sum), UInt8(truncatingIfNeeded: sum >> 8)]
            d.handle(bytes, bytes.count)
            if address == 0x2d { precondition(values.isEmpty) }
            bytes[7] = 23
            d.handle(bytes, bytes.count)
        }
        precondition(values == [55])
    }
}
