import Foundation

struct Insert: Codable, Identifiable {
    var id = UUID()
    var path: String
    var wet: Float = 1
    var bypass = false
}
struct PadOptions: Codable {
    var volume: Float = 1
    var buses = [true,true,true]
    var key = 0
    var name: String?
    var resume: Bool?
    var waveform: [Float]?
}
struct Dynamics: Codable, Equatable {
    var bands = Array(repeating: Float(0), count: 10)
    var gateDB: Float = -50
    var compressor = false
    var threshold: Float = -18
    var ratio: Float = 4
    var limiter = false
    var ceiling: Float = -2
}
private struct Bell {
    var b0: Float = 1, b1: Float = 0, b2: Float = 0, a2: Float = 0
    var z1 = SIMD2<Float>.zero, z2 = SIMD2<Float>.zero
    mutating func tune(_ hz: Float, _ db: Float) {
        let w = 2 * Float.pi * hz / 48000
        let a = powf(10,db/40), alpha = sinf(w)/2.8
        let inv = 1/(1+alpha/a)
        b0 = (1+alpha*a)*inv; b1 = -2*cosf(w)*inv
        b2 = (1-alpha*a)*inv; a2 = (1-alpha/a)*inv
    }
    mutating func filter(_ x: SIMD2<Float>) -> SIMD2<Float> {
        let y = x*b0 + z1
        z1 = (x-y)*b1 + z2; z2 = x*b2-y*a2
        return y
    }
}
final class MicDSP {
    static let hz: [Float] = [31,63,125,250,500,1000,2000,4000,8000,16000]
    private var filters = Array(repeating: Bell(),count:10)
    private var config = Dynamics()
    private var gain: Float = 1, peak: Float = 0, limit: Float = 1
    var gateThreshold: Float = 0.003
    func configure(_ next: Dynamics) {
        guard next != config, next.bands.count == 10 else { return }
        config = next
        for i in filters.indices { filters[i].tune(Self.hz[i],next.bands[i]) }
        gateThreshold = powf(10,next.gateDB/20)
        limit = powf(10,next.ceiling/20)
    }
    func apply(_ pair: (Float,Float)) -> (Float,Float) {
        guard pair.0.isFinite, pair.1.isFinite else { return (0,0) }
        var x = SIMD2<Float>(pair.0,pair.1)
        for i in filters.indices where config.bands[i] != 0 { x = filters[i].filter(x) }
        let p = max(abs(x.x),abs(x.y))
        peak += (p-peak)*(p>peak ? 0.01 : 0.0002)
        if config.compressor {
            let over = max(0,20*log10f(max(0.000001,peak))-config.threshold)
            let target = powf(10,-over*(1-1/max(1,config.ratio))/20)
            gain += (target-gain)*(target<gain ? 0.01 : 0.0002)
            x *= gain
        }
        let level = max(abs(x.x),abs(x.y))
        if config.limiter && level > limit { x *= limit/level }
        return (x.x,x.y)
    }
}

// Chain exchange contains names and opaque plugin states, never executable paths.
struct StudioChain: Codable {
    struct Entry: Codable {
        let name: String
        let wet: Float
        let bypass: Bool
        let state: Data?
    }
    let version: Int
    let bypass: Bool
    let entries: [Entry]
    init(_ settings:MatrixSettings, folder:URL) throws {
        version = 1
        bypass = settings.bypassAll == true
        entries = try (settings.inserts ?? []).map { item in
            let url = folder.appendingPathComponent(item.id.uuidString + ".bin")
            let data = FileManager.default.fileExists(atPath:url.path) ? try Data(contentsOf:url) : nil
            return Entry(name:URL(fileURLWithPath:item.path).lastPathComponent,wet:item.wet,bypass:item.bypass,state:data)
        }
    }
    func data() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(self)
        guard data.count <= 64*1024*1024, entries.count <= 64 else { throw MatrixError.message("Слишком большая цепочка VST3") }
        return data
    }
    static func restore(_ data:Data, installed:[String], folder:URL) throws -> ([Insert],Bool) {
        let error = MatrixError.message("Неверный файл цепочки VST3")
        guard data.count <= 64*1024*1024 else { throw error }
        let chain = try PropertyListDecoder().decode(Self.self,from:data)
        guard chain.version == 1, chain.entries.count <= 64 else { throw error }
        let list = try chain.entries.map { item -> Insert in
            guard (0...1).contains(item.wet), item.name.lowercased().hasSuffix(".vst3") else { throw error }
            let paths = installed.filter { URL(fileURLWithPath:$0).lastPathComponent == item.name && FileManager.default.fileExists(atPath:$0) }
            guard paths.count == 1 else { throw MatrixError.message("Плагин не найден или есть дубликаты · " + item.name) }
            return Insert(path:paths[0],wet:item.wet,bypass:item.bypass)
        }
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        var created = [URL]()
        do {
            for (item,fx) in zip(chain.entries,list) {
                guard let state = item.state else { continue }
                let url = folder.appendingPathComponent(fx.id.uuidString + ".bin")
                try state.write(to:url,options:.withoutOverwriting)
                created.append(url)
            }
        } catch {
            for url in created { try? FileManager.default.removeItem(at:url) }
            throw error
        }
        return (list,chain.bypass)
    }
}

