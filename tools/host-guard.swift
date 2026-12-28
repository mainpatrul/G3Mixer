import Foundation
import IOKit.hid
import Darwin
import CoreAudio

// Only change the normal output. Never overwrite a later manual selection.
private struct OutputLease {
    let dry: Bool
    private var previous: String?
    init(dry: Bool) { self.dry = dry }
    private func property(_ selector: UInt32) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector:selector,mScope:kAudioObjectPropertyScopeGlobal,mElement:0)
    }
    private func uid(_ id:UInt32) -> String? {
        var a = property(kAudioDevicePropertyDeviceUID), size = UInt32(MemoryLayout<CFString?>.size)
        var ref: Unmanaged<CFString>?
        guard AudioObjectGetPropertyData(id,&a,0,nil,&size,&ref) == 0 else { return nil }
        return ref?.takeRetainedValue() as String?
    }
    private func current() -> String? {
        var a = property(kAudioHardwarePropertyDefaultOutputDevice), size:UInt32 = 4, id:UInt32 = 0
        guard AudioObjectGetPropertyData(1,&a,0,nil,&size,&id) == 0 else { return nil }
        return uid(id)
    }
    private func select(_ target:String) -> Bool {
        var list = property(kAudioHardwarePropertyDevices), size:UInt32 = 0
        guard AudioObjectGetPropertyDataSize(1,&list,0,nil,&size) == 0, size > 0 else { return false }
        var ids = [UInt32](repeating:0,count:Int(size)/4)
        guard AudioObjectGetPropertyData(1,&list,0,nil,&size,&ids) == 0,
              var id = ids.first(where:{ uid($0) == target }) else { return false }
        var a = property(kAudioHardwarePropertyDefaultOutputDevice)
        guard AudioObjectSetPropertyData(1,&a,0,nil,4,&id) == 0 else { return false }
        for _ in 0..<40 {
            if current() == target { return true }
            Thread.sleep(forTimeInterval:0.02)
        }
        return false
    }
    mutating func acquire() -> Bool {
        guard previous == nil else { return false }
        if dry { previous = "test"; return true }
        guard let old = current() else { return false }
        if old == "G3Router_UID" { previous = old; return true }
        previous = old
        return select("G3Router_UID")
    }
    func restore() -> Bool {
        guard let previous, !dry else { return true }
        guard current() == "G3Router_UID" else { return true }
        if !VirtualChannels.uids.contains(previous), select(previous) { return true }
        return VirtualChannels.fallback()
    }
}

enum GuardError: Error { case transport(String) }

