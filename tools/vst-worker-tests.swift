import Foundation
enum MatrixError: Error { case message(String) }
@main struct Test {
    static func main() throws {
        let hosts = ["dist", "console"].map {
            URL(fileURLWithPath: "build/\($0)/G3Mixer.app/Contents/MacOS/g3-vst-host").standardizedFileURL
        }
        guard let host = hosts.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw MatrixError.message("Build G3 Mixer before running tests")
        }
        let path = URL(fileURLWithPath: "build/test/Gain.vst3").standardizedFileURL.path
        let fx = try VSTWorker(path: path, executable: host)
        defer { fx.stop() }
        var wet = 0
        for _ in 0..<90 {
            var samples = [Float](repeating: 0.5, count: 1024)
            fx.submit(&samples, count: 1024)
            if samples[0] == 0.25 {
                precondition(samples[1] == 0.125 && samples[1023] == 0.125)
                wet += 1
            }
            Thread.sleep(forTimeInterval: 0.011)
        }
        print("Processed buffers",wet,fx.status)
        precondition(wet > 60)
        var blend = [Float](repeating: 0.5, count: 1024)
        fx.submit(&blend, count: 1024, wet: 0.5)
        precondition(blend[0] == 0.375 && blend[1] == 0.3125)
        fx.stop()
        var samples = [Float](repeating: 0.3, count: 256)
        fx.submit(&samples, count: 256)
        precondition(samples.allSatisfy { $0 == 0.3 })
    }
}
