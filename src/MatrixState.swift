import Foundation

enum MixBus: Int, CaseIterable, Codable {
    case headphone, stream, chat
    var title: String { ["Headphone", "Stream", "Chat"][rawValue] }
}

struct MatrixRoute: Codable, Equatable {
    var level: Float = 1
    var muted: Bool = false
    var gainDB: Float = 0
    var gain: Float { muted ? 0 : max(0, min(1, level)) * pow(10, max(-60, min(48, gainDB)) / 20) }
}

struct MixerShortcut: Codable {
    let code: UInt32
    let flags: UInt32
    let label: String
    func matches(_ other:Self) -> Bool { code == other.code && flags == other.flags }
}
struct MatrixSettings: Codable {
    var strips: [String:StripOptions]?
    var pc2OutputSource: Int?
    var reactive: Bool?
    var shortcuts: [Int:MixerShortcut]?
    var globalKeys: Bool?
    var bypassAll: Bool?
    static let channels = ["System", "Game", "Music", "Browser", "Chat", "Virtual"].map { "mix." + $0 }
    var assignments: [String: String]?
    var useRouter: Bool?
    var automaticOutput: Bool?
    var encoderBus: Int? // -1 follows the active bus. nil is disabled.
    var followPhysical: Bool?
    var wheelBus: Int?
    // Reserve pair zero for unassigned clients. Never share a pair between independent strips.
    var routerSources: [String] {
        var names = Self.channels
        let reserved = Set(allSlots + Array(routerAssignments.values))
        var free = names.indices.dropFirst().filter { !reserved.contains(names[$0]) }
        for id in applications where routerAssignments[id] == nil {
            guard !free.isEmpty else { break }
            names[free.removeFirst()] = id
        }
        return names
    }
    var routerFits: Bool {
        let names = Set(routerSources)
        return applications.allSatisfy { routerAssignments[$0] != nil || names.contains($0) } && applications.count <= 64
    }
    func canResume(connected: Bool, devices: Set<String>) -> Bool {
        connected && devices.isSuperset(of:["G3","G3 PC-2"]) && (useRouter != true || devices.contains("G3 Router"))
    }
    var inputLevels: [String:Float]?
    func inputLevel(_ id: String) -> Float {
        min(1,max(0,inputLevels?[id] ?? 1))
    }
    mutating func setInputLevel(_ id: String, _ value: Float) {
        guard value.isFinite else { return }
        if inputLevels == nil { inputLevels = [:] }
        inputLevels?[id] = min(1,max(0,value))
    }
    var routerAssignments: [String:String] {
        (assignments ?? [:]).filter { $0.key != "pc2" && $0.key != "soundpad" }
    }
    // Low byte selects a stereo pair. Zero attenuation preserves legacy lane values.
    var routerMap: [String:Int] {
        var result = [String:Int]()
        for (id,group) in routerAssignments {
            guard let lane = Self.channels.firstIndex(of:group) else { continue }
            result[id] = lane | (Int(((1-inputLevel(id))*100).rounded()) << 8)
        }
        if useRouter == true {
            for (lane,id) in routerSources.enumerated() where !Self.channels.contains(id) {
                result[id] = lane // standalone trim is applied in the mixer
            }
        }
        return result
    }
    mutating func setLink(_ bus: MixBus, enabled: Bool) {
        guard bus != .stream else { return }
        if links == nil { links = [:] }
        links?[bus.rawValue] = enabled
        guard enabled else { return }
        for id in Set(channels(on:.stream).map { source(for:$0) }) where includes(id,bus) {
            let from = route(id,.stream)
            var to = route(id,bus)
            to.level = from.level
            to.muted = from.muted
            set(id,bus,to)
        }
    }
    func source(for id: String) -> String {
        if let group = assignments?[id], Self.channels.contains(group) { return group }
        return id
    }
    var applications: [String] {
        let ids = Set(allSlots + Array((assignments ?? [:]).keys))
        return ids.filter { !["", "mic", "pc2", "soundpad", "system"].contains($0) && !Self.channels.contains($0) }.sorted()
    }
    mutating func assignApp(_ id: String, to group: String) {
        guard !id.isEmpty, group.isEmpty || Self.channels.contains(group) else { return }
        // Replace a standalone strip in place. Never leave two controls for one bus.
        if !group.isEmpty {
            for bus in MixBus.allCases {
                var ids = channels(on:bus)
                guard let index = ids.firstIndex(of:id) else { continue }
                if ids.contains(group) { ids.remove(at:index) }
                else { ids[index] = group }
                storeChannels(ids,on:bus)
            }
        }
        var map = assignments ?? [:]
        map[id] = group.isEmpty ? nil : group
        assignments = map
    }
    var routes: [String: [MatrixRoute]] = [:]
    var slots: [String] = ["mic", "", "", "pc2"]
    // Profiles created before independent layouts use slots as the shared default.
    private var layouts: [Int:[String]]?
    // The visible order is authoritative. Legacy layouts seed profiles without lists.
    private var channelLists: [Int:[String]]?
    func channels(on bus: MixBus) -> [String] {
        (channelLists?[bus.rawValue] ?? layouts?[bus.rawValue] ?? slots).filter { !$0.isEmpty }
    }
    private mutating func storeChannels(_ ids: [String], on bus: MixBus) {
        if channelLists == nil { channelLists = [:] }
        channelLists?[bus.rawValue] = ids
    }
    mutating func addChannel(_ id: String, on bus: MixBus) {
        let target = source(for:id)
        guard !id.isEmpty, !includes(target,bus) else { return }
        var send = route(target,bus)
        if send.level == 0 && !send.muted && routes[target] == nil {
            send.level = 0.5
            set(target,bus,send)
        }
        storeChannels(channels(on:bus) + [target],on:bus)
        if bus != .stream && links?[bus.rawValue] == true && includes(target,.stream) {
            let origin = route(target,.stream)
            var linked = route(target,bus)
            linked.level = origin.level; linked.muted = origin.muted
            set(target,bus,linked)
        }
    }
    mutating func removeChannel(_ id: String, on bus: MixBus) {
        guard !id.isEmpty, channels(on:bus).contains(id) else { return }
        let remaining = channels(on:bus).filter { $0 != id }
        storeChannels(remaining,on:bus)
        let target = source(for:id)
        if !includes(target,bus) { solos?[bus.rawValue]?.remove(target) }
    }
    mutating func moveChannel(_ id: String, to index: Int, on bus: MixBus) {
        var ids = channels(on:bus)
        guard ids.indices.contains(index), let old = ids.firstIndex(of:id), old != index else { return }
        ids.remove(at:old)
        ids.insert(id,at:index)
        storeChannels(ids,on:bus)
    }
    func layout(_ bus: MixBus) -> [String] {
        let first = Array(channels(on:bus).prefix(4))
        return first + Array(repeating:"",count:4-first.count)
    }
    func includes(_ sourceID: String, _ bus: MixBus) -> Bool {
        !sourceID.isEmpty && channels(on:bus).contains { source(for:$0) == sourceID }
    }
    // Preserve the personal controls. Only import audible legacy sends into broadcast tabs.
    // Hardware XLR gain is upstream of the mixer. Discard legacy software
    // boosts without changing the mix's fader, mute or master controls.
    mutating func clearLegacyXLRGain() {
        guard var mic = routes["mic"] else { return }
        for i in mic.indices { mic[i].gainDB = 0 }
        routes["mic"] = mic
    }
    mutating func migrateTabs() {
        clearLegacyXLRGain()
        for bus in MixBus.allCases where layouts?[bus.rawValue]?.count != 4 {
            var row = slots
            if bus != .headphone {
                for i in row.indices where route(source(for:row[i]),bus).gain == 0 {
                    row[i] = ""
                }
            }
            if layouts == nil { layouts = [:] }
            layouts?[bus.rawValue] = row
        }
        for bus in MixBus.allCases {
            let active = solos?[bus.rawValue]?.filter { includes($0,bus) }
            solos?[bus.rawValue] = active
        }
    }
    var allSlots: [String] { MixBus.allCases.flatMap { channels(on:$0) } }
    var pads: [String] = ["", "", "", ""]
    var monitorBus: MixBus = .headphone
    var highPass = false
    var gate = false
    var masters: [Int:MatrixRoute]?
    var solos: [Int:Set<String>]?
    var links: [Int:Bool]?
    var profile: Int?
    func master(_ bus: MixBus) -> MatrixRoute { masters?[bus.rawValue] ?? MatrixRoute() }
    func isSolo(_ id: String, _ bus: MixBus) -> Bool { solos?[bus.rawValue]?.contains(id) == true }
    func effective(_ id: String, _ bus: MixBus) -> Float {
        guard includes(id,bus) else { return 0 }
        if let selected = solos?[bus.rawValue], !selected.isEmpty && !selected.contains(id) { return 0 }
        return route(id,bus).gain * master(bus).gain
    }
    mutating func solo(_ id: String, _ bus: MixBus) {
        guard !id.isEmpty else { return }
        var values = solos ?? [:]
        var active = values[bus.rawValue] ?? []
        if !active.insert(id).inserted { active.remove(id) }
        values[bus.rawValue] = active
        solos = values
    }
    mutating func editRoute(_ id: String, _ bus: MixBus, _ edit: (inout MatrixRoute)->Void) {
        var route = self.route(id,bus)
        edit(&route)
        set(id,bus,route)
        if bus == .stream {
            for other in MixBus.allCases where other != bus && links?[other.rawValue] == true && includes(id,other) {
                var linked = self.route(id,other)
                linked.level = route.level
                linked.muted = route.muted
                set(id,other,linked)
            }
        }
    }
    var dynamics: Dynamics?
    var inserts: [Insert]?
    var padOptions: [Int:PadOptions]?
    var brightness: Int?
    var breathing: Bool?
    // Arena 3.3.2 0x140041D10. nil leaves the device unchanged, -1 turns it off.
    var ringEffect: Int?
    var inactiveKeyColor: Int?
    var syncPadLights: Bool?
    static let padLEDs: [UInt16] = [0x204a,0x204d,0x2050,0x2053]
    static let mutePalette: [UInt16] = [0,1,4,6,5,2,3,7]
    static func palette(_ zone: Int) -> [Int] {
        switch zone {
        case 3: return [0,1,5,6]
        case 4: return [2,4,3,7]
        default: return Array(0...7)
        }
    }
    func padLights(playing: Int) -> [(UInt16,UInt16)] {
        guard syncPadLights == true else { return [] }
        return Self.padLEDs.enumerated().map { index, address in
            let active = playing & (1 << index) != 0
            return (address, active ? 2 : pads[index].isEmpty ? 0 : 1)
        }
    }
    var ai: Bool?
    var vstPath: String?
    var vstWet: Float?
    var lights: [String: Int]?
    static let ledRegisters: [UInt16] = [0x2027,0x2029,0x2028,0x203b,0x203c,0x2049,0x204c,0x204f,0x2052]
    var voiceSemitones: Int?
    var padModes: [String]?
    func padMode(_ i: Int) -> String {
        guard let modes = padModes, modes.count == 4 else { return "once" }
        return modes[i]
    }
    mutating func importLighting(_ values:[UInt16:Int]) {
        if let n = values[0x2023], (0...100).contains(n) { brightness = n; breathing = false }
        if values[0x2022] == 0 { ringEffect = -1 }
        else if values[0x2022] == 1, let n = values[0x2024], (0...10).contains(n) { ringEffect = n }
        if let n = values[0x2056], n == values[0x205b], (0...1).contains(n) { inactiveKeyColor = n }
        var result = lights ?? [:]
        for (i,key) in Self.ledRegisters.enumerated() {
            guard let raw = values[key], (0...7).contains(raw) else { continue }
            let n = i == 3 || i == 4 ? Self.mutePalette.firstIndex(of:UInt16(raw)) : raw
            if let n, Self.palette(i).contains(n) { result[String(i)] = n }
        }
        lights = result
    }
    func displayState(_ bus: MixBus) -> [(UInt16, UInt16)] {
        let slots = layout(bus)
        var result: [(UInt16, UInt16)] = [(0x202a, bus == .headphone ? 2 : bus == .stream ? 1 : 3)]
        for i in 0..<4 {
            if slots[i].isEmpty { result.append((0x203e + UInt16(3*i), 1)); continue }
            let r = route(source(for: slots[i]), bus)
            result.append((0x203e + UInt16(3*i), r.muted ? 1 : 2))
        }
        for i in 0..<4 {
            if slots[i].isEmpty { result.append((0x202d + UInt16(3*i), 0)); continue }
            let r = route(source(for: slots[i]), bus)
            result.append((0x202d + UInt16(3*i), UInt16((max(0,min(1,r.level))*100).rounded())))
        }
        if let ringEffect, (-1...10).contains(ringEffect) {
            result.append((0x2022,ringEffect < 0 ? 0 : 1))
            result.append((0x2024,UInt16(max(0,ringEffect))))
        }
        if let inactiveKeyColor, (0...1).contains(inactiveKeyColor) {
            result += [(0x2056,UInt16(inactiveKeyColor)),(0x205b,UInt16(inactiveKeyColor))]
        }
        for (i,address) in Self.ledRegisters.enumerated() {
            guard let color = lights?[String(i)], Self.palette(i).contains(color) else { continue }
            result.append((address, i == 3 || i == 4 ? Self.mutePalette[color] : UInt16(color)))
        }
        return result
    }
    func route(_ source: String, _ bus: MixBus) -> MatrixRoute {
        if source.hasPrefix("return:") { return MatrixRoute(level: 0) }
        if let r = routes[source], r.count == 3 {
            var route = r[bus.rawValue]
            if source == "mic" { route.gainDB = 0 }
            return route
        }
        if Self.channels.contains(source) {
            // New groups are private until explicitly sent to Stream or Chat.
            return MatrixRoute(level: bus == .headphone ? 1 : 0)
        }
        // Voice is kept out of game stream; PS5 kept out of voice chat by default.
        return MatrixRoute(level: source == "mic" ? (bus == .chat ? 1 : 0) : (bus == .chat && source != "soundpad" ? 0 : 1))
    }
    mutating func set(_ source: String, _ bus: MixBus, _ value: MatrixRoute) {
        var r = MixBus.allCases.map { route(source, $0) }
        r[bus.rawValue] = value
        routes[source] = r
    }
    // Arena 3.3.2's setChannelGainDb updates this source in all three buses.
    // New edits use Arena’s range. Older routes below -48 dB retain their trim.
    // Old per-bus values are preserved on load; only an explicit gain edit synchronizes them.
    mutating func setSourceGainDB(_ source: String, _ decibels: Float) {
        guard source != "mic", decibels.isFinite else { return }
        let value = max(-48, min(48, decibels))
        for bus in MixBus.allCases {
            var r = route(source, bus)
            r.gainDB = value
            set(source, bus, r)
        }
    }
    static let url = g3ConfigDir.appendingPathComponent("matrix-v1.json")
    static func profileURL(_ i: Int) -> URL { g3ConfigDir.appendingPathComponent("profile-\(i).json") }
    static func previous(_ target:URL) -> URL { target.appendingPathExtension("backup") }
    static func readSnapshot(_ url:URL) -> Self? {
        guard let data = try? Data(contentsOf:url), let s = try? JSONDecoder().decode(Self.self,from:data),
              s.slots.count == 4, s.pads.count == 4, (0...2).contains(s.profile ?? 0),
              (s.dynamics?.bands.count ?? 10) == 10, s.strips?.values.allSatisfy({ $0.dynamics.bands.count == 10 }) != false
        else { return nil }
        return s
    }
    static func writeSnapshot(_ data:Data,to url:URL) throws {
        let backup = previous(url)
        if let old = try? Data(contentsOf:url), old != data, readSnapshot(url) != nil {
            if let date = try? backup.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate,
               Date().timeIntervalSince(date) < 300 { /* retain a checkpoint across slider edits */ }
            else { try? old.write(to:backup,options:.atomic) }
        }
        try data.write(to:url,options:.atomic)
    }
    static func load(_ index: Int? = nil) -> MatrixSettings {
        let target = index.map(profileURL) ?? url
        guard let s = readSnapshot(target) ?? readSnapshot(previous(target)) else {
            var fresh = Self(); fresh.migrateTabs(); return fresh
        }
        var updated = s
        updated.migrateTabs()
        if updated.inserts == nil, let old = updated.vstPath {
            updated.inserts = [Insert(path: old,wet: updated.vstWet ?? 1)]
        }
        return updated
    }
    func save() {
        try? FileManager.default.createDirectory(at: g3ConfigDir, withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(self) { try? Self.writeSnapshot(d,to:Self.url); try? Self.writeSnapshot(d,to:Self.profileURL(profile ?? 0)) }
    }
}

// Software pickup also works before implementing the device's display synchronization.
struct FaderPickup {
    var previous: Float?
    var armed = true
    mutating func reset() { previous = nil; armed = true }
    mutating func accept(_ value: Float, target: Float) -> Bool {
        defer { previous = value }
        if !armed { return true }
        if abs(value - target) <= 0.02 || previous.map({ ($0 - target) * (value - target) <= 0 }) == true {
            armed = false; return true
        }
        return false
    }
}


// Two crossfaded variable delays. At 48 kHz one window spans 40 ms.
// Both stereo channels share the read phase so the stereo image stays aligned.
final class VoicePitch {
    private var ring = [Float](repeating: 0, count: 8192)
    private var cursor = 0
    private var phase = 0.0
    private var step = 0.0
    private var current = 0
    func configure(_ semitones: Int) {
        let n = min(12, max(-12, semitones))
        guard current != n else { return }
        current = n
        step = (1 - pow(2.0, Double(n) / 12.0)) / 1920
    }
    private func read(_ offset: Double, _ channel: Int) -> Float {
        let delay = 2 + offset * 1920
        let integer = Int(delay)
        let fraction = Float(delay - Double(integer))
        let index = (cursor - integer) & 4095
        let a = ring[2 * index + channel]
        return a + fraction * (ring[2 * ((index - 1) & 4095) + channel] - a)
    }
    func process(_ pair: (Float, Float)) -> (Float, Float) {
        ring[cursor*2] = pair.0.isFinite ? pair.0 : 0
        ring[cursor*2+1] = pair.1.isFinite ? pair.1 : 0
        defer { cursor = (cursor+1) & 4095 }
        guard current != 0 else { return pair }
        let other = phase < 0.5 ? phase + 0.5 : phase - 0.5
        let weight = Float(1 - abs(2*phase - 1))
        let l = read(phase, 0)*weight + read(other, 0)*(1-weight)
        let r = read(phase, 1)*weight + read(other, 1)*(1-weight)
        phase += step
        phase -= floor(phase)
        return (l, r)
    }
}

// Routing-only interchange. Never load plugin paths, sound files or shortcuts from a route map.
struct MixerRouting: Codable {
    let version: Int
    let strips: [Int:[String]]
    let assignments: [String:String]
    let inputs: [String:Float]
    let routes: [String:[MatrixRoute]]
    let masters: [Int:MatrixRoute]
    let links: [Int:Bool]
    let solos: [Int:Set<String>]
    init(_ settings: MatrixSettings) {
        version = 1
        strips = Dictionary(uniqueKeysWithValues:MixBus.allCases.map { ($0.rawValue,settings.channels(on:$0)) })
        assignments = settings.assignments ?? [:]
        inputs = settings.inputLevels ?? [:]
        routes = settings.routes
        masters = settings.masters ?? [:]
        links = settings.links ?? [:]
        solos = settings.solos ?? [:]
    }
    func data() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted,.sortedKeys]
        return try encoder.encode(self)
    }
}

