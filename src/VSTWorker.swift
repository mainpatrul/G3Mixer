import Foundation
import Darwin

// Only the worker touches pipes. The audio callback never waits for the plugin.
final class VSTWorker {
    private let child = Process()
    private let input = Pipe(), output = Pipe()
    private let lock = NSLock()
    private let wake = DispatchSemaphore(value: 0)
    private var stopped = false
    private var incoming = [Float](repeating: 0, count: 32768)
    private var dry = [Float](repeating: 0, count: 32768)
    private var outgoing = [Float](repeating: 0, count: 32768)
    private var written = 0, consumed = 0, produced = 0, readIndex = 0
    private var ready = false
    private var label = "Загрузка VST3…"
    var status: String { lock.lock(); defer { lock.unlock() }; return label }

    private let request = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    func edit() { try? Data().write(to: request) }
    init(path: String, preset: URL? = nil, executable: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/g3-vst-host")) throws {
        guard path.hasSuffix(".vst3"), FileManager.default.fileExists(atPath: path) else { throw MatrixError.message("VST3 не найден") }
        signal(SIGPIPE, SIG_IGN)
        child.executableURL = executable
        child.arguments = [path]
        if let preset {
            try FileManager.default.createDirectory(at: preset.deletingLastPathComponent(), withIntermediateDirectories: true)
            child.executableURL = executable.deletingLastPathComponent().appendingPathComponent("g3-fx")
            child.arguments = [path, preset.path, request.path]
        }
        child.standardInput = input
        child.standardOutput = output
        try child.run()
        DispatchQueue.global(qos: .userInitiated).async { self.run() }
    }
    func submit(_ pcm: UnsafeMutablePointer<Float>, count: Int, wet: Float = 1) {
        guard lock.try() else { return }
        defer { lock.unlock() }
        guard !stopped, ready, written - consumed + count <= incoming.count else { return }
        for i in 0..<count { incoming[(written+i)&32767] = pcm[i] }
        written += count
        if produced - readIndex >= count {
            let amount = max(0, min(1, wet))
            for i in 0..<count {
                let j = (readIndex+i)&32767
                pcm[i] = dry[j]*(1-amount) + outgoing[j]*amount
            }
            readIndex += count
        }
        wake.signal()
    }
    private func receive(_ size: Int, timeout: Int32) -> Data? {
        var result = Data()
        var p = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        while result.count < size {
            guard poll(&p, 1, timeout) > 0 else { return nil }
            var buf = [UInt8](repeating: 0, count: size-result.count)
            let n = read(p.fd, &buf, buf.count)
            guard n > 0 else { return nil }
            result.append(contentsOf: buf.prefix(n))
        }
        return result
    }
    private func run() {
        defer { stop() }
        guard let header = receive(8, timeout: 8000), header.withUnsafeBytes({ $0.loadUnaligned(as: UInt32.self) }) == 0x47335633 else { return }
        let latency = header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self) }
        lock.lock(); ready = true; label = "VST3 активен · задержка плагина \(latency) сэмплов + буфер"; lock.unlock()
        var block = [Float](repeating: 0, count: 256)
        while true {
            lock.lock()
            if stopped { lock.unlock(); return }
            if written-consumed < 256 {
                lock.unlock()
                if !child.isRunning { return }
                _ = wake.wait(timeout: .now()+0.25)
                continue
            }
            for i in 0..<256 { block[i] = incoming[(consumed+i)&32767] }
            consumed += 256
            lock.unlock()
            do { try input.fileHandleForWriting.write(contentsOf: block.withUnsafeBytes { Data($0) }) }
            catch { return }
            guard let data = receive(1024, timeout: 500) else { return }
            data.withUnsafeBytes { bytes in
                lock.lock()
                if produced-readIndex+256 <= outgoing.count {
                    for i in 0..<256 {
                        dry[(produced+i)&32767] = block[i]
                        outgoing[(produced+i)&32767] = bytes.loadUnaligned(fromByteOffset: i*4, as: Float.self)
                    }
                    produced += 256
                }
                lock.unlock()
            }
        }
    }
    func stop() {
        lock.lock()
        if stopped { lock.unlock(); return }
        stopped = true; label = "VST3 недоступен · звук идёт без плагина"; lock.unlock()
        wake.signal()
        try? FileManager.default.removeItem(at: request)
        try? input.fileHandleForWriting.close()
        let process = child
        DispatchQueue.global().asyncAfter(deadline: .now()+0.75) {
            if process.isRunning { process.terminate() }
        }
    }
}
