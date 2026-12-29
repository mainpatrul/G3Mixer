import Foundation
import CoreAudio
import AVFoundation
import AppKit

enum MatrixError: Error, CustomStringConvertible {
    case message(String)
    var description: String { switch self { case .message(let s): return s } }
}

func matrixDevices() -> [AudioObjectID] {
    var a = g3addr(kAudioHardwarePropertyDevices); var n: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(G3_SYSTEM, &a, 0, nil, &n) == 0 else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(n) / 4)
    guard AudioObjectGetPropertyData(G3_SYSTEM, &a, 0, nil, &n, &ids) == 0 else { return [] }
    return ids
}

func matrixStreams(_ dev: AudioObjectID, _ scope: AudioObjectPropertyScope) -> [AudioObjectID] {
    var a = g3addr(kAudioDevicePropertyStreams, scope); var n: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(dev, &a, 0, nil, &n) == 0 else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(n) / 4)
    guard AudioObjectGetPropertyData(dev, &a, 0, nil, &n, &ids) == 0 else { return [] }
    return ids
}

// Lifecycle calls on one control queue. Callback uses a try-lock, never waits for UI/IO.
// Stereo streams and optional six-pair Router share interleaved Float32/48kHz.
// Aggregate drift compensation handles the USB/virtual/tap clock domains.
final class MatrixEngine {
    private var aggregate: AudioObjectID = 0
    private var proc: AudioDeviceIOProcID?
    private var taps: [AppTap] = []
    private var inputs: [(String, Int, Int)] = [] // source, buffer, first channel
    private func levels(_ value: MatrixSettings) -> [SIMD3<Float>] {
        inputs.map { source, _, _ in
            if source.hasPrefix("return:") { return .zero }
            func level(_ bus: MixBus) -> Float {
                return value.effective(value.source(for:source),bus) * value.inputLevel(source)
            }
            return SIMD3(level(.headphone),level(.stream),level(.chat))
        }
    }
    private var routerIndex: Int?
    private var routerDevice: AudioObjectID?
    private var routerOutput: Int?
    private var routerChanging = false
    private func addRouter(_ index: Int) {
        routerIndex = index
        for (pair, name) in settings.routerSources.enumerated() { inputs.append((name, index, pair * 2)) }
    }
    struct RouterUnavailable:Error, CustomStringConvertible {
        var description:String { g3Text("G3 Router не принял маршруты. Повтори подключение.","G3 Router rejected the routing table. Reconnect the mixer.") }
    }
    // A visible stream is not proof that the driver's route table is usable.
    // Retry only before activation, never while a route is in use.
    static func startWithRouterRecovery(start:() throws -> Void, repair:() -> Bool) throws {
        for attempt in 0...3 {
            do { try start(); return }
            catch let failure as RouterUnavailable {
                guard attempt < 3, repair() else { throw failure }
            }
        }
    }
    static func readRouterMap(_ device:AudioObjectID) -> [String:Int]? {
        var property = g3addr(0x6772746D)
        var ref:Unmanaged<CFPropertyList>?
        var size = UInt32(MemoryLayout.size(ofValue:ref))
        let status = withUnsafeMutablePointer(to:&ref) { AudioObjectGetPropertyData(device,&property,0,nil,&size,$0) }
        guard status == noErr else { return nil }
        return ref?.takeRetainedValue() as? [String:Int]
    }
    private func configureRouter(_ device: AudioObjectID, _ value: MatrixSettings) throws {
        var property = g3addr(0x6772746D)
        guard value.routerFits else { throw MatrixError.message("Нет свободной стереопары G3 Router. Объедини приложения в группу.") }
        let map = value.routerMap
        let dictionary = map as CFDictionary
        var ref = Unmanaged.passUnretained(dictionary)
        let size = UInt32(MemoryLayout.size(ofValue: ref))
        let status = withExtendedLifetime(dictionary) {
            withUnsafePointer(to: &ref) { AudioObjectSetPropertyData(device, &property, 0, nil, size, $0) }
        }
        if status == kAudioHardwareUnspecifiedError { throw RouterUnavailable() }
        guard status == noErr else { throw MatrixError.message("G3 Router — ошибка назначения приложений \(status)") }
        if proc == nil && Self.readRouterMap(device) != map { throw RouterUnavailable() }
    }
    private var outputs: [(MixBus, Int)] = []
    private var inputCount = 0
    private var outputCount = 0
    private let lock = NSLock()
    private var settings = MatrixSettings()
    // Approximate Arena's 0x1400db0b0 envelope at the processed stereo input.
    private var heldPeaks: [Float] = []
    private static let decay: Float = pow(10,-0.5/(20*48000))
    private var gains: [SIMD3<Float>] = []
    private var targets: [SIMD3<Float>] = []
    private var peaks: [String: Float] = [:]
    private var callbacks = 0
    private var topologyErrors = 0
    private var monitoring = false
    private var directMic = false
    func directMonitoring(_ on:Bool) {
        lock.lock(); directMic = on; lock.unlock()
    }
    private var monitorOutputAllowed = false
    private struct Voice {
        var samples: [Float] = []
        var position = 0
        var mode = "once"
    }
    private var paused = [Int](repeating:0,count:4)
    private var voices = Array(repeating: Voice(), count: 4)
    private let decodeQueue = DispatchQueue(label: "g3.decode", qos: .userInitiated)
    private var generations = Array(repeating: 0, count: 4)
    private var loading = Array(repeating: false, count: 4)
    private var hpX: [Float] = [0, 0]
    private var hpY: [Float] = [0, 0]
    private var pitch = VoicePitch()
    private var gateGain: Float = 1
    private var vst: [UUID:VSTWorker] = [:]
    private var dsp = MicDSP()
    // Keep audition audio out of all live input and send buffers, including plugin tails.
    // Reserve virtual address space without touching 220 MiB on the first frame.
    // The preview/export snapshots retain the allocation after a new take starts.
    private final class TakeBuffer {
        static let capacity = 96000 * 600
        let data:UnsafeMutablePointer<Float>
        init?() {
            guard let p = calloc(Self.capacity,MemoryLayout<Float>.stride) else { return nil }
            data = p.bindMemory(to:Float.self,capacity:Self.capacity)
        }
        deinit { free(data) }
    }
    private var take:TakeBuffer?
    private var takeLength = 0
    private var recording = false
    private var auditionIndex: Int?
    private var previewGeneration = 0
    private var preparing = false
    private var preview = [Float]()
    private let previewQueue = DispatchQueue(label:"g3.preview",qos:.userInitiated)
    func takeStatus() -> (recording:Bool,playing:Bool,seconds:Double) {
        lock.lock(); defer { lock.unlock() }
        return (recording,preparing || auditionIndex != nil,Double(takeLength)/96000)
    }
    func beginTake() {
        endAudition()
        guard let fresh = TakeBuffer() else { return }
        lock.lock()
        take = fresh
        takeLength = 0
        recording = true
        lock.unlock()
    }
    func exportTake(_ file:URL) throws {
        lock.lock()
        let samples = take, count = recording ? 0 : takeLength
        lock.unlock()
        guard let samples, count > 0 else { throw MatrixError.message("Останови запись XLR перед экспортом") }
        // Stereo Float32 little-endian, 48 kHz. Atomic write keeps the previous file on failure.
        var wav = Data()
        func text(_ s:String) { wav.append(contentsOf:s.utf8) }
        func number<T:FixedWidthInteger>(_ x:T) {
            var n = x.littleEndian
            withUnsafeBytes(of:&n) { wav.append(contentsOf:$0) }
        }
        let length = UInt32(count*4)
        wav.reserveCapacity(count*4+56)
        text("RIFF"); number(length+48); text("WAVEfmt "); number(UInt32(16))
        number(UInt16(3)); number(UInt16(2)); number(UInt32(48000)); number(UInt32(384000))
        number(UInt16(8)); number(UInt16(32)); text("fact"); number(UInt32(4)); number(UInt32(count/2))
        text("data"); number(length)
        withExtendedLifetime(samples) { wav.append(contentsOf:UnsafeRawBufferPointer(start:samples.data,count:count*4)) }
        try wav.write(to:file,options:.atomic)
    }
    func finishTake() {
        lock.lock(); recording = false; lock.unlock()
    }
    func discardTake() {
        endAudition()
        lock.lock(); recording = false; takeLength = 0; take = nil; lock.unlock()
    }
    func endAudition() {
        lock.lock()
        auditionIndex = nil
        previewGeneration += 1
        preparing = false
        preview = []
        lock.unlock()
    }
    // Render a snapshot off the audio thread, with private plugin states and no live buffers.
    func audition(_ value:MatrixSettings, host:URL = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/g3-fx"), failure:@escaping (String)->Void = { _ in }) {
        endAudition()
        lock.lock()
        recording = false
        let count = takeLength, token = previewGeneration
        let source = take
        preparing = count > 0
        lock.unlock()
        guard let source, count > 0 else { return }
        previewQueue.async {
            do {
                let raw = withExtendedLifetime(source) { Array(UnsafeBufferPointer(start:source.data,count:count)) }
                let samples = try Self.processTake(raw,value,host)
                self.lock.lock()
                defer { self.lock.unlock() }
                guard token == self.previewGeneration else { return }
                self.preview = samples
                self.preparing = false
                self.auditionIndex = 0
            } catch {
                self.lock.lock()
                let active = token == self.previewGeneration
                if active { self.preparing = false }
                self.lock.unlock()
                if active { failure(String(describing:error)) }
            }
        }
    }
    static func processTake(_ samples:[Float], _ value:MatrixSettings, _ host:URL) throws -> [Float] {
        let chain = (value.inserts ?? []).filter { !$0.bypass && $0.wet > 0 }
        guard value.bypassAll != true, !chain.isEmpty else { return samples }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        defer { try? FileManager.default.removeItem(at:folder) }
        var pcm = samples
        for item in chain {
            let file = item.id.uuidString + ".bin"
            let preset = folder.appendingPathComponent(file)
            let saved = g3ConfigDir.appendingPathComponent("presets/\(value.profile ?? 0)/" + file)
            if FileManager.default.fileExists(atPath:saved.path) { try FileManager.default.copyItem(at:saved,to:preset) }
            let input = folder.appendingPathComponent("input")
            let output = folder.appendingPathComponent("output")
            var data = pcm.withUnsafeBytes { Data($0) }
            // Flush up to one second of reported latency, rounded to whole 128-frame blocks.
            data.append(Data(count:96000*4 + (1024 - data.count%1024)%1024))
            try data.write(to:input)
            try Data().write(to:output)
            let read = try FileHandle(forReadingFrom:input)
            let write = try FileHandle(forWritingTo:output)
            defer { try? read.close(); try? write.close() }
            let child = Process()
            child.executableURL = host
            child.arguments = [item.path,preset.path,folder.appendingPathComponent("editor").path]
            child.standardInput = read
            child.standardOutput = write
            let done = DispatchSemaphore(value:0)
            child.terminationHandler = { _ in done.signal() }
            try child.run()
            if done.wait(timeout:.now()+max(20,Double(samples.count)/96000)) == .timedOut {
                child.terminate()
                if done.wait(timeout:.now()+1) == .timedOut && child.isRunning { kill(child.processIdentifier,SIGKILL) }
                throw MatrixError.message("VST3 не отвечает")
            }
            let result = try Data(contentsOf:output,options:.mappedIfSafe)
            guard child.terminationStatus == 0, result.count == data.count + 8,
                  result.withUnsafeBytes({ $0.loadUnaligned(as:UInt32.self) }) == 0x47335633 else {
                throw MatrixError.message("Не удалось обработать запись · " + (item.path as NSString).lastPathComponent)
            }
            let delay = result.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset:4,as:UInt32.self)) }
            guard delay <= 48000 else { throw MatrixError.message("Задержка VST3 больше секунды") }
            let wet = min(1,max(0,item.wet))
            result.withUnsafeBytes { bytes in
                for i in pcm.indices {
                    let x = bytes.loadUnaligned(fromByteOffset:8+delay*8+i*4,as:Float.self)
                    pcm[i] = pcm[i]*(1-wet) + (x.isFinite ? x : 0)*wet
                }
            }
        }
        return pcm
    }
    func editor(_ id: UUID) { vst[id]?.edit() }
    private var vstFailure = ""
    var vstStatus: String { ([vstFailure] + vst.values.map { $0.status }).filter { !$0.isEmpty }.joined(separator: " · ") }
    var aiOverloaded: Bool { ai?.bypassing == true }
    private var ai: DeepFilterProcessor?
    private let micScratch = UnsafeMutablePointer<Float>.allocate(capacity: 16384)
    private let scratch = UnsafeMutablePointer<Float>.allocate(capacity: 4 * 16384)

    func refreshTapClients() -> Bool {
        guard #available(macOS 26, *), !taps.isEmpty else { return true }
        let playing = g3audioProcesses().filter { $0.playing }.map { ($0,g3executablePath($0.pid)) }
        var claimed = Set<AudioObjectID>()
        for tap in taps {
            let path = NSWorkspace.shared.urlForApplication(withBundleIdentifier:tap.appName)?.path
            let ids = playing.compactMap { process,exe -> AudioObjectID? in
                let id = process.bundleID ?? ""
                guard id == tap.appName || id.hasPrefix(tap.appName + ".") ||
                        (path.map { exe?.hasPrefix($0 + "/") == true } ?? false) else { return nil }
                return claimed.insert(process.object).inserted ? process.object : nil
            }
            if !tap.refreshClients(ids) { return false }
        }
        return true
    }
    func needsRouting(_ value:MatrixSettings) -> Bool {
        routerDevice != nil && (value.routerMap != settings.routerMap || value.routerSources != settings.routerSources)
    }
    func applyInputLevels(_ value: MatrixSettings) throws {
        if let routerDevice, value.useRouter == true {
            let changed = settings.routerSources != value.routerSources
            // Avoid sending a reassigned stereo pair to the previous strip during HAL updates.
            if changed { lock.lock(); routerChanging = true; lock.unlock() }
            do { try configureRouter(routerDevice,value) }
            catch { lock.lock(); routerChanging = false; lock.unlock(); throw error }
            if changed, let index = routerIndex {
                lock.lock()
                routerChanging = false
                inputs.removeAll { $0.1 == index }
                settings = value
                addRouter(index)
                heldPeaks = Array(repeating:0,count:inputs.count)
                gains = levels(value)
                targets = gains
                lock.unlock()
                update(value)
                return
            }
        }
        update(value)
    }
    private var processors = [String:StripProcessor]()
    private var sendIndex:Int?
    private var stems = [String:StemWriter]()
    private var writeFailed = false
    private var micLevel = UnsafeMutablePointer<Float>.allocate(capacity:8192)
    private let analyzer = ChannelAnalyzer()
    func analyze(_ key:String?) { lock.lock(); analyzer.select(key); lock.unlock() }
    func spectrum() -> [Float] {
        lock.lock(); let copy = analyzer.snapshot(); lock.unlock()
        return ChannelAnalyzer.measure(copy)
    }
    func startStems(_ parent:URL) throws {
        guard !inputs.isEmpty, stems.isEmpty else { throw MatrixError.message("WAV: mixer unavailable") }
        let dir = parent.appendingPathComponent("G3-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
        var next = [String:StemWriter]()
        let sources = inputs.map { $0.0 }.filter { !$0.hasPrefix("return:") } + ["soundpad"]
        for (i,key) in sources.enumerated() {
            let name = key.replacingOccurrences(of:"[^a-zA-Z0-9._-]",with:"_",options:.regularExpression)
            next[key] = try StemWriter(dir.appendingPathComponent("\(i+1)-\(name.prefix(100)).wav"))
        }
        lock.lock(); stems = next; writeFailed = false; lock.unlock()
    }
    func stopStems() {
        lock.lock(); let old = stems; stems = [:]; writeFailed = false; lock.unlock()
        withExtendedLifetime(old) {}
    }
    var stemError:Bool { lock.lock(); defer { lock.unlock() }; return writeFailed }
    func update(_ value: MatrixSettings) {
        apply(value, live:proc != nil)
    }

    // Serialized on the controller queue. Prepare hosts before taking the render lock.
    private var hostPaths = [UUID:String]()
    private var hostProfile = 0
    private func apply(_ value:MatrixSettings, live:Bool,
                       root:URL = g3ConfigDir, host:URL = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/g3-fx")) {
        let newTargets = levels(value)
        let profile = value.profile ?? 0
        var paths = [UUID:String]()
        if live {
            for fx in (value.inserts ?? []) + (value.strips?.values.flatMap { $0.effects } ?? []) {
                paths[fx.id] = fx.path
            }
        }
        var workers = vst
        var retired = [VSTWorker]()
        if paths != hostPaths || profile != hostProfile {
            for (id,worker) in vst where profile != hostProfile || paths[id] != hostPaths[id] {
                retired.append(worker)
                workers[id] = nil
            }
            vstFailure = ""
            for (id,path) in paths where workers[id] == nil {
                let preset = root.appendingPathComponent("presets/\(profile)/\(id.uuidString).bin")
                do { workers[id] = try VSTWorker(path:path,preset:preset,executable:host) }
                catch { vstFailure = "Не загружен " + (path as NSString).lastPathComponent }
            }
            hostPaths = paths
            hostProfile = profile
        }
        lock.lock()
        defer {
            lock.unlock()
            for worker in retired { worker.stop() }
        }
        vst = workers
        settings = value
        for (raw,_,_) in inputs {
            let key = value.source(for:raw)
            if let opt = value.strips?[key], opt.delay != 0 || opt.ducks || opt.dynamics != Dynamics() {
                let processor = processors[raw] ?? StripProcessor()
                processor.configure(opt)
                processors[raw] = processor
            } else { processors[raw] = nil }
        }
        // Resolve mix membership only on edits, outside the real-time render callback.
        targets = newTargets
        dsp.configure(value.dynamics ?? Dynamics())
    }
    func allowMonitorOutput(_ enabled: Bool) { lock.lock(); monitorOutputAllowed = enabled; lock.unlock() }
    func configureAI(_ enabled: Bool, library: String, model: String) throws {
        let next = enabled ? try DeepFilterProcessor(library: library, model: model) : nil
        lock.lock(); let old = ai; ai = next; lock.unlock()
        old?.stop()
    }
    func stats() -> (Int, Int, [String: Float]) {
        lock.lock(); defer { lock.unlock() }
        let result = (callbacks, topologyErrors, peaks)
        for key in peaks.keys { peaks[key] = 0 }
        return result
    }
    func renderHealth() -> (Int, Int) {
        lock.lock(); defer { lock.unlock() }; return (callbacks, topologyErrors)
    }
    var isAlive: Bool { aggregate != 0 && g3getU32(aggregate, kAudioDevicePropertyDeviceIsAlive) == 1 }

    func start(_ value: MatrixSettings, monitor: Bool = false) throws {
        stop()
        update(value)
        monitoring = monitor
        monitorOutputAllowed = false
        let devices = matrixDevices()
        guard let g3 = devices.first(where: { g3deviceName($0) == "G3" }),
              let pc2 = devices.first(where: { g3deviceName($0) == "G3 PC-2" }),
              let mainUID = g3deviceUID(g3) else { throw MatrixError.message("Подключи G3 через PC-1") }
        var hardware = [g3, pc2]
        for name in ["G3 Stream", "G3 Chat"] {
            if let d = devices.first(where: { g3deviceName($0) == name }) { hardware.append(d) }
        }

        if value.useRouter == true {
            guard let router = devices.first(where: { g3deviceName($0) == "G3 Router" }) else { throw MatrixError.message("G3 Router не установлен") }
            try configureRouter(router, value)
            routerDevice = router
            hardware.append(router)
        }
        var inputIndex = 0; var outputIndex = 0
        for dev in hardware {
            let name = g3deviceName(dev) ?? "?"
            let ins = matrixStreams(dev, kAudioObjectPropertyScopeInput).count
            let outs = matrixStreams(dev, kAudioObjectPropertyScopeOutput).count
            guard ins == 1, outs == 1 else { throw MatrixError.message("Неподдерживаемая топология \(name)") }
            if dev == g3 { inputs.append(("mic", inputIndex, 0)); if monitor { outputs.append((value.monitorBus, outputIndex)) } }
            else if name == "G3 Router" { addRouter(inputIndex); routerOutput = outputIndex }
            else if dev == pc2 { sendIndex = outputIndex; inputs.append(("pc2", inputIndex, 0)) }
            else {
                let bus: MixBus = name == "G3 Chat" ? .chat : .stream
                outputs.append((bus, outputIndex))
                inputs.append(("return:\(bus.title)", inputIndex, 0))
            }
            inputIndex += ins; outputIndex += outs
        }
        do {
            var claimed = Set<AudioObjectID>()
            for name in (value.useRouter == true ? [] : value.applications) {
                let app = g3findApp(name)
                let objects = app.flatMap { $0.bundleID == name ? g3processObjects(forApp:$0) : nil } ?? []
                let ids = objects.filter { g3processIsRunningOutput($0) && claimed.insert($0).inserted }
                let restore: Bool
                if #available(macOS 26, *) { restore = true } else { restore = false }
                guard restore || !ids.isEmpty else { continue }
                let tap = AppTap(name: name, bundleID:name, processIDs:ids)
                tap.silenceOriginal = monitor
                guard tap.start(restore:restore) else { throw MatrixError.message("Не удалось захватить \(name)") }
                taps.append(tap); inputs.append((name, inputIndex, 0)); inputIndex += 1
            }
            let desc: [String: Any] = [
                kAudioAggregateDeviceNameKey: "G3 Matrix (private)",
                kAudioAggregateDeviceUIDKey: UUID().uuidString,
                kAudioAggregateDeviceMainSubDeviceKey: mainUID,
                kAudioAggregateDeviceIsPrivateKey: 1,
                kAudioAggregateDeviceIsStackedKey: 0,
                kAudioAggregateDeviceTapAutoStartKey: 1,
                kAudioAggregateDeviceSubDeviceListKey: hardware.map { [kAudioSubDeviceUIDKey: g3deviceUID($0)!, kAudioSubDeviceDriftCompensationKey: $0 != g3 ? 1 : 0] as [String: Any] },
                kAudioAggregateDeviceTapListKey: taps.map { [kAudioSubTapUIDKey: $0.uuid, kAudioSubTapDriftCompensationKey: true] as [String: Any] }
            ]
            var id: AudioObjectID = 0
            let created = AudioHardwareCreateAggregateDevice(desc as CFDictionary, &id)
            guard created == 0 else { throw MatrixError.message("Aggregate: \(created)") }
            aggregate = id
            logLine("matrix: aggregate=\(id) devices=\(hardware) main=\(mainUID)")
            // HAL publishes streams asynchronously after aggregate creation.
            // This executes on the control queue, never on the main/audio thread.
            let deadline = Date().addingTimeInterval(2)
            while Date() < deadline {
                if matrixStreams(id, kAudioObjectPropertyScopeInput).count == inputIndex && matrixStreams(id, kAudioObjectPropertyScopeOutput).count == outputIndex { break }
                Thread.sleep(forTimeInterval: 0.02)
            }
            // Validate actual subdevice order, not a trailing-N buffer guess.
            var a = g3addr(kAudioAggregateDevicePropertyActiveSubDeviceList)
            var size: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == 0 else { throw MatrixError.message("Нет списка подустройств") }
            var actual = [AudioObjectID](repeating: 0, count: Int(size) / 4)
            guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &actual) == 0, actual == hardware else { throw MatrixError.message("Порядок подустройств изменён; запуск отменён") }
            inputCount = inputIndex; outputCount = outputIndex
            g3dumpStreams(id, label: "matrix")
            for (scope, count) in [(kAudioObjectPropertyScopeInput, inputCount), (kAudioObjectPropertyScopeOutput, outputCount)] {
                let streams = matrixStreams(id, scope)
                guard streams.count == count else { throw MatrixError.message("Число потоков \(streams.count), ожидалось \(count)") }
                var startChannel: UInt32 = 1
                for (i, stream) in streams.enumerated() {
                    let width: UInt32 = i == routerIndex ? 12 : 2
                    defer { startChannel += width }
                    var fmt = AudioStreamBasicDescription(); var fa = g3addr(kAudioStreamPropertyVirtualFormat)
                    var fs = UInt32(MemoryLayout.size(ofValue: fmt))
                    guard AudioObjectGetPropertyData(stream, &fa, 0, nil, &fs, &fmt) == 0,
                          fmt.mSampleRate == 48000, fmt.mChannelsPerFrame == width, fmt.mBitsPerChannel == 32,
                          fmt.mBytesPerFrame == width * 4, fmt.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                          fmt.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0,
                          g3getU32(stream, kAudioStreamPropertyStartingChannel) == startChannel else {
                        throw MatrixError.message("Неподдерживаемый ASBD/каналы: stream \(stream)")
                    }
                }
            }
            heldPeaks = Array(repeating:0,count:inputs.count)
            gains = levels(value)
            targets = gains
            peaks = Dictionary(inputs.map { ($0.0, Float(0)) }, uniquingKeysWith: max)
            callbacks = 0; topologyErrors = 0
            apply(value, live:true)
            let block: AudioDeviceIOBlock = { [weak self] _, input, _, output, _ in self?.render(input, output) }
            let err = AudioDeviceCreateIOProcIDWithBlock(&proc, id, nil, block)
            guard err == 0, let proc else { throw MatrixError.message("IOProc: \(err)") }
            let started = AudioDeviceStart(id, proc)
            guard started == 0 else { throw MatrixError.message("Audio start: \(started)") }
        } catch { stop(); throw error }
    }

    private func render(_ input: UnsafePointer<AudioBufferList>, _ output: UnsafeMutablePointer<AudioBufferList>) {
        let outs = UnsafeMutableAudioBufferListPointer(output)
        for b in outs { if let p = b.mData { memset(p, 0, Int(b.mDataByteSize)) } }
        guard lock.try() else { return }
        defer { lock.unlock() }
        callbacks += 1
        let ins = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard ins.count == inputCount, outs.count == outputCount,
              let first = outs.first, first.mNumberChannels == 2 else { topologyErrors += 1; return }
        let frames = Int(first.mDataByteSize) / 8
        guard frames > 0, frames <= 8192,
              outs.indices.allSatisfy({ i in
                  let width = i == routerOutput ? 12 : 2
                  return outs[i].mNumberChannels == width && Int(outs[i].mDataByteSize) == frames * width * 4
              }),
              ins.indices.allSatisfy({ i in
                  let width = i == routerIndex ? 12 : 2
                  return ins[i].mNumberChannels == width && Int(ins[i].mDataByteSize) == frames * width * 4 && ins[i].mData != nil
              }) else { topologyErrors += 1; return }
        pitch.configure(settings.voiceSemitones ?? 0)
        for i in 0..<4 { memset(scratch.advanced(by:i*16384),0,frames*8) }
        // Remove the software mic copy only when the hardware supplies direct monitoring.
        let directXLR = scratch.advanced(by:3*16384)
        let listen = settings.monitorBus.rawValue
        let send = monitoring && monitorOutputAllowed ? settings.pc2OutputSource : nil
        let destination = sendIndex.flatMap { outs[$0].mData?.assumingMemoryBound(to:Float.self) }
        for writer in stems.values { memset(writer.samples,0,frames*8) }
        memset(micLevel,0,frames*4)
        for (si, source) in inputs.enumerated() {
            if routerChanging && source.1 == routerIndex { continue }
            let stride = Int(ins[source.1].mNumberChannels)
            let p = ins[source.1].mData!.assumingMemoryBound(to: Float.self).advanced(by: source.2)
            if recording && source.0 == "mic", let take {
                let count = min(frames*2,TakeBuffer.capacity-takeLength)
                for n in 0..<count { take.data[takeLength+n] = p[n].isFinite ? p[n] : 0 }
                takeLength += count
                if takeLength == TakeBuffer.capacity { recording = false }
            }
            if source.0 == "mic", ai != nil || !vst.isEmpty {
                micScratch.update(from: p, count: frames * 2)
                ai?.submit(micScratch, count: frames * 2)
                if settings.bypassAll != true, let chain = settings.inserts {
                    for item in chain where !item.bypass {
                        vst[item.id]?.submit(micScratch, count: frames*2, wet: item.wet)
                    }
                }
            }
            let key = settings.source(for:source.0)
            let processor = processors[source.0]
            let writer = stems[source.0]
            let canSend = source.0 != "pc2" && !source.0.hasPrefix("return:")
            let observe = analyzer.selected == key
            let isMic = source.0 == "mic"
            let effects = settings.strips?[key]?.effects ?? []
            let useChain = !effects.isEmpty && source.0 != "mic"
            if useChain {
                for f in 0..<frames {
                    micScratch[2*f] = p[f*stride]; micScratch[2*f+1] = p[f*stride+1]
                }
                for fx in effects where !fx.bypass && fx.wet > 0 {
                    vst[fx.id]?.submit(micScratch,count:frames*2,wet:fx.wet)
                }
            }
            let sendBus = canSend ? (send == -1 ? (isMic ? MixBus.chat.rawValue : nil) : send) : nil
            var left:Float = 0, right:Float = 0
            var peak: Float = 0
            // Keep the three gain ramps local throughout this buffer.
            var ramp = gains[si]
            let target = targets[si]
            var moving = ramp != target
            var held = heldPeaks[si]
            for f in 0..<frames {
                var pair: (Float, Float) = (p[f * stride], p[f * stride + 1])
                if useChain || (isMic && (ai != nil || !vst.isEmpty)) { pair = (micScratch[f*2],micScratch[f*2+1]) } // processed
                if isMic {
                    if settings.highPass {
                        for c in 0..<2 {
                            let x = c == 0 ? pair.0 : pair.1
                            let y = x - hpX[c] + 0.9896 * hpY[c]
                            hpX[c] = x; hpY[c] = y
                            if c == 0 { pair.0 = y } else { pair.1 = y }
                        }
                    }
                    let g: Float = max(abs(pair.0), abs(pair.1)) > dsp.gateThreshold ? 1 : 0
                    gateGain += (g - gateGain) * (g > gateGain ? 0.02 : 0.0002)
                    if settings.gate { pair.0 *= gateGain; pair.1 *= gateGain }
                    pair = dsp.apply(pitch.process(pair))
                }
                if !pair.0.isFinite { pair.0 = 0 }; if !pair.1.isFinite { pair.1 = 0 }
                if let processor { pair = processor.process(pair,mic:micLevel[f]) }
                if observe { analyzer.push(pair) }
                if let writer { writer.samples[f*2] = pair.0; writer.samples[f*2+1] = pair.1 }
                left = max(left,abs(pair.0)); right = max(right,abs(pair.1))
                let magnitude = max(abs(pair.0),abs(pair.1))
                if isMic { micLevel[f] = magnitude }
                peak = max(peak,magnitude)
                if magnitude >= 0.001 { held = max(magnitude,held * Self.decay) }
                let ceiling: Float = held >= 0.001 ? 0.7079 / held : 1
                if moving {
                    ramp += (target - ramp) * 0.004
                    for i in 0..<3 where abs(target[i] - ramp[i]) < 0.000001 { ramp[i] = target[i] }
                    moving = ramp != target
                }
                for bi in 0..<3 {
                    let gain = ramp[bi] > 1 ? min(ramp[bi],ceiling) : ramp[bi]
                    if sendBus == bi, let destination {
                        destination[f*2] += pair.0 * gain
                        destination[f*2+1] += pair.1 * gain
                    }
                    if directMic && isMic && monitoring && bi == listen {
                        directXLR[2*f] = pair.0 * gain
                        directXLR[2*f+1] = pair.1 * gain
                    }
                    scratch[bi * 16384 + f * 2] += pair.0 * gain
                    scratch[bi * 16384 + f * 2 + 1] += pair.1 * gain
                }
            }
            let trim = settings.inputLevel(source.0)
            peaks[key+"·L"] = max(peaks[key+"·L"] ?? 0,left * trim)
            peaks[key+"·R"] = max(peaks[key+"·R"] ?? 0,right * trim)
            gains[si] = ramp
            heldPeaks[si] = held
            peaks[source.0] = max(peaks[source.0] ?? 0, peak)
            let channel = settings.source(for:source.0)
            if channel != source.0 { peaks[channel] = max(peaks[channel] ?? 0,peak * settings.inputLevel(source.0)) }
        }
        let padWriter = stems["soundpad"]
        var padPeak: Float = 0, padLeft:Float = 0, padRight:Float = 0
        let padChannel = settings.source(for:"soundpad")
        let padTrim = settings.inputLevel("soundpad")
        for i in voices.indices where voices[i].position < voices[i].samples.count {
            let samples = voices[i].samples
            let options = settings.padOptions?[i]
            var pos = voices[i].position
            let levels = SIMD3<Float>(settings.effective(padChannel,.headphone),settings.effective(padChannel,.stream),settings.effective(padChannel,.chat))
            for f in 0..<frames {
                if pos == samples.count {
                    if voices[i].mode == "loop" { pos = 0 } else { break }
                }
                if let padWriter {
                    padWriter.samples[f*2] += samples[pos] * (options?.volume ?? 1)
                    padWriter.samples[f*2+1] += samples[pos+1] * (options?.volume ?? 1)
                }
                let padCeiling: Float = 0.7079 / max(0.001,abs(samples[pos]),abs(samples[pos+1]))
                for bus in MixBus.allCases {
                    if let options, options.buses.count == 3 && !options.buses[bus.rawValue] { continue }
                    let requested = levels[bus.rawValue] * (options?.volume ?? 1) * padTrim
                    let gain = requested > 1 ? min(requested,padCeiling) : requested
                    if send == bus.rawValue, let destination {
                        destination[f*2] += samples[pos]*gain
                        destination[f*2+1] += samples[pos+1]*gain
                    }
                    scratch[bus.rawValue * 16384 + f * 2] += samples[pos] * gain
                    scratch[bus.rawValue * 16384 + f * 2 + 1] += samples[pos + 1] * gain
                }
                padLeft = max(padLeft,abs(samples[pos]) * (options?.volume ?? 1))
                padRight = max(padRight,abs(samples[pos+1]) * (options?.volume ?? 1))
                padPeak = max(padPeak,abs(samples[pos]),abs(samples[pos+1]))
                pos += 2
            }
            voices[i].position = pos == samples.count && voices[i].mode == "loop" ? 0 : pos
        }
        if send != nil, let destination {
            for n in 0..<(frames*2) { destination[n] = destination[n].isFinite ? max(-1,min(1,destination[n])) : 0 }
        }
        if !writeFailed {
            for writer in stems.values where !writer.write(frames) { writeFailed = true }
        }
        peaks[padChannel+"·L"] = max(peaks[padChannel+"·L"] ?? 0,padLeft * padTrim)
        peaks[padChannel+"·R"] = max(peaks[padChannel+"·R"] ?? 0,padRight * padTrim)
        if padChannel != "soundpad" { peaks[padChannel] = max(peaks[padChannel] ?? 0,padPeak * padTrim) }
        peaks["soundpad"] = max(peaks["soundpad"] ?? 0,padPeak)
        for bus in MixBus.allCases {
            var left: Float = 0, right: Float = 0
            let samples = scratch.advanced(by:bus.rawValue * 16384)
            for n in 0..<frames {
                left = max(left,abs(samples[n*2]))
                right = max(right,abs(samples[n*2+1]))
            }
            let peak = max(left,right)
            let l = bus == .stream ? "streamL" : bus == .chat ? "chatL" : "headphoneL"
            let r = bus == .stream ? "streamR" : bus == .chat ? "chatR" : "headphoneR"
            peaks[l] = max(peaks[l] ?? 0,left)
            peaks[r] = max(peaks[r] ?? 0,right)
            let key = bus == .stream ? "busStream" : bus == .chat ? "busChat" : "busHeadphone"
            peaks[key] = max(peaks[key] ?? 0,peak)
        }
        let previewing = auditionIndex != nil && monitoring && monitorOutputAllowed
        if let position = auditionIndex, previewing {
            let count = min(frames*2,preview.count-position)
            auditionIndex = position + count < preview.count ? position + count : nil
            let gain = settings.master(settings.monitorBus).gain
            if let p = outs[0].mData?.assumingMemoryBound(to:Float.self) {
                for n in 0..<count {
                    let x = preview[position+n] * gain
                    p[n] = x.isFinite ? min(1,max(-1,x)) : 0
                }
            }
        }
        for (bus, index) in outputs {
            if previewing && index == 0 { continue }
            if monitoring && index == 0 && !monitorOutputAllowed { continue }
            guard let p = outs[index].mData?.assumingMemoryBound(to: Float.self) else { continue }
            let actualBus = monitoring && index == 0 ? settings.monitorBus : bus
            for n in 0..<(frames * 2) {
                let x = scratch[actualBus.rawValue * 16384 + n] - (directMic && monitoring && index == 0 ? directXLR[n] : 0)
                p[n] = x.isFinite ? max(-1, min(1, x)) : 0
            }
        }
    }

    func stopPads() {
        lock.lock(); defer { lock.unlock() }
        for i in voices.indices { paused[i] = 0; generations[i] += 1; loading[i] = false; voices[i] = Voice() }
    }
    func padProgress() -> [Double] {
        lock.lock(); defer { lock.unlock() }
        return voices.map { voice in
            voice.samples.isEmpty ? 0 : Double(voice.position)/Double(voice.samples.count)
        }
    }
    func clearVoice(_ i:Int) {
        lock.lock(); defer { lock.unlock() }
        generations[i] += 1; loading[i] = false; voices[i] = Voice(); paused[i] = 0
    }
    func playingPads() -> Int {
        lock.lock(); defer { lock.unlock() }
        var bits = 0
        for i in voices.indices where voices[i].position < voices[i].samples.count { bits |= 1 << i }
        return bits
    }
    func releasePad(_ pad: Int) {
        lock.lock(); defer { lock.unlock() }
        if voices[pad].mode == "hold" {
            paused[pad] = settings.padOptions?[pad]?.resume == true ? voices[pad].position : 0
            generations[pad] += 1
            loading[pad] = false
            voices[pad] = Voice()
        }
    }
    func trigger(_ path: String, pad: Int, mode: String, failure: @escaping (Error) -> Void) {
        lock.lock()
        generations[pad] += 1
        let token = generations[pad]
        let active = loading[pad] || voices[pad].position < voices[pad].samples.count
        let resume = settings.padOptions?[pad]?.resume == true
        if active { paused[pad] = resume ? voices[pad].position : 0 }
        let offset = resume ? paused[pad] : 0
        voices[pad] = Voice(mode: mode)
        loading[pad] = !active
        lock.unlock()
        guard !active else { return }
        decodeQueue.async {
            let result = Result { try Self.decode(path) }
            self.lock.lock()
            guard self.generations[pad] == token else { self.lock.unlock(); return }
            self.loading[pad] = false
            if case let .success(samples) = result {
                self.voices[pad].samples = samples
                self.voices[pad].position = offset < samples.count ? offset : 0
                self.paused[pad] = 0
            }
            self.lock.unlock()
            if case let .failure(error) = result { failure(error) }
        }
    }
    func play(_ path: String) throws {
        let samples = try Self.decode(path)
        lock.lock(); voices[0] = Voice(samples: samples); lock.unlock()
    }
    static func importPad(_ url:URL, directory:URL) throws -> (URL,[Float]) {
        let fm = FileManager.default
        try fm.createDirectory(at:directory,withIntermediateDirectories:true)
        let destination = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(url.pathExtension)
        let source = url.resolvingSymlinksInPath()
        guard try source.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile == true else { throw MatrixError.message("Выбери аудиофайл") }
        let samples = try decode(source.path)
        var bins = [Float](repeating:0,count:60)
        for (i,sample) in samples.enumerated() where sample.isFinite {
            let bin = i * bins.count / samples.count
            bins[bin] = min(1,max(bins[bin],abs(sample)))
        }
        try fm.copyItem(at:source,to:destination)
        return (destination,bins)
    }
    private static func decode(_ path: String) throws -> [Float] {
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        guard file.length > 0, Double(file.length) / file.processingFormat.sampleRate <= 60,
              let src = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: true),
              let dst = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(ceil(Double(file.length) * 48000 / file.processingFormat.sampleRate)) + 4096),
              let converter = AVAudioConverter(from: file.processingFormat, to: fmt) else { throw MatrixError.message("SoundPad: нужен файл до 60 секунд") }
        try file.read(into: src)
        var supplied = false; var error: NSError?
        converter.convert(to: dst, error: &error) { _, status in
            if supplied { status.pointee = .endOfStream; return nil }
            supplied = true; status.pointee = .haveData; return src
        }
        if let error { throw error }
        let b = dst.audioBufferList.pointee.mBuffers
        guard let p = b.mData?.assumingMemoryBound(to: Float.self), dst.frameLength > 0 else { throw MatrixError.message("SoundPad: пустой звук") }
        let samples = Array(UnsafeBufferPointer(start: p, count: Int(dst.frameLength) * 2))
        return samples
    }

    func stop() {
        if let proc { AudioDeviceStop(aggregate, proc); AudioDeviceDestroyIOProcID(aggregate, proc) }
        proc = nil
        finishTake(); endAudition()
        if aggregate != 0 { AudioHardwareDestroyAggregateDevice(aggregate) }; aggregate = 0
        stopStems(); processors.removeAll(); sendIndex = nil; analyzer.clear()
        taps.forEach { $0.stop() }; taps = []; inputs = []; outputs = []; routerIndex = nil; routerOutput = nil; routerDevice = nil
        lock.lock()
        for i in voices.indices { paused[i] = 0; generations[i] += 1; loading[i] = false; voices[i] = Voice() }
        pitch = VoicePitch(); gateGain = 1
        hpX = [0, 0]; hpY = [0, 0]; lock.unlock()
        for fx in vst.values { fx.stop() }; vst.removeAll(); hostPaths.removeAll(); dsp = MicDSP(); vstFailure = ""
        ai?.stop(); ai = nil
    }
    #if MATRIX_TESTS
    func testHosts(_ value:MatrixSettings, root:URL, host:URL) -> [UUID:ObjectIdentifier] {
        apply(value,live:true,root:root,host:host)
        return vst.mapValues { ObjectIdentifier($0) }
    }
    func testPad(_ pad: Int, _ mode: String, _ samples: [Float]) {
        voices[pad] = Voice(samples: samples, mode: mode)
    }
    func testProcess(_ data: [[Float]], names: [String], value: MatrixSettings, monitor: Bool = false, allowed: Bool = false, blocks: Int = 1, observe: ((UInt64, UnsafeMutableAudioBufferListPointer) -> Void)? = nil) -> [[Float]] {
        precondition(data.count == names.count && !data.isEmpty)
        settings = value
        monitoring = monitor; monitorOutputAllowed = allowed
        inputCount = data.count; outputCount = 4
        routerIndex = nil
        inputs = names.enumerated().map { ($0.element, $0.offset, 0) }
        if names == ["router"] { inputs = []; addRouter(0) }
        sendIndex = 3; update(value)
        outputs = MixBus.allCases.map { ($0, $0.rawValue) }
        heldPeaks = Array(repeating:0,count:inputs.count)
        gains = levels(value); targets = gains
        let ins = AudioBufferList.allocate(maximumBuffers: data.count)
        let outs = AudioBufferList.allocate(maximumBuffers: outputCount)
        let count = data[0].count / (routerIndex == nil ? 1 : 6)
        for i in data.indices {
            let n = data[i].count
            let p = UnsafeMutablePointer<Float>.allocate(capacity: n)
            p.initialize(from: data[i], count: n)
            ins[i] = AudioBuffer(mNumberChannels: routerIndex == i ? 12 : 2, mDataByteSize: UInt32(n * 4), mData: p)
        }
        for i in 0..<outputCount {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: count); p.initialize(repeating: 0, count: count)
            outs[i] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(count * 4), mData: p)
        }
        defer {
            for b in ins { b.mData!.deallocate() }; for b in outs { b.mData!.deallocate() }
            ins.unsafeMutablePointer.deallocate(); outs.unsafeMutablePointer.deallocate()
        }
        for _ in 0..<blocks {
            let start = DispatchTime.now().uptimeNanoseconds
            render(ins.unsafePointer, outs.unsafeMutablePointer)
            observe?(DispatchTime.now().uptimeNanoseconds-start,outs)
        }
        return outs.map { Array(UnsafeBufferPointer(start: $0.mData!.assumingMemoryBound(to: Float.self), count: count)) }
    }
    #endif
    deinit { stop(); micLevel.deallocate(); scratch.deallocate(); micScratch.deallocate() }
}

