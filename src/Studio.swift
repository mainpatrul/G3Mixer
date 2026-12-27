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
