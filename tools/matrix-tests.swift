import Foundation
import AVFoundation
import CoreAudio

@main struct MatrixTests {
    static func main() throws {
        do {
            for failures in 0...4 {
                var attempts = 0, repairs = 0
                do {
                    try MatrixEngine.startWithRouterRecovery(start:{
                        attempts += 1
                        if attempts <= failures { throw MatrixEngine.RouterUnavailable() }
                    },repair:{ repairs += 1; return true })
                    precondition(failures < 4)
                } catch is MatrixEngine.RouterUnavailable { precondition(failures == 4) }
                precondition(repairs == min(failures,3) && attempts == repairs+1)
            }
            do {
                try MatrixEngine.startWithRouterRecovery(start:{ throw MatrixError.message("unrelated") },
                                                         repair:{ preconditionFailure("unexpected repair") })
                preconditionFailure()
            } catch is MatrixError {}
            print("PASS router startup retries transient errors only and stops after three repairs")
            precondition(G3ConnectionLevels.isMain("AppleUSBAudioEngine:Maono:G3:unit:1,2"))
            precondition(!G3ConnectionLevels.isMain("AppleUSBAudioEngine:Maono:G3:unit:4,5"))
            precondition(!G3ConnectionLevels.isMain("G3Router_UID"))
            let hid = G3HID()
            var button = G3NoiseButton()
            var modes = [0]
            hid.onEvent = { event in
                guard case .button(.noise, let down) = event else { return }
                button.receive(down)
                if let next = button.next(from:modes.last) { modes.append(next) }
            }
            // g3-full (2).pcapng, frames 44930 and 45036.
            let press:[UInt8] = [0xc4,11,0,0,3,0x5f,0x20,2,0,0xad,0xfe]
            let release:[UInt8] = [0xc4,11,0,0,3,0x5f,0x20,1,0,0xae,0xfe]
            for _ in 0..<3 {
                for packet in [press,press,release] { hid.handle(packet,packet.count) }
            }
            precondition(modes == [0,1,2,0])
            button.receive(true)
            precondition(button.next(from:nil) == nil)
            button.receive(false); button.receive(true)
            precondition(button.next(from:0) == 2)
            print("PASS main USB endpoint selection and Windows NR press/release cycle")
        }
        do {
            typealias Device = VirtualChannels.OutputCandidate
            let speakers = Device(id:1,uid:"mac",name:"Speakers",transport:kAudioDeviceTransportTypeBuiltIn)
            let pc2 = Device(id:2,uid:"pc2",name:"G3 PC-2",transport:kAudioDeviceTransportTypeUSB)
            let main = Device(id:3,uid:"usb",name:"G3",transport:kAudioDeviceTransportTypeUSB)
            let other = Device(id:4,uid:"other",name:"Headset",transport:kAudioDeviceTransportTypeUSB)
            let available = [speakers,pc2,main,other]
            for current in VirtualChannels.uids {
                precondition(VirtualChannels.destinations(current:current,previous:"mac",available:available) == [3,1])
                precondition(VirtualChannels.destinations(current:current,previous:nil,available:available) == [3,1])
            }
            precondition(VirtualChannels.destinations(current:"other",previous:"mac",available:available).isEmpty)
            precondition(VirtualChannels.destinations(current:VirtualChannels.router,previous:"other",available:[pc2,speakers,other]) == [4,1])
            precondition(VirtualChannels.destinations(current:VirtualChannels.router,previous:"usb",available:[speakers]) == [1])
            print("PASS exit to main G3, preserve manual output, fallback after unplug")
        }
        func check(_ actual: [Float], _ expected: Float) {
            precondition(actual.allSatisfy { abs($0 - expected) < 0.00001 }, "wrong mix: \(actual.prefix(4)), expected \(expected)")
        }
        do {
            let engine = MatrixEngine()
            var config = MatrixSettings()
            for bus in MixBus.allCases {
                config.addChannel("music",on:bus)
                config.set("music",bus,MatrixRoute(level:0.5))
            }
            var block = 0
            let targets: [Float] = [0, 0.5, 1]
            var reference = [Float](repeating:0.5,count:3)
            _ = engine.testProcess([[Float](repeating:0.1,count:256)],names:["music"],value:config,
                                   monitor:true,allowed:true,blocks:40) { _, outputs in
                if block == 0 {
                    for bus in MixBus.allCases {
                        config.set("music",bus,MatrixRoute(level:targets[bus.rawValue]))
                    }
                    engine.update(config)
                } else {
                    for i in 0..<3 {
                        let samples = outputs[i].mData!.assumingMemoryBound(to:Float.self)
                        for f in 0..<128 {
                            reference[i] += (targets[i] - reference[i]) * 0.004
                            if abs(targets[i] - reference[i]) < 0.000001 { reference[i] = targets[i] }
                            precondition(abs(samples[2*f] - reference[i]*0.1) < 0.000001)
                        }
                    }
                }
                block += 1
            }
            print("PASS gain ramps match scalar reference across 40 buffers on all three buses")
        }
        do {
            let legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(MatrixSettings())) as! [String:Any]
            let legacyData = try JSONSerialization.data(withJSONObject:legacy.merging(["encoderBus":1]) { _,new in new })
            let decoded = try JSONDecoder().decode(MatrixSettings.self,from:legacyData)
            let saved = try JSONSerialization.jsonObject(with:JSONEncoder().encode(decoded)) as! [String:Any]
            precondition(saved["encoderBus"] == nil)
            let analyzer = ChannelAnalyzer()
            analyzer.select("music")
            for n in 0..<4096 {
                let x = Float(sin(2 * Double.pi * 1000 * Double(n) / 48000))
                analyzer.push((x,x))
            }
            let amplitudes = ChannelAnalyzer.measure(analyzer.snapshot())
            precondition(amplitudes[5] > 0.99 && amplitudes[4] < 0.001)
            let processor = StripProcessor()
            var o = StripOptions(duck:18,duckEnabled:false)
            processor.configure(o)
            for _ in 0..<1000 { precondition(processor.process((1,1),mic:1).0 == 1) }
            o.duckEnabled = true; o.attackMS = 1; o.releaseMS = 20; o.sensitivity = -20
            processor.configure(o)
            for _ in 0..<1000 { precondition(processor.process((1,1),mic:0.01).0 == 1) }
            for _ in 0..<480 { _ = processor.process((1,1),mic:0.5) }
            precondition(processor.process((1,1),mic:0).0 < 0.13)
            for _ in 0..<18000 { _ = processor.process((1,1),mic:0) }
            precondition(processor.process((1,1),mic:0).0 > 0.99)
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
            defer { try? FileManager.default.removeItem(at:root) }
            let url = root.appendingPathComponent("profile.json")
            var test = MatrixSettings()
            try MatrixSettings.writeSnapshot(JSONEncoder().encode(test),to:url)
            let path = root.appendingPathComponent("Test.vst3")
            try Data().write(to:path)
            o.chain = [Insert(path:path.path,wet:0.5),Insert(path:path.path,bypass:true)]
            test.strips = ["music":o]
            try MatrixSettings.writeSnapshot(JSONEncoder().encode(test),to:url)
            try Data("bad".utf8).write(to:url)
            precondition(MatrixSettings.readSnapshot(url) == nil && MatrixSettings.readSnapshot(MatrixSettings.previous(url)) != nil)
            let preset = try ProcessingPreset(test,id:"music",folder:root)
            let copy = try preset.applying(to:test,id:"new",installed:[path.path],folder:root)
            precondition(copy.strips?["new"]?.effects.count == 2 && copy.strips?["new"]?.effects.last?.bypass == true)
            let data = try ProfileArchive.pack(test,root:root)
            let unpacked = try ProfileArchive.unpack(data,into:0,installed:[path.path],root:root)
            precondition(unpacked.strips?["music"]?.effects.first?.wet == 0.5)
            let startTime = ProcessInfo.processInfo.systemUptime
            var bench:Float = 0
            for _ in 0..<480000 { bench += processor.process((0.2,0.2),mic:0.1).0 }
            print("PASS legacy encoder removal, spectrum, ducking, checkpoint, FX chain. 10s stereo strip ms:",(ProcessInfo.processInfo.systemUptime-startTime)*1000,bench)
        }
        let engine = MatrixEngine()
        let mic = [Float](repeating: 0.1, count: 960)
        let pc2 = [Float](repeating: 0.2, count: 960)
        var s = MatrixSettings()
        var out = engine.testProcess([mic, pc2], names: ["mic", "pc2"], value: s)
        check(out[0], 0.2); check(out[1], 0.2); check(out[2], 0.1)
        let music = [Float](repeating: 0.3, count: 960)
        s.addChannel("com.test.music",on:.stream)
        s.addChannel("com.test.music",on:.headphone)
        out = engine.testProcess([mic, pc2, music], names: ["mic", "pc2", "com.test.music"], value: s)
        check(out[0], 0.5); check(out[1], 0.5); check(out[2], 0.1)
        check(out[3], 0)
        do {
            var v = s
            v.pc2OutputSource = MixBus.stream.rawValue
            let e = MatrixEngine()
            func block(_ allowed:Bool = true) -> [[Float]] {
                e.testProcess([mic,pc2,music],names:["mic","pc2","com.test.music"],value:v,monitor:true,allowed:allowed)
            }
            check(block(false)[3],0)
            check(block()[3],0.3)
            v.pc2OutputSource = -1
            check(block()[3],0.1)
            v.editRoute("mic",.chat) { $0.muted = true }
            check(block()[3],0)
            v.strips = ["com.test.music":StripOptions(delay:10)]
            check(block()[1],0.2)
            check(block()[1],0.5)
            v.strips = ["com.test.music":StripOptions(duck:20)]
            let ducked = block()
            precondition(ducked[1].last! < 0.36)
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
            defer { try? FileManager.default.removeItem(at:folder) }
            try e.startStems(folder)
            _ = block()
            precondition(!e.stemError)
            e.stopStems()
            let dir = try FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil)[0]
            let files = try FileManager.default.contentsOfDirectory(at:dir,includingPropertiesForKeys:nil)
            precondition(files.count == 4)
            for url in files {
                let file = try AVAudioFile(forReading:url)
                precondition(file.length == 480 && file.fileFormat.channelCount == 2)
            }
            print("PC-2 mix-minus, blocked output, XLR mute, delay, ducking and WAV tracks OK")
        }
        out = engine.testProcess([mic, pc2], names: ["mic", "pc2"], value: s, monitor: true)
        check(out[0], 0); check(out[1], 0.2); check(out[2], 0.1)
        s.monitorBus = .chat
        out = engine.testProcess([mic, pc2], names: ["mic", "pc2"], value: s, monitor: true, allowed: true)
        check(out[0], 0.1); check(out[1], 0.2); check(out[2], 0.1)
        do {
            var v = s
            v.monitorBus = .stream
            v.pc2OutputSource = 1
            v.set("mic",.stream,MatrixRoute(level:1))
            let e = MatrixEngine()
            func play() -> [[Float]] { e.testProcess([mic,pc2],names:["mic","pc2"],value:v,monitor:true,allowed:true) }
            let normal = play()
            check(normal[0],0.3)
            check(normal[1],0.3); check(normal[2],0.1); check(normal[3],0.1)
            e.directMonitoring(true)
            let direct = play()
            check(direct[0],0.2); check(direct[1],0.3); check(direct[2],0.1); check(direct[3],0.1)
            e.directMonitoring(false)
            for bus in MixBus.allCases { v.set("mic",bus,MatrixRoute(level:1,gainDB:12)) }
            v.monitorBus = .headphone
            let equal = e.testProcess([mic],names:["mic"],value:v,monitor:true,allowed:true)
            for i in 0...2 { check(equal[i],0.1) }
            v.migrateTabs()
            precondition(v.routes["mic"]?.allSatisfy { $0.gainDB == 0 } == true)
            v.setSourceGainDB("mic",12)
            precondition(v.routes["mic"]?.allSatisfy { $0.gainDB == 0 } == true)
            let stereo = (0..<480).flatMap { _ in [Float(0.7),Float(-0.2)] }
            let raw = e.testProcess([stereo],names:["mic"],value:v,monitor:true,allowed:true)
            for i in 0...2 { precondition(raw[i] == stereo) }
            v.editRoute("mic",.headphone) { $0.level = 0.5 }
            let half = e.testProcess([mic],names:["mic"],value:v,monitor:true,allowed:true)
            check(half[0],0.05); check(half[1],0.1); check(half[2],0.1)
            print("PASS unboosted stereo XLR, legacy trim removal, independent faders and direct monitor isolation")
        }
        s.monitorBus = .headphone
        s.set("pc2", .stream, MatrixRoute(level: 0.25))
        out = engine.testProcess([mic, pc2], names: ["mic", "pc2"], value: s)
        check(out[0], 0.2); check(out[1], 0.05); check(out[2], 0.1)
        s.set("pc2", .stream, MatrixRoute(level: 1, muted: true))
        out = engine.testProcess([mic, pc2], names: ["mic", "pc2"], value: s)
        check(out[0], 0.2); check(out[1], 0); check(out[2], 0.1)
        s.set("pc2", .stream, MatrixRoute(level: 0.5, gainDB: 6.0206))
        out = engine.testProcess([mic, pc2], names: ["mic", "pc2"], value: s)
        check(out[1], 0.2)
        let levels = MixBus.allCases.map { s.route("pc2", $0).level }
        let mutes = MixBus.allCases.map { s.route("pc2", $0).muted }
        s.setSourceGainDB("pc2", -6.0206)
        precondition(MixBus.allCases.allSatisfy { abs(s.route("pc2", $0).gainDB + 6.0206) < 0.0001 })
        precondition(MixBus.allCases.map { s.route("pc2", $0).level } == levels)
        precondition(MixBus.allCases.map { s.route("pc2", $0).muted } == mutes)
        s.setSourceGainDB("pc2", .nan)
        precondition(s.route("pc2", .headphone).gainDB.isFinite)
        out = engine.testProcess([mic, pc2], names: ["mic", "pc2"], value: s)
        check(out[0], 0.1); check(out[1], 0.05); check(out[2], 0.1)
        out = engine.testProcess([[Float](repeating: .nan, count: 960)], names: ["pc2"], value: s)
        check(out[0], 0); check(out[1], 0); check(out[2], 0)
        var reset = MatrixSettings()
        reset.setSourceGainDB("pc2", 10)
        reset.setSourceGainDB("pc2", 0)
        let restoredGain = try! JSONDecoder().decode(MatrixSettings.self, from: JSONEncoder().encode(reset))
        precondition(MixBus.allCases.allSatisfy { restoredGain.route("pc2", $0).gainDB == 0 })
        print("PASS PC-2 +10 to 0 dB across all mixes after reload")
        var limits = MatrixSettings()
        limits.setSourceGainDB("pc2",12)
        out = engine.testProcess([[Float](repeating:0.6,count:960)],names:["pc2"],value:limits)
        check(out[0],0.7079)
        limits.setSourceGainDB("pc2",60)
        precondition(limits.route("pc2",.headphone).gainDB == 48)
        check(engine.testProcess([pc2],names:["pc2"],value:limits)[0],0.7079)
        limits.setSourceGainDB("pc2",-55)
        precondition(limits.route("pc2",.headphone).gainDB == -48)
        limits.importLighting([0x2022:1,0x2024:4,0x203b:2,0x203c:4,0x2023:64])
        precondition(limits.ringEffect == 4 && limits.brightness == 64 && limits.lights?["3"] == 5 && limits.lights?["4"] == 2)
        print("PASS gain ceiling, ring, brightness and inverse mute palettes")
        var groups = MatrixSettings()
        groups.assignApp("com.a", to: "mix.Music")
        groups.assignApp("com.b", to: "mix.Music")
        groups.slots[0] = "com.a"
        precondition(groups.applications == ["com.a", "com.b"])
        groups.set("mix.Music", .headphone, MatrixRoute(level: 0.5))
        groups.set("mix.Music", .stream, MatrixRoute(muted: true))
        out = engine.testProcess([mic, pc2], names: ["com.a", "com.b"], value: groups)
        check(out[0], 0.15); check(out[1], 0); check(out[2], 0)
        let frame: [Float] = (1...6).flatMap { [Float($0)/100, -Float($0)/100] }
        let block = Array(repeating: frame, count: 480).flatMap { $0 }
        for (index, group) in MatrixSettings.channels.enumerated() {
            groups.addChannel(group,on:.stream)
            groups.set(group, .stream, MatrixRoute(level: 0.25))
            out = engine.testProcess([block], names: ["router"], value: groups)
            precondition(out[1].count == 960)
            for i in out[1].indices { precondition(abs(out[1][i] - frame[2*index+i%2]*0.25) < 0.00001) }
            check(out[2], 0)
            groups.set(group, .stream, MatrixRoute(muted: true))
        }
        print("PASS grouped apps and isolated stereo pairs on all 6 lanes")
        let pads = MatrixEngine()
        let silence = [[Float](repeating: 0, count: 960)]
        pads.testPad(0, "loop", [0.1, 0.1])
        pads.testPad(1, "hold", pc2)
        pads.testPad(2, "hold", mic)
        pads.releasePad(2)
        var padMix = MatrixSettings()
        padMix.slots[2] = "soundpad"
        precondition(pads.playingPads() == 3 && padMix.padLights(playing:3).isEmpty)
        var led = MatrixSettings()
        led.pads = ["one","two","three",""]
        led.syncPadLights = true
        precondition(led.padLights(playing:pads.playingPads()).map { $0.1 } == [2,2,1,0])
        led.lights = ["3":6,"4":2,"1":2]
        led.inactiveKeyColor = 1
        for effect in -1...10 {
            led.ringEffect = effect
            let map = Dictionary(uniqueKeysWithValues:led.displayState(.headphone))
            precondition(map[0x2022] == (effect == -1 ? 0 : 1) && map[0x2024] == UInt16(max(effect,0)))
            precondition(map[0x203b] == 3 && map[0x203c] == 4 && map[0x2029] == 2)
            precondition(map[0x2056] == 1 && map[0x205b] == 1 && map[0x2058] == nil && map[0x205e] == nil)
        }
        let ledProfile = try JSONDecoder().decode(MatrixSettings.self, from: JSONEncoder().encode(led))
        precondition(ledProfile.ringEffect == 10 && ledProfile.syncPadLights == true)
        print("PASS ring modes, off-state lights, mute translation, SoundPad LEDs and profile")

        padMix.set("soundpad", .chat, MatrixRoute(muted: true))
        check(pads.testProcess(silence, names: ["mic"], value: padMix)[1], 0.3)
        check(pads.testProcess(silence, names: ["mic"], value: padMix)[1], 0.1)
        check(pads.testProcess(silence, names: ["mic"], value: padMix)[2], 0)
        precondition(pads.playingPads() == 1)
        padMix.set("pc2", .stream, MatrixRoute(level: 0.355, muted: true))
        let commands = Dictionary(uniqueKeysWithValues: padMix.displayState(.stream))
        precondition(commands[0x202a] == 1 && commands[0x2033] == 36 && commands[0x2044] == 1 && commands[0x2036] == 0)
        print("PASS pad overlap, release, repeat across buffers, isolated mute, display slot mapping")
        let pitch = VoicePitch()
        for shift in [-5, 0, 5] {
            pitch.configure(shift)
            var crossings = 0
            var previous: Float = 0
            for i in 0..<52800 {
                let x = Float(sin(Double(i) * Double.pi / 48))
                let (l,r) = pitch.process((x,-x))
                precondition(l.isFinite && abs(l+r) < 0.00001 && (shift != 0 || l == x))
                if i >= 4800 && previous <= 0 && l > 0 { crossings += 1 }
                previous = l
            }
            precondition(abs(Double(crossings) - 500 * pow(2.0, Double(shift)/12)) < 3)
            print("Pitch", shift, "measured Hz", crossings)
        }
        var opt = PadOptions()
        opt.volume = 0.25
        opt.buses = [false,true,false]
        padMix.padOptions = [0:opt]
        let split = pads.testProcess(silence, names:["mic"], value:padMix)
        check(split[0],0); check(split[1],0.025); check(split[2],0)
        var d = Dynamics()
        d.bands[5] = 6
        let filter = MicDSP()
        filter.configure(d)
        var top: Float = 0
        for n in 0..<4800 {
            let v = Float(sin(Double(n)*Double.pi/24))*0.1
            let y = filter.apply((v,-v))
            if n>1000 { top = max(top,abs(y.0)) }
        }
        precondition(abs(top-0.1995)<0.002)
        d.limiter = true; d.ceiling = -6
        filter.configure(d)
        precondition(abs(filter.apply((1,-1)).0) <= 0.502)
        d.limiter = false; d.compressor = true
        filter.configure(d)
        for _ in 0..<4800 { _ = filter.apply((1,1)) }
        precondition(filter.apply((1,1)).0 < 0.3)
        print("PASS per-pad level/buses, EQ +6 dB, compression and limiter")
        var linked = MatrixSettings()
        linked.links = [MixBus.headphone.rawValue:true]
        linked.editRoute("pc2",.stream) { $0.level = 0.5 }
        linked.masters = [MixBus.stream.rawValue:MatrixRoute(level:0.25)]
        out = engine.testProcess([mic,pc2], names:["mic","pc2"],value:linked)
        check(out[0],0.1); check(out[1],0.025); check(out[2],0.1)
        linked.solo("mic",.stream)
        out = engine.testProcess([mic,pc2], names:["mic","pc2"],value:linked)
        check(out[0],0.1); check(out[1],0); check(out[2],0.1)
        linked.solo("mic",.stream)
        linked.masters?[MixBus.chat.rawValue] = MatrixRoute(level:1, muted:true)
        out = engine.testProcess([mic,pc2], names:["mic","pc2"],value:linked)
        check(out[0],0.1); check(out[1],0.025); check(out[2],0)
        var tabs = MatrixSettings()
        tabs.migrateTabs()
        tabs.addChannel("music",on:.headphone)
        tabs.addChannel("browser",on:.stream)
        tabs.addChannel("game",on:.chat)
        tabs.set("game",.chat,MatrixRoute(level:1))
        let signals = [mic,pc2,music]
        let names = ["music","browser","game"]
        out = engine.testProcess(signals,names:names,value:tabs)
        check(out[0],0.1); check(out[1],0.2); check(out[2],0.3)
        for bus in MixBus.allCases {
            tabs.monitorBus = bus
            out = engine.testProcess(signals,names:names,value:tabs,monitor:true,allowed:true)
            check(out[0],[0.1,0.2,0.3][bus.rawValue])
            check(out[1],0.2); check(out[2],0.3)
        }
        print("PASS monitor follows active tab, both virtual outputs stay independent")
        tabs.removeChannel("browser",on:.stream)
        out = engine.testProcess(signals,names:names,value:tabs)
        check(out[0],0.1); check(out[1],0); check(out[2],0.3)
        tabs.addChannel("browser",on:.stream)
        out = engine.testProcess(signals,names:names,value:tabs)
        check(out[0],0.1); check(out[1],0.2); check(out[2],0.3)
        print("PASS independent audio sends, remove and restore")
        var layout = MatrixSettings()
        layout.slots[1] = "music.app"
        layout.editRoute("music.app",.chat) { $0.level = 0.39; $0.muted = true }
        layout.solo("music.app",.chat)
        layout.solo("music.app",.headphone)
        layout.addChannel("browser.app",on:.stream)
        layout.moveChannel("browser.app",to:1,on:.stream)
        layout.removeChannel("music.app",on:.chat)
        let encoded = try JSONEncoder().encode(layout)
        layout = try JSONDecoder().decode(MatrixSettings.self,from:encoded)
        precondition(layout.layout(.headphone)[1] == "music.app")
        precondition(layout.layout(.stream)[1] == "browser.app")
        precondition(layout.layout(.chat) == ["mic","pc2","",""])
        precondition(layout.applications == ["browser.app","music.app"])
        precondition(layout.isSolo("music.app",.headphone) && !layout.isSolo("music.app",.chat))
        precondition(layout.displayState(.chat).contains { $0.0 == 0x2033 && $0.1 == 0 })
        layout.addChannel("music.app",on:.chat)
        layout.moveChannel("music.app",to:1,on:.chat)
        let restored = Dictionary(uniqueKeysWithValues:layout.displayState(.chat))
        precondition(restored[0x2030] == 39 && restored[0x2041] == 1)
        layout.moveChannel("browser.app",to:0,on:.stream)
        precondition(layout.layout(.stream)[0] == "browser.app" && layout.layout(.chat)[0] == "mic")
        print("PASS independent layouts, restore, HID, solo, swap and profile roundtrip")
        var many = MatrixSettings()
        many.slots = ["","","",""]
        let keys = (1...6).map { "app.\($0)" }
        for key in keys {
            many.addChannel(key,on:.stream)

        }
        let audio = Array(repeating:mic,count:6)
        func verifyMix(_ settings: MatrixSettings) {
            let outputs = engine.testProcess(audio,names:keys,value:settings)
            check(outputs[0],0); check(outputs[1],0.6); check(outputs[2],0)
            precondition(Set(settings.channels(on:.stream)) == Set(keys))
        }
        verifyMix(many)
        precondition(many.layout(.stream) == Array(keys.prefix(4)))
        many.moveChannel(keys[5],to:0,on:.stream)
        verifyMix(many)
        precondition(many.layout(.stream) == [keys[5],keys[0],keys[1],keys[2]] && many.layout(.chat)[0].isEmpty)
        many.moveChannel(keys[5],to:4,on:.stream)
        let saved = try JSONDecoder().decode(MatrixSettings.self, from:JSONEncoder().encode(many))
        verifyMix(saved)
        precondition(saved.layout(.stream) == Array(keys.prefix(4)) && saved.channels(on:.stream)[4] == keys[5])
        many.removeChannel(keys[1],on:.stream)
        precondition(many.layout(.stream) == [keys[0],keys[2],keys[3],keys[5]])
        check(engine.testProcess(audio,names:keys,value:many)[1],0.5)
        print("PASS first four follow channel order, fifth promoted on deletion, persistence")
        var resume = MatrixSettings()
        precondition(!resume.canResume(connected:false,devices:["G3","G3 PC-2"]))
        precondition(!resume.canResume(connected:true,devices:["G3"]))
        precondition(resume.canResume(connected:true,devices:["G3","G3 PC-2"]))
        resume.useRouter = true
        precondition(!resume.canResume(connected:true,devices:["G3","G3 PC-2"]))
        precondition(resume.canResume(connected:true,devices:["G3","G3 PC-2","G3 Router"]))
        print("PASS delayed USB, audio endpoint and router readiness")
        var auto = MatrixSettings()
        auto.useRouter = true
        auto.slots = ["mix.System","mix.Game","audio.app",""]
        auto.assignApp("other.app",to:"mix.Game")
        auto.setInputLevel("audio.app",0.5)
        precondition(auto.routerSources[2] == "audio.app" && auto.routerMap == ["other.app":1,"audio.app":2])
        auto.set("mix.Game",.headphone,MatrixRoute(muted:true))
        auto.set("mix.System",.headphone,MatrixRoute(muted:true))
        out = engine.testProcess([block],names:["router"],value:auto)
        precondition(abs(out[0][0]-0.015)<0.00001)
        for i in 1...4 { auto.addChannel("example.\(i)",on:.headphone) }
        precondition(!auto.routerFits)
        auto.removeChannel("example.4",on:.headphone)
        precondition(auto.routerFits)
        print("PASS automatic stereo allocation, independent level, capacity and release")
        // A screen recorder capturing the monitor gets the call too. Neither
        // virtual microphone should contain it with headphone-only assignment.
        do {
            var call = MatrixSettings()
            call.useRouter = true
            call.monitorBus = .headphone
            let app = "com.hnc.Discord"
            call.slots = ["mic","","",""]
            call.migrateTabs()
            call.removeChannel("mic",on:.headphone)
            call.addChannel("mix.System",on:.headphone)
            call.addChannel(app,on:.headphone)
            call.addChannel("soundpad",on:.stream)
            call.set(app,.headphone,MatrixRoute(level:0.58))
            let pair = call.routerMap[app]! & 255
            var signal = [Float](repeating:0,count:12*512)
            for i in 0..<512 {
                signal[i*12+pair*2] = 0.1
                signal[i*12+pair*2+1] = -0.1
            }
            let result = MatrixEngine().testProcess([signal],names:["router"],value:call,monitor:true,allowed:true,blocks:20)
            precondition(abs(result[0][0]-0.058)<0.00001 && abs(result[0][1]+0.058)<0.00001)
            precondition(result.dropFirst().allSatisfy { $0.allSatisfy { $0 == 0 } })
            print("PASS headphone-only call stays out of Stream, Chat and PC-2")
        }
        var discord = MatrixSettings()
        discord.slots = ["mix.Chat","mic","",""]
        discord.assignApp("com.hnc.Discord",to:"mix.Chat")
        discord.assignApp("other.app",to:"mix.Chat")
        for b in MixBus.allCases { discord.set("mix.Chat",b,MatrixRoute()) }
        let chatSources = ["mic","com.hnc.Discord","other.app"]
        out = engine.testProcess([mic,pc2,music],names:chatSources,value:discord)
        check(out[0],0.5); check(out[1],0.5); check(out[2],0.6)
        discord.removeChannel("mix.Chat",on:.chat)
        out = engine.testProcess([mic,pc2,music],names:chatSources,value:discord)
        check(out[0],0.5); check(out[1],0.5); check(out[2],0.1)
        discord.useRouter = true
        out = engine.testProcess([block],names:["router"],value:discord)
        check(out[2],0)
        precondition(out[0].contains { $0 > 0 } && out[1].contains { $0 > 0 })
        discord.assignApp("com.hnc.Discord",to:"mix.Game")
        precondition(discord.routerAssignments["com.hnc.Discord"] == "mix.Game")
        precondition(discord.source(for:"com.hnc.Discord") == "mix.Game")
        print("PASS app routing follows explicit assignments and bus membership")
        var mix = MatrixSettings()
        mix.slots = ["pc2","soundpad","music.app",""]
        for id in ["pc2","soundpad","music.app"] { mix.assignApp(id,to:"mix.Game") }
        precondition(mix.layout(.headphone) == ["mix.Game","","",""])
        mix.setInputLevel("pc2",0.5)
        mix.setInputLevel("music.app",0.25)
        mix.setInputLevel("soundpad",0.2)
        precondition(mix.routerMap == ["music.app":1 | (75 << 8)])
        mix.set("mix.Game",.headphone,MatrixRoute(level:0.5))
        mix.set("mix.Game",.stream,MatrixRoute(level:0.8))
        mix.set("mix.Game",.chat,MatrixRoute(muted:true))
        let groupedEngine = MatrixEngine()
        groupedEngine.testPad(0,"once",mic)
        out = groupedEngine.testProcess([pc2,music],names:["pc2","music.app"],value:mix)
        check(out[0],0.0975); check(out[1],0.156); check(out[2],0)
        mix.setLink(.chat,enabled:true)
        precondition(mix.route("mix.Game",.chat).level == 0.8 && !mix.route("mix.Game",.chat).muted)
        mix.editRoute("mix.Game",.chat) { $0.level = 0.4 }
        precondition(mix.route("mix.Game",.stream).level == 0.8)
        mix.editRoute("mix.Game",.stream) { $0.level = 0.6 }
        precondition(mix.route("mix.Game",.chat).level == 0.6)
        mix.setLink(.chat,enabled:false)
        mix.editRoute("mix.Game",.stream) { $0.muted = true }
        mix.monitorBus = .stream
        var legacy = try JSONSerialization.jsonObject(with:JSONEncoder().encode(mix)) as! [String:Any]
        legacy["fixedMonitor"] = MixBus.chat.rawValue
        legacy["pc2Send"] = "Чат"
        var restoredMix = try JSONDecoder().decode(MatrixSettings.self,from:JSONSerialization.data(withJSONObject:legacy))
        for bus in MixBus.allCases {
            restoredMix.monitorBus = bus
            out = groupedEngine.testProcess([pc2,music],names:["pc2","music.app"],value:restoredMix,monitor:true,allowed:true)
            check(out[0],[0.0875,0,0.105][bus.rawValue])
            check(out[1],0); check(out[2],0.105); check(out[3],0)
        }
        let encodedMix = try JSONEncoder().encode(restoredMix)
        let json = String(decoding:encodedMix,as:UTF8.self)
        precondition(!json.contains("fixedMonitor") && !json.contains("pc2Send"))
        print("PASS old monitor override and PC-2 send ignored, active mix follows tabs, PC-2 input retained")
        let bundle = try MixerRouting(restoredMix).data()
        var dest = MatrixSettings()
        dest.pads[0] = "existing.wav"
        dest.profile = 2
        let applied = try dest.applyingRouting(bundle)
        precondition(applied.pads == dest.pads && applied.profile == dest.profile && applied.routes == restoredMix.routes)
        precondition(applied.allSlots == restoredMix.allSlots && applied.inputLevels == restoredMix.inputLevels)
        var malformed = try JSONSerialization.jsonObject(with:bundle) as! [String:Any]
        malformed["inputs"] = ["music.app":-1]
        let bad = try JSONSerialization.data(withJSONObject:malformed)
        precondition((try? dest.applyingRouting(bad)) == nil)
        print("PASS routing exchange, invalid levels rejected, profile and pads intact")
        var pickup = FaderPickup()
        precondition(!pickup.accept(1, target: 0.32))
        precondition(!pickup.accept(0.8, target: 0.32))
        precondition(pickup.accept(0.31, target: 0.32))
        precondition(pickup.accept(0.9, target: 0.32))
        pickup.reset()
        precondition(!pickup.accept(0.1, target: 0.5))
        precondition(pickup.accept(0.9, target: 0.5))
        let decoded = try JSONDecoder().decode(MatrixSettings.self, from: JSONEncoder().encode(s))
        precondition(decoded.route("pc2", .stream) == s.route("pc2", .stream))
        print("PASS: separate buses, linear 25%, independent mute, shared source gain preserving bus levels/mutes, finite output, pickup, settings roundtrip")
    }
}
