import Foundation

// No executable or local paths are accepted from the archive. Plug-ins must
// already be installed and their presets are restored under fresh UUIDs.
struct ProfileArchive: Codable {
    static let limit = 192 * 1024 * 1024
    struct Clip: Codable {
        let suffix: String
        let bytes: Data
    }
    let version: Int
    var settings: MatrixSettings
    let chain: Data
    let clips: [Int:Clip]
    var channelChains:[String:Data]?

    static func pack(_ value: MatrixSettings, root: URL) throws -> Data {
        var settings = value
        let presets = root.appendingPathComponent("presets/\(value.profile ?? 0)")
        let chain = try StudioChain(value,folder:presets).data()
        var clips = [Int:Clip]()
        var total = chain.count
        for (i,path) in value.pads.enumerated() where !path.isEmpty {
            let url = URL(fileURLWithPath:path)
            let size = try url.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
            guard size > 0, size <= limit-total else { throw MatrixError.message("SoundPad exceeds profile limit") }
            total += size
            clips[i] = Clip(suffix:url.pathExtension.lowercased(),bytes:try Data(contentsOf:url))
        }
        var chains = [String:Data]()
        for (key,item) in value.strips ?? [:] where key != "mic" && !item.effects.isEmpty {
            var temp = value
            temp.inserts = item.effects
            let bytes = try StudioChain(temp,folder:presets).data()
            total += bytes.count
            guard total <= limit else { throw MatrixError.message("Profile exceeds 192 MiB") }
            chains[key] = bytes
        }
        settings.inserts = nil
        settings.strips = settings.strips?.mapValues { $0.validatedForImport() }
        settings.pc2OutputSource = nil
        settings.vstPath = nil
        settings.pads = Array(repeating:"",count:4)
        let archive = Self(version:1,settings:settings,chain:chain,clips:clips,channelChains:chains)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(archive)
        guard data.count <= limit else { throw MatrixError.message("Profile exceeds 192 MiB") }
        return data
    }

    static func unpack(_ data:Data, into index:Int, installed:[String], root: URL) throws -> MatrixSettings {
        let error = MatrixError.message("Invalid G3 profile")
        guard data.count <= limit, (0...2).contains(index) else { throw error }
        let archive = try PropertyListDecoder().decode(Self.self,from:data)
        var s = archive.settings
        s.pc2OutputSource = nil
        s.strips = s.strips?.mapValues { $0.validatedForImport() }
        let d = s.dynamics ?? Dynamics()
        guard archive.version == 1, s.slots.count == 4, s.pads.count == 4,
              s.pads.allSatisfy(\.isEmpty), s.inserts == nil, s.vstPath == nil,
              d.bands.count == 10, d.bands.allSatisfy({ (-12...12).contains($0) }),
              (-80 ... -15).contains(d.gateDB), (-48...0).contains(d.threshold),
              (1...16).contains(d.ratio), (-18...0).contains(d.ceiling),
              [-5,0,5].contains(s.voiceSemitones ?? 0),
              (-1...2).contains(s.encoderBus ?? -1), (-1...2).contains(s.wheelBus ?? -1),
              (-1...10).contains(s.ringEffect ?? -1), (0...100).contains(s.brightness ?? 0),
              s.padModes == nil || s.padModes?.count == 4 else { throw error }
        for (i,pad) in s.padOptions ?? [:] {
            guard (0..<4).contains(i), pad.buses.count == 3, (0...1).contains(pad.volume),
                  (0...9).contains(pad.key), (pad.name?.count ?? 0) <= 64 else { throw error }
            s.padOptions?[i]?.waveform = nil
        }
        for i in 0..<4 where !["once","hold","loop"].contains(s.padMode(i)) { throw error }
        for (i,key) in s.shortcuts ?? [:] {
            guard (0..<16).contains(i), key.code < 128, key.flags & 0x1900 != 0,
                  key.flags & ~UInt32(0x1B00) == 0, key.label.count < 64 else { throw error }
        }
        for (zone,color) in s.lights ?? [:] {
            guard let i = Int(zone), MatrixSettings.ledRegisters.indices.contains(i),
                  MatrixSettings.palette(i).contains(color) else { throw error }
        }
        s.profile = index
        s = try s.applyingRouting(MixerRouting(s).data())
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at:tmp,withIntermediateDirectories:true)
        defer { try? fm.removeItem(at:tmp) }
        var files = [URL]()
        do {
            for (i,clip) in archive.clips {
                guard (0..<4).contains(i), clip.suffix.utf8.count <= 12,
                      clip.suffix.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) }) else { throw error }
                let url = tmp.appendingPathComponent("pad\(i)."+clip.suffix)
                try clip.bytes.write(to:url)
                let (file,wave) = try MatrixEngine.importPad(url,directory:root.appendingPathComponent("SoundPad"))
                files.append(file)
                s.pads[i] = file.path
                var options = s.padOptions ?? [:]
                var pad = options[i] ?? PadOptions()
                pad.waveform = wave
                options[i] = pad
                s.padOptions = options
            }
            let folder = root.appendingPathComponent("presets/\(index)")
            let (fx,bypass) = try StudioChain.restore(archive.chain,installed:installed,folder:folder)
            files += fx.map { folder.appendingPathComponent($0.id.uuidString + ".bin") }
            for (key,bytes) in archive.channelChains ?? [:] {
                guard key != "mic", key != "soundpad", s.strips?[key] != nil else { throw error }
                let (chain,_) = try StudioChain.restore(bytes,installed:installed,folder:folder)
                files += chain.map { folder.appendingPathComponent($0.id.uuidString + ".bin") }
                s.strips?[key]?.chain = chain
            }
            s.inserts = fx
            s.bypassAll = bypass
            return s
        } catch {
            for file in files { try? fm.removeItem(at:file) }
            throw error
        }
    }
}
