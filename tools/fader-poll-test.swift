import Foundation
func logLine(_ line: String) { print(line) }
@main struct PollTest {
    static func main() {
        let hid = G3HID()
        var counts = [Int](repeating:0,count:4)
        var last = [Int](repeating:-1,count:4)
        hid.onRead = { address,value in
            guard let index = G3HID.positions.firstIndex(of:address) else { return }
            counts[index] += 1
            last[index] = value
        }
        hid.onConnect = { hid.requestState() }
        hid.start()
        let timer = Timer.scheduledTimer(withTimeInterval:0.04,repeats:true) { _ in hid.pollPosition() }
        RunLoop.main.run(until: Date(timeIntervalSinceNow:3.4))
        timer.invalidate()
        print("Read counts",counts,"positions",last)
        if counts.contains(where: { $0 < 10 }) { exit(1) }
    }
}