final class GuardTransport {
    let manager: IOHIDManager
    let device: IOHIDDevice
    let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
    var acknowledged = false
    init() throws {
        manager = IOHIDManagerCreate(kCFAllocatorDefault, 0)
        IOHIDManagerSetDeviceMatching(manager, [kIOHIDVendorIDKey: 0x352f, kIOHIDProductIDKey: 0x0010, kIOHIDPrimaryUsagePageKey: 12, kIOHIDPrimaryUsageKey: 1] as CFDictionary)
        guard IOHIDManagerOpen(manager, 0) == kIOReturnSuccess,
              let matches = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>, matches.count == 1,
              let d = matches.first else { throw GuardError.transport("Expected exactly one G3 consumer HID") }
        device = d
        guard IOHIDDeviceOpen(d, 0) == kIOReturnSuccess else { throw GuardError.transport("HID open failed") }
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(d, buffer, 4096, { context, result, _, _, _, report, count in
            guard let context, result == kIOReturnSuccess, count >= 9, report[0] == 0xc4 else { return }
            let length = Int(report[1]) | (Int(report[2]) << 8)
            guard length >= 9, length <= count, report[4] == 2, report[5] == 0, report[6] == 0 else { return }
            var sum = 0
            for i in 0..<(length - 2) { sum += Int(report[i]) }
            let checksum = Int(report[length - 2]) | (Int(report[length - 1]) << 8)
            guard ((-sum) & 65535) == checksum else { return }
            Unmanaged<GuardTransport>.fromOpaque(context).takeUnretainedValue().acknowledged = true
        }, context)
        IOHIDDeviceScheduleWithRunLoop(d, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
    }
    func write(_ bytes: [UInt8]) throws {
        acknowledged = false
        let result = bytes.withUnsafeBufferPointer { IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, 0, $0.baseAddress!, $0.count) }
        guard result == kIOReturnSuccess else { throw GuardError.transport("SetReport \(String(result, radix: 16))") }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.6
        while !acknowledged && ProcessInfo.processInfo.systemUptime < deadline {
            CFRunLoopRunInMode(CFRunLoopMode.defaultMode, 0.01, false)
        }
        guard acknowledged else { throw GuardError.transport("ACK timeout") }
    }
    deinit {
        IOHIDDeviceUnscheduleFromRunLoop(device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDDeviceClose(device, 0); IOHIDManagerClose(manager, 0); buffer.deallocate()
    }
}

@main struct HostGuard {
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        if CommandLine.arguments.contains("--channels") {
            guard VirtualChannels.publish(true) else { VirtualChannels.publish(false); exit(1) }
            while readLine() != nil {}
            VirtualChannels.publish(false)
            return
        }
        let dry = CommandLine.arguments.contains("--dry-run")
        guard dry || CommandLine.arguments.contains("--watchdog") else { fputs("Use --watchdog or --dry-run\n", stderr); exit(1) }
        let transport: GuardTransport?
        do { transport = dry ? nil : try GuardTransport() }
        catch { print("ERROR \(error)"); fflush(stdout); exit(1) }
        let parent = getppid()
        var armed = false
        var lease = OutputLease(dry:dry)
        var lastBeat = ProcessInfo.processInfo.systemUptime
        var pending = ""
        var litPads = Set<UInt16>()
        func write(_ address: UInt16, _ value: UInt16) throws {
            let bytes = G3HostProtocol.report(address, value)
            if dry { fputs("DRY \(bytes.prefix(11).map { String(format: "%02x", $0) }.joined())\n", stderr) }
            else { try transport!.write(bytes) }
            if [0x204a,0x204d,0x2050,0x2053].contains(address) {
                if value == 2 { litPads.insert(address) } else { litPads.remove(address) }
            }
        }
        func restore() -> Bool {
            guard armed else { return true }
            var ok = lease.restore()
            for (address, value) in G3HostProtocol.restore {
                do { try write(address, value) } catch { ok = false; fputs("restore: \(error)\n", stderr) }
            }
            // Audio restore takes priority over clearing playback indicators.
            for address in litPads.sorted() { try? write(address,1) }
            armed = false
            return ok
        }
        func reply(_ value: String) { print(value); fflush(stdout) }
        reply("READY")
        while true {
            CFRunLoopRunInMode(CFRunLoopMode.defaultMode, 0.001, false)
            var fd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN | POLLHUP), revents: 0)
            let polled = poll(&fd, 1, 100)
            if polled > 0 {
                var bytes = [UInt8](repeating: 0, count: 512)
                let count = read(STDIN_FILENO, &bytes, bytes.count)
                if count <= 0 { reply(restore() ? "RESTORED" : "ERROR restore"); return }
                pending += String(decoding: bytes.prefix(count), as: UTF8.self)
                guard pending.count <= 1024 else { _ = restore(); exit(1) }
                while let newline = pending.firstIndex(of: "\n") {
                    let command = String(pending[..<newline]); pending.removeSubrange(...newline)
                    switch command {
                    case "HOST" where !armed:
                        armed = true
                        do {
                            for (address, value) in G3HostProtocol.enter { try write(address, value) }
                            lastBeat = ProcessInfo.processInfo.systemUptime; reply("HOST")
                        } catch { _ = restore(); reply("ERROR \(error)"); return }
                    case "ROUTER" where armed: reply(lease.acquire() ? "ROUTER" : "FAILED")
                    case "BEAT": lastBeat = ProcessInfo.processInfo.systemUptime
                    case let line where armed && line.hasPrefix("CONTROL "):
                        let words = line.split(separator:" ")
                        guard words.count == 3, let a = UInt16(words[1]), let v = UInt16(words[2]),
                              G3HostProtocol.control(a,v) else { reply("INVALID"); continue }
                        do { try write(a,v); reply("CONTROL") }
                        catch { reply("FAILED") }
                    case let line where armed && line.hasPrefix("DISPLAY "):
                        let words = line.split(separator: " ")
                        guard words.count == 3, let a = UInt16(words[1]), let v = UInt16(words[2]),
                              G3HostProtocol.display(a, v) else { reply("INVALID"); continue }
                        do { try write(a, v); reply("DISPLAY") }
                        catch { reply("FAILED") }
                    case "RESTORE": reply(restore() ? "RESTORED" : "ERROR restore"); return
                    default: _ = restore(); reply("ERROR invalid command"); return
                    }
                }
            }
            let elapsed = ProcessInfo.processInfo.systemUptime - lastBeat
            if (armed && elapsed > 3) || (!armed && elapsed > 30) {
                // Stop a hung parent first so the restored direct path cannot double its PCM.
                if armed && !dry && getppid() == parent {
                    kill(parent, SIGKILL)
                    Thread.sleep(forTimeInterval: 0.15)
                }
                reply(restore() ? "RESTORED" : "ERROR restore"); return
            }
        }
    }
}