struct StripOptions: Codable {
    var name = ""
    var color = 0
    var delay = 0
    var duck = 0
    var dynamics = Dynamics()
    var plugin: Insert?
    var chain: [Insert]?
    var effects:[Insert] { chain ?? plugin.map { [$0] } ?? [] }
    var duckEnabled:Bool?
    var sensitivity:Int?
    var attackMS:Int?
    var releaseMS:Int?
    var ducks:Bool { duckEnabled ?? (duck > 0) }
    func validatedForImport() -> Self {
        var s = self
        s.plugin = nil
        s.chain = nil
        s.sensitivity = max(-60,min(-10,sensitivity ?? -32))
        s.attackMS = max(1,min(250,attackMS ?? 10))
        s.releaseMS = max(20,min(2000,releaseMS ?? 180))
        s.name = String(name.prefix(48))
        s.delay = min(500,max(0,delay))
        s.duck = min(30,max(0,duck))
        s.dynamics.bands = dynamics.bands.count == 10 ? dynamics.bands.map { min(12,max(-12,$0)) } : Dynamics().bands
        s.dynamics.gateDB = max(-80,min(-15,dynamics.gateDB))
        s.dynamics.threshold = max(-60,min(0,dynamics.threshold))
        s.dynamics.ceiling = max(-18,min(0,dynamics.ceiling))
        s.dynamics.ratio = max(1,min(20,dynamics.ratio))
        return s
    }
}

final class StripProcessor {
    private let dsp = MicDSP()
    private var delay = [SIMD2<Float>]()
    private var cursor = 0
    private var threshold:Float = 0.025, attack:Float = 0.002, release:Float = 0.00012
    private var hold = 0
    private var attenuation:Float = 1, gain:Float = 1
    func configure(_ options:StripOptions) {
        dsp.configure(options.dynamics)
        let safe = options.validatedForImport()
        attenuation = options.ducks ? powf(10,-Float(safe.duck)/20) : 1
        threshold = powf(10,Float(safe.sensitivity ?? -32)/20)
        attack = 1-expf(-1/(48*Float(safe.attackMS ?? 10)))
        release = 1-expf(-1/(48*Float(safe.releaseMS ?? 180)))
        if !options.ducks { gain = 1; hold = 0 }
        let count = min(500,max(0,options.delay))*48
        if delay.count != count {
            delay = Array(repeating:.zero,count:count)
            cursor = 0
        }
    }
    func process(_ pair:(Float,Float), mic:Float) -> (Float,Float) {
        let p = dsp.apply(pair)
        var x = SIMD2<Float>(p.0,p.1)
        if !delay.isEmpty {
            swap(&delay[cursor], &x)
            cursor = (cursor+1) % delay.count
        }
        if attenuation < 1 && mic > threshold { hold = 9600 } else if hold > 0 { hold -= 1 }
        let target:Float = hold > 0 ? attenuation : 1
        gain += (target-gain)*(target < gain ? attack : release)
        return (x.x*gain,x.y*gain)
    }
}

// Capture only the channel being inspected. Frequency analysis runs off the IO thread.
final class ChannelAnalyzer {
    private(set) var selected:String?
    private var ring = [Float](repeating:0,count:4096)
    private var head = 0
    func clear() { head = 0; ring = Array(repeating:0,count:4096) }
    func select(_ key:String?) { if key != selected { selected = key; clear() } }
    func push(_ x:(Float,Float)) {
        ring[head] = (x.0+x.1)*0.5
        head = (head+1) & 4095
    }
    func snapshot() -> [Float] {
        guard selected != nil else { return [] }
        return Array(ring[head...]) + ring[..<head]
    }
    private static let window = (0..<4096).map { Float(0.5-0.5*cos(2 * Double.pi * Double($0)/4095)) }
    static func measure(_ samples:[Float]) -> [Float] {
        guard samples.count == window.count else { return [] }
        return MicDSP.hz.map { hz in
            let c = 2*cos(2*Double.pi*Double(hz)/48000)
            var a = 0.0, b = 0.0
            for i in samples.indices {
                let t = Double(samples[i]*window[i]) + c*a - b
                b = a; a = t
            }
            let power = max(0,a*a+b*b-c*a*b)
            return min(1,Float(sqrt(power)/1024))
        }
    }
}

struct ProcessingPreset:Codable {
    let version:Int
    let controls:StripOptions
    let chain:Data
    let gate:Bool?
    let highPass:Bool?
    init(_ value:MatrixSettings, id:String, folder:URL) throws {
        version = 1
        var item = value.strips?[id] ?? StripOptions()
        var fx = value
        if id == "mic" { item.dynamics = value.dynamics ?? Dynamics() }
        else { fx.inserts = item.effects; fx.bypassAll = false }
        gate = id == "mic" ? value.gate : nil
        highPass = id == "mic" ? value.highPass : nil
        item.name = ""; item.color = 0
        controls = item.validatedForImport()
        chain = try StudioChain(fx,folder:folder).data()
    }
    func applying(to value:MatrixSettings,id:String,installed:[String],folder:URL) throws -> MatrixSettings {
        guard version == 1, (id == "mic") == (gate != nil) else { throw MatrixError.message("Incompatible channel preset") }
        var result = value
        var item = controls.validatedForImport()
        let old = value.strips?[id]
        item.name = old?.name ?? ""; item.color = old?.color ?? 0
        let (list,bypass) = try StudioChain.restore(chain,installed:installed,folder:folder)
        if id == "mic" {
            result.inserts = list; result.bypassAll = bypass
            result.gate = gate ?? false; result.highPass = highPass ?? false
            result.dynamics = item.dynamics
            item.dynamics = Dynamics(); item.duck = 0; item.duckEnabled = false
        } else { item.chain = list }
        var table = result.strips ?? [:]
        table[id] = item; result.strips = table
        return result
    }
}
