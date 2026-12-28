import Foundation
enum MatrixError:Error { case message(String) }
@main struct Test {
    static func main() throws {
        let p = try DeepFilterProcessor(library:"build/df/target/release/libdf.dylib",model:"build/df/models/DeepFilterNet3_ll_onnx.tar.gz")
        defer { p.stop() }
        var x = [Float](repeating:0.1,count:16384)
        p.submit(&x,count:x.count)
        precondition(p.bypassing && x.allSatisfy{$0 == 0.1})
        for _ in 0..<100 { p.submit(&x,count:960) }
        for _ in 0..<12 {
            p.submit(&x,count:960)
            Thread.sleep(forTimeInterval:0.03)
        }
        precondition(!p.bypassing && x.allSatisfy(\.isFinite))
        print("PASS DeepFilter overload dry signal and recovery")
    }
}
