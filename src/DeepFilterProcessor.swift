import Foundation
import Darwin

// Native libDF C API. Inference runs on a dedicated worker, not the HAL callback.
final class DeepFilterRuntime {
    typealias Create = @convention(c) (UnsafePointer<CChar>, Float, UnsafePointer<CChar>?) -> UnsafeMutableRawPointer?
    typealias FrameLength = @convention(c) (UnsafeMutableRawPointer) -> UInt
    typealias ProcessFrame = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>) -> Float
    typealias Free = @convention(c) (UnsafeMutableRawPointer) -> Void
    typealias SetBeta = @convention(c) (UnsafeMutableRawPointer, Float) -> Void
    let handle: UnsafeMutableRawPointer
    let left: UnsafeMutableRawPointer
    let right: UnsafeMutableRawPointer
    let process: ProcessFrame
    let free: Free
    init(library: String, model: String) throws {
        guard FileManager.default.fileExists(atPath: model), let h = dlopen(library, RTLD_NOW | RTLD_LOCAL) else { throw MatrixError.message("DeepFilter: нет native dylib/модели") }
        func symbol<T>(_ name: String, _ type: T.Type) throws -> T {
            guard let p = dlsym(h, name) else { throw MatrixError.message("DeepFilter: нет \(name)") }
            return unsafeBitCast(p, to: T.self)
        }
        do {
            let create = try symbol("df_create", Create.self)
            let length = try symbol("df_get_frame_length", FrameLength.self)
            let release = try symbol("df_free", Free.self)
            let beta = try symbol("df_set_post_filter_beta", SetBeta.self)
            let process = try symbol("df_process_frame", ProcessFrame.self)
            guard let l = model.withCString({ create($0, 35, nil) }) else { throw MatrixError.message("DeepFilter: create L") }
            guard let r = model.withCString({ create($0, 35, nil) }) else { release(l); throw MatrixError.message("DeepFilter: create R") }
            guard length(l) == 480, length(r) == 480 else { release(l); release(r); throw MatrixError.message("DeepFilter: ожидался hop 480") }
            beta(l, 0.05); beta(r, 0.05)
            handle = h; left = l; right = r; self.process = process; free = release
        } catch { dlclose(h); throw error }
    }
    deinit { free(left); free(right); dlclose(handle) }
}

final class DeepFilterProcessor {
    private let runtime: DeepFilterRuntime
    private let lock = NSLock()
    private let wake = DispatchSemaphore(value: 0)
    private let done = DispatchGroup()
    private let queue = DispatchQueue(label: "g3.deepfilter", qos: .userInitiated)
    private var stopped = false
    private var input = [Float](repeating: 0, count: 32768)
    private var output = [Float](repeating: 0, count: 32768)
    private var inRead = 0, inWrite = 0, inCount = 0
    private var outRead = 0, outWrite = 0, outCount = 0
    init(library: String, model: String) throws {
        runtime = try DeepFilterRuntime(library: library, model: model)
        // Two hops of scheduling reserve; exact end-to-end delay must be measured.
        outWrite = 1920; outCount = 1920
        done.enter()
        queue.async { self.run(); self.done.leave() }
    }
    // Audio thread: bounded copies; on contention return silence instead of waiting.
    func submit(_ buffer: UnsafeMutablePointer<Float>, count: Int) {
        guard lock.try() else { buffer.update(repeating: 0, count: count); return }
        guard count <= input.count - inCount else {
            lock.unlock(); buffer.update(repeating: 0, count: count); return
        }
        for i in 0..<count { input[inWrite] = buffer[i]; inWrite = (inWrite + 1) % input.count }
        inCount += count
        let ready = min(count, outCount)
        for i in 0..<ready { buffer[i] = output[outRead]; outRead = (outRead + 1) % output.count }
        if ready < count { buffer.advanced(by: ready).update(repeating: 0, count: count - ready) }
        outCount -= ready
        lock.unlock(); wake.signal()
    }
    private func run() {
        let l = UnsafeMutablePointer<Float>.allocate(capacity: 480)
        let r = UnsafeMutablePointer<Float>.allocate(capacity: 480)
        let ol = UnsafeMutablePointer<Float>.allocate(capacity: 480)
        let or = UnsafeMutablePointer<Float>.allocate(capacity: 480)
        defer { l.deallocate(); r.deallocate(); ol.deallocate(); or.deallocate() }
        while true {
            wake.wait()
            while true {
                lock.lock()
                if stopped { lock.unlock(); return }
                guard inCount >= 960 else { lock.unlock(); break }
                for i in 0..<480 {
                    l[i] = input[inRead]; inRead = (inRead + 1) % input.count
                    r[i] = input[inRead]; inRead = (inRead + 1) % input.count
                }
                inCount -= 960; lock.unlock()
                _ = runtime.process(runtime.left, l, ol)
                _ = runtime.process(runtime.right, r, or)
                lock.lock()
                if output.count - outCount >= 960 {
                    for i in 0..<480 {
                        output[outWrite] = ol[i]; outWrite = (outWrite + 1) % output.count
                        output[outWrite] = or[i]; outWrite = (outWrite + 1) % output.count
                    }
                    outCount += 960
                }
                lock.unlock()
            }
        }
    }
    func stop() { lock.lock(); stopped = true; lock.unlock(); wake.signal(); done.wait() }
}
