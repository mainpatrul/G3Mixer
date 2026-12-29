import Foundation
import Darwin

// Owned exclusively by the audio control queue. Child restores on pipe EOF/crash.
final class G3HostClient {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var pending = ""
    init() throws {
        signal(SIGPIPE, SIG_IGN)
        process.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/g3-host-guard")
        process.arguments = ["--watchdog"]
        process.standardInput = input; process.standardOutput = output
        try process.run()
        try input.fileHandleForReading.close(); try output.fileHandleForWriting.close()
        guard try readLine(timeout: 3) == "READY" else { throw MatrixError.message("G3: helper не открыл HID") }
    }
    private func send(_ line: String) throws { try input.fileHandleForWriting.write(contentsOf: Data((line + "\n").utf8)) }
    private func readLine(timeout: Double) throws -> String {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            if let newline = pending.firstIndex(of: "\n") {
                let line = String(pending[..<newline]); pending.removeSubrange(...newline); return line
            }
            var fd = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN | POLLHUP), revents: 0)
            if poll(&fd, 1, 50) > 0 {
                var bytes = [UInt8](repeating: 0, count: 512)
                let count = read(fd.fd, &bytes, bytes.count)
                guard count > 0 else { throw MatrixError.message("G3: helper завершился") }
                pending += String(decoding: bytes.prefix(count), as: UTF8.self)
            }
        }
        throw MatrixError.message("G3: timeout helper; direct path должен восстановить watchdog")
    }
    func routeDefault() throws {
        try send("ROUTER")
        guard try readLine(timeout:3) == "ROUTER" else { throw MatrixError.message("Не удалось переключить выход на G3 Router") }
    }
    func enter() throws {
        try send("HOST")
        let result = try readLine(timeout: 5)
        guard result == "HOST" else { throw MatrixError.message(result) }
    }
    private var displayed: [UInt16: UInt16] = [:]
    func isLitPad(_ address: UInt16) -> Bool { displayed[address] == 2 }
    private var displayFailed = false
    // At most one outstanding write. The next tick reads the newest state, never a backlog.
    func syncNext(_ state: [(UInt16, UInt16)]) throws {
        guard !displayFailed, let (address, value) = state.first(where: { displayed[$0.0] != $0.1 }) else { return }
        try send("DISPLAY \(address) \(value)")
        guard try readLine(timeout: 1.2) == "DISPLAY" else {
            displayFailed = true
            throw MatrixError.message("Нет подтверждения индикации G3")
        }
        displayed[address] = value
    }
    func control(_ address:UInt16,_ value:UInt16) throws {
        try send("CONTROL \(address) \(value)")
        guard try readLine(timeout:1.2) == "CONTROL" else {
            throw MatrixError.message("G3 не подтвердила команду")
        }
    }
    func heartbeat() throws {
        guard process.isRunning else { throw MatrixError.message("G3 watchdog завершился") }
        try send("BEAT")
    }
    func restore() throws {
        try send("RESTORE")
        let result = try readLine(timeout: 5)
        guard result == "RESTORED" else { throw MatrixError.message(result) }
    }
    deinit { try? input.fileHandleForWriting.close(); try? output.fileHandleForReading.close() }
}

// Separate from the HID watchdog: the audio endpoints must exist before engine.start.
// Closing the pipe also releases the devices if the UI crashes.
final class VirtualChannelSession {
    private var child: Process?
    private var writer: FileHandle?
    func activate() throws {
        if child?.isRunning == true {
            guard VirtualChannels.publish(true) else { throw MatrixError.message("G3 · Core Audio unavailable") }
            return
        }
        let process = Process(), pipe = Pipe()
        process.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/g3-host-guard")
        process.arguments = ["--channels"]
        process.standardInput = pipe
        try process.run()
        child = process
        writer = pipe.fileHandleForWriting
        try? pipe.fileHandleForReading.close()
        guard process.isRunning else { throw MatrixError.message("G3 · Audio helper unavailable") }
    }
    func end() {
        // An idle controller (including previews/tests) never owns another session's HAL endpoints.
        guard let process = child else { return }
        try? writer?.close()
        if process.isRunning { process.waitUntilExit() }
        writer = nil
        child = nil
        // The helper unpublishes on EOF. Only repair an abnormal exit.
        if process.terminationStatus != 0 { VirtualChannels.publish(false) }
    }
}
