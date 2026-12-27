import Foundation

@main struct DeepFilterBench {
    static func main() throws {
        guard CommandLine.arguments.count == 3 else { print("deepfilter-bench <libdf.dylib> <model.tar.gz>"); exit(1) }
        let start = Date()
        let runtime = try DeepFilterRuntime(library: CommandLine.arguments[1], model: CommandLine.arguments[2])
        print("init seconds=\(Date().timeIntervalSince(start))")
        let input = UnsafeMutablePointer<Float>.allocate(capacity: 480)
        let output = UnsafeMutablePointer<Float>.allocate(capacity: 480)
        defer { input.deallocate(); output.deallocate() }
        var rng: UInt64 = 12345
        var times: [Double] = []; var inEnergy: Double = 0; var outEnergy: Double = 0
        for frame in 0..<400 {
            for i in 0..<480 {
                rng = rng &* 6364136223846793005 &+ 1
                input[i] = (Float(rng >> 40) / Float(1 << 24) - 0.5) * 0.03464
            }
            let t = Date()
            for state in [runtime.left, runtime.right] { _ = runtime.process(state, input, output) }
            times.append(Date().timeIntervalSince(t) * 1000)
            precondition((0..<480).allSatisfy { output[$0].isFinite })
            if frame > 100 {
                for i in 0..<480 { inEnergy += Double(input[i] * input[i]); outEnergy += Double(output[i] * output[i]) }
            }
        }
        times.sort()
        print("stereo frame480: median_ms=\(times[200]), p95_ms=\(times[380]), budget_ms=10")
        print("stationary noise gain_dB=\(10 * log10(outEnergy / inEnergy)); finite output PASS. Speech quality and end-to-end delay not tested.")
    }
}
