import AppKit
import AVFoundation

@main struct ControlsTests {
    @MainActor static func main() throws {
        _ = NSApplication.shared
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:tmp,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:tmp) }
        let source = tmp.appendingPathComponent("input.wav")
        do {
            let fmt = AVAudioFormat(standardFormatWithSampleRate:48000,channels:2)!
            var options = fmt.settings
            options[AVLinearPCMIsNonInterleaved] = false
            let file = try AVAudioFile(forWriting:source,settings:options)
            let pcm = AVAudioPCMBuffer(pcmFormat:fmt,frameCapacity:4800)!
            pcm.frameLength = 4800
            for i in 0..<4800 {
                for c in 0..<2 { pcm.floatChannelData![c][i] = i < 480 ? 0.125 : 0.25 }
            }
            try file.write(from:pcm)
        }
        let (url,wave) = try MatrixEngine.importPad(source,directory:tmp.appendingPathComponent("pads"))
        precondition(wave.count == 60 && wave.first == 0.125 && wave.last == 0.25)
        try FileManager.default.removeItem(at:source)
        let engine = MatrixEngine()
        var mix = MatrixSettings()
        mix.slots = ["soundpad","","",""]
        mix.padOptions = [0:PadOptions(resume:true)]
        engine.update(mix)
        func trigger() {
            engine.trigger(url.path,pad:0,mode:"hold"){ error in fatalError(String(describing:error)) }
            for _ in 0..<200 where engine.playingPads() == 0 { Thread.sleep(forTimeInterval:0.005) }
            precondition(engine.playingPads() == 1)
        }
        let silence = [Float](repeating:0,count:960)
        trigger()
        let first = engine.testProcess([silence],names:["mic"],value:mix)
        precondition(first[0].first == 0.125 && abs(engine.padProgress()[0]-0.1)<0.001)
        engine.releasePad(0)
        trigger()
        let next = engine.testProcess([silence],names:["mic"],value:mix)
        precondition(next[0].first == 0.25)
        engine.stopPads()
        trigger()
        precondition(engine.padProgress()[0] == 0)
        print("PASS library copy, waveform, hold, resume, stop/reset")
        let take = MatrixEngine()
        var voice = MatrixSettings()
        voice.set("mic",.stream,MatrixRoute(level:1))
        let raw = [Float](repeating:0.5,count:960)
        let live = [Float](repeating:0.125,count:960)
        take.beginTake()
        _ = take.testProcess([raw],names:["mic"],value:voice)
        take.finishTake()
        let hosts = ["dist", "console"].map {
            URL(fileURLWithPath: "build/\($0)/G3Mixer.app/Contents/MacOS/g3-fx").standardizedFileURL
        }
        guard let host = hosts.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw MatrixError.message("Build G3 Mixer before running tests")
        }
        let plugin = URL(fileURLWithPath:"build/fixture/Gain_artefacts/Release/VST3/Gain.vst3").standardizedFileURL.path
        voice.inserts = [Insert(path:plugin),Insert(path:plugin)]
        let graph = MatrixEngine()
        var edited = voice
        func identities() -> [UUID:ObjectIdentifier] { graph.testHosts(edited,root:tmp,host:host) }
        let initialHosts = identities()
        precondition(initialHosts.count == 2)
        edited.inserts!.reverse()
        precondition(identities() == initialHosts)
        let removed = edited.inserts!.removeLast()
        let added = Insert(path:plugin)
        edited.inserts!.append(added)
        let newHosts = identities()
        let kept = edited.inserts![0].id
        precondition(newHosts.count == 2 && newHosts[kept] == initialHosts[kept] && newHosts[added.id] != nil && newHosts[removed.id] == nil)
        edited.inserts = []
        precondition(identities().isEmpty)
        print("PASS live VST3 add, reorder, replace and remove, retained host identity")
        let wav = tmp.appendingPathComponent("export.wav")
        try take.exportTake(wav)
        let recorded = try AVAudioFile(forReading:wav)
        precondition(recorded.length == 480 && recorded.processingFormat.sampleRate == 48000 && recorded.processingFormat.channelCount == 2)
        let check = AVAudioPCMBuffer(pcmFormat:recorded.processingFormat,frameCapacity:480)!
        try recorded.read(into:check)
        precondition(check.floatChannelData![0][479] == 0.5 && check.floatChannelData![1][0] == 0.5)
        let state = Data([1,2,3])
        let firstID = voice.inserts![0].id
        try state.write(to:tmp.appendingPathComponent(firstID.uuidString+".bin"))
        let chain = try StudioChain(voice,folder:tmp).data()
        let (loaded,_) = try StudioChain.restore(chain,installed:[plugin],folder:tmp)
        let restored = try Data(contentsOf:tmp.appendingPathComponent(loaded[0].id.uuidString+".bin"))
        precondition(loaded.count == 2 && firstID != loaded[0].id && restored == state)
        precondition((try? StudioChain.restore(chain,installed:[],folder:tmp)) == nil)
        print("PASS Float32 WAV and isolated VST3 state roundtrip, missing plugin rejected")
        let rendered = try MatrixEngine.processTake(raw,voice,host)
        precondition(rendered.count == 960 && rendered.allSatisfy{$0 == 0.125})
        voice.bypassAll = true
        let dry = try MatrixEngine.processTake(raw,voice,host)
        precondition(dry == raw)
        voice.bypassAll = false
        voice.inserts = [Insert(path:plugin)]
        take.audition(voice,host:host) { fatalError($0) }
        var heard = false
        for _ in 0..<1000 {
            let result = take.testProcess([live],names:["mic"],value:voice,monitor:true,allowed:true)
            precondition(result[1] == live && result[2] == live && result[3].allSatisfy { $0 == 0 })
            if result[0].first == 0.25 { heard = true; break }
            Thread.sleep(forTimeInterval:0.01)
        }
        precondition(heard && !take.takeStatus().playing)
        take.discardTake()
        precondition(take.takeStatus().seconds == 0)
        print("PASS XLR dry capture, VST3 chain, bypass, headphones-only playback, isolated active sends")
        var sample = MatrixSettings()
        sample.migrateTabs()
        sample.wheelBus = -1
        sample.pads[1] = url.path
        sample.inserts = [Insert(path:plugin)]
        sample.followPhysical = true
        let archive = try ProfileArchive.pack(sample,root:tmp)
        let loadedProfile = try ProfileArchive.unpack(archive,into:2,installed:[plugin],root:tmp)
        precondition(loadedProfile.profile == 2 && loadedProfile.pads[1] != url.path)
        precondition(loadedProfile.inserts?.first?.path == plugin && loadedProfile.wheelBus == -1)
        precondition(loadedProfile.padOptions?[1]?.waveform == wave && loadedProfile.followPhysical == true)
        sample.padOptions = [0:PadOptions(buses:[])]
        let invalid = try ProfileArchive.pack(sample,root:tmp)
        precondition((try? ProfileArchive.unpack(invalid,into:2,installed:[plugin],root:tmp)) == nil)
        precondition(ReleaseCheck.parts("0.10.0") == [0,10,0] && ReleaseCheck.parts("../3.0") == nil)
        print("PASS profile archive, embedded SoundPad, installed VST3, malformed profile and release tags")
        do {
            let a = Insert(path:"a",wet:0.3,bypass:true), b = Insert(path:"b"), c = Insert(path:"c")
            let list = [a,b,c]
            let moved = Insert.reordered(list,from:a.id,to:c.id)!
            precondition(moved.map(\.id) == [b.id,c.id,a.id] && moved[2].wet == 0.3 && moved[2].bypass)
            precondition(Insert.reordered(moved,from:a.id,to:b.id)?.map(\.id) == list.map(\.id))
            precondition(Insert.reordered(list,from:UUID(),to:b.id) == nil)
            precondition(BandGraph.level(-50) == 12 && BandGraph.level(78) == 0 && BandGraph.level(500) == -12)
            var d = Dynamics(compressor:true,threshold:-20,ratio:2,limiter:true,ceiling:-12)
            precondition(TransferPlot.output(-70,d,true) == -84)
            precondition(TransferPlot.output(-10,d,true) == -15 && TransferPlot.output(0,d,true) == -12)
            d.compressor = false
            precondition(TransferPlot.output(-70,d,false) == -70)
            let test = ArenaController()
            var state = MatrixSettings()
            state.migrateTabs()
            for bus in MixBus.allCases { state.addChannel("music",on:bus) }
            test.settings = state
            test.removeChannel("music",on:.chat)
            precondition(!test.settings.includes("music",.chat) && test.settings.includes("music",.stream) && test.settings.includes("music",.headphone))
            print("PASS panel EQ limits, dynamics, VST reordering and per-bus removal")
        }
        let model = ArenaController()
        model.settings = MatrixSettings()
        model.settings.globalKeys = false
        model.settings.padOptions = [0:PadOptions(key:2)]
        let old = model.shortcut(0)!
        precondition(old.label == "⌘⌥2")
        model.assignShortcut(5,old)
        precondition(!model.hotkeyError.isEmpty && model.shortcut(5) == nil)
        let key = MixerShortcut(code:10,flags:123,label:"Test")
        model.assignShortcut(5,key)
        model.settings.bypassAll = true
        let saved = try JSONDecoder().decode(MatrixSettings.self,from:JSONEncoder().encode(model.settings))
        precondition(saved.shortcuts?[5]?.matches(key) == true && saved.shortcuts?[0]?.matches(old) == true && saved.bypassAll == true)
        model.assignShortcut(5,nil)
        precondition(model.shortcut(5) == nil)
        func event(_ type:NSEvent.EventType,_ code:UInt16 = 0) -> NSEvent {
            NSEvent.keyEvent(with:type,location:.zero,modifierFlags:[.option,.command],timestamp:0,windowNumber:0,context:nil,characters:"a",charactersIgnoringModifiers:"a",isARepeat:false,keyCode:code)!
        }
        model.recordShortcut(5)
        _ = model.localKey(event(.keyDown))
        precondition(model.shortcut(5)?.code == 0 && model.recordingKey == nil)
        _ = model.localKey(event(.keyDown))
        precondition(model.settings.master(.stream).muted && !model.settings.master(.chat).muted)
        _ = model.localKey(event(.keyUp))
        _ = model.localKey(event(.keyDown))
        precondition(!model.settings.master(.stream).muted)
        _ = model.localKey(event(.keyUp))
        model.recordShortcut(6)
        _ = model.localKey(event(.keyDown,53))
        precondition(model.recordingKey == nil && model.shortcut(6) == nil)
        print("PASS local shortcut capture, mix isolation, key release, cancel")
        model.running = true
        let beforeKnob = MixBus.allCases.map { model.settings.master($0) }
        let hid = G3HID()
        hid.onEvent = { model.handle($0) }
        func packet(_ bytes:[UInt8]) {
            var frame = bytes
            let sum = -frame.reduce(0) { $0 + Int($1) }
            frame += [UInt8(truncatingIfNeeded:sum),UInt8(truncatingIfNeeded:sum >> 8)]
            frame.withUnsafeBufferPointer { hid.handle($0.baseAddress!,$0.count) }
        }
        packet([0xc4,15,0,0,3,0x3a,0x20,98,0,0x39,0x20,98,0])
        packet([0xc4,11,0,0,3,0x39,0x20,10,0])
        packet([0xc4,15,0,0,3,0x3a,0x20,0,0,0x39,0x20,0,0])
        precondition(MixBus.allCases.map { model.settings.master($0) } == beforeKnob)
        let savedMix = model.settings
        var testMix = MatrixSettings()
        testMix.slots = ["mic","pc2","soundpad","mix.Game"]
        testMix.migrateTabs()
        model.settings = testMix
        for _ in 0..<10 {
            for level:UInt8 in [0,25,100,75,0] {
                for i in 0..<4 {
                    let a = UInt8(0x2e+3*i)
                    packet([0xc4,15,0,0,3,a,0x20,level,0,a-1,0x20,level,0])
                    precondition(model.physical[i] == Int(level))
                    let key = model.settings.source(for:model.slots[i])
                    precondition(model.settings.route(key,model.bus).level == Float(level)/100)
                }
            }
        }
        print("PASS F1-F4 rapid interleaved HID packets, physical and mix endpoints")
        model.settings = savedMix
        model.settings.migrateTabs()
        model.physical = [15,22,nil,nil]
        model.applyPositions()
        precondition(model.settings.route("mic",.headphone).level == 0.15)
        print("PASS knobs leave mixer levels unchanged, physical sync")
        let outputBeforeShutdown = VirtualChannels.output()
        model.shutdown()
        precondition(VirtualChannels.output() == outputBeforeShutdown)
        print("PASS idle controller shutdown preserves current output")
        print("PASS legacy shortcuts, conflict, profile persistence, removal, VST bypass setting")
    }
}