extension MatrixSettings {
    func applyingRouting(_ data:Data) throws -> Self {
        let error = MatrixError.message("Неверная конфигурация Pro Router")
        guard data.count <= 4_194_304 else { throw error }
        let map = try JSONDecoder().decode(MixerRouting.self,from:data)
        func valid(_ r:MatrixRoute) -> Bool { (0...1).contains(r.level) && (-60...48).contains(r.gainDB) }
        func sourceID(_ id:String) -> Bool {
            !id.isEmpty && id.utf8.count < 256 && !id.hasPrefix("return:") && !id.contains("/") && !id.contains("\0")
        }
        let buses = Set(MixBus.allCases.map(\.rawValue))
        guard map.version == 1, Set(map.strips.keys) == buses,
              buses.isSuperset(of:map.masters.keys), buses.isSuperset(of:map.solos.keys),
              buses.isSuperset(of:map.links.keys),
              map.assignments.allSatisfy({ sourceID($0.key) && $0.key != "mic" && !Self.channels.contains($0.key) && Self.channels.contains($0.value) }),
              map.inputs.allSatisfy({ sourceID($0.key) && (0...1).contains($0.value) }),
              map.routes.allSatisfy({ sourceID($0.key) && $0.value.count == 3 && $0.value.allSatisfy(valid) }),
              map.masters.values.allSatisfy({ valid($0) && $0.gainDB <= 12 }) else { throw error }
        var result = self
        result.assignments = map.assignments
        result.inputLevels = map.inputs
        result.routes = map.routes
        result.clearLegacyXLRGain()
        result.masters = map.masters
        result.solos = map.solos
        result.links = map.links
        for bus in MixBus.allCases {
            guard let ids = map.strips[bus.rawValue], ids.count <= 256, ids.allSatisfy(sourceID) else { throw error }
            let targets = ids.map { result.source(for:$0) }
            guard Set(targets).count == ids.count, Set(targets).isSuperset(of:map.solos[bus.rawValue] ?? []) else { throw error }
            result.storeChannels(targets,on:bus)
        }
        if result.useRouter == true && !result.routerFits { throw error }
        return result
    }
}