// One writer per input. The audio callback only enqueues preallocated blocks.
private final class StemWriter {
    private var file: ExtAudioFileRef?
    let samples = UnsafeMutablePointer<Float>.allocate(capacity:16384)
    init(_ url:URL) throws {
        var format = AudioStreamBasicDescription(mSampleRate:48000,mFormatID:kAudioFormatLinearPCM,
            mFormatFlags:kAudioFormatFlagsNativeFloatPacked,mBytesPerPacket:8,mFramesPerPacket:1,
            mBytesPerFrame:8,mChannelsPerFrame:2,mBitsPerChannel:32,mReserved:0)
        guard ExtAudioFileCreateWithURL(url as CFURL,kAudioFileWAVEType,&format,nil,0,&file) == noErr,
              let file, ExtAudioFileWriteAsync(file,0,nil) == noErr else { throw MatrixError.message("WAV: " + url.lastPathComponent) }
    }
    func write(_ frames:Int) -> Bool {
        guard let file else { return false }
        var list = AudioBufferList(mNumberBuffers:1,mBuffers:AudioBuffer(mNumberChannels:2,mDataByteSize:UInt32(frames*8),mData:samples))
        return ExtAudioFileWriteAsync(file,UInt32(frames),&list) == noErr
    }
    deinit { if let file { ExtAudioFileDispose(file) }; samples.deallocate() }
}
