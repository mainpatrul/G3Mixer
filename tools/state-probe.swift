import Foundation
func logLine(_ line: String) { print(line) }

@main struct StateProbe {
    static func main() {
        let hid = G3HID()
        var values = [UInt16:Int]()
        hid.onRead = { address,value in
            values[address] = value
            print(String(format:"read %04x = %d",address,value))
        }
        hid.onConnect = { hid.requestState() }
        hid.start()
        RunLoop.main.run(until: Date(timeIntervalSinceNow:2.5))
        print("Readback",values.count,"of",G3HID.reads.count)
        if values.count != G3HID.reads.count { exit(1) }
    }
}
