import SwiftUI
import ServiceManagement
import Carbon.HIToolbox
import AppKit
import CoreAudio
import AVFoundation

extension MixerShortcut {
    init?(_ event:NSEvent) {
        var flags: UInt32 = 0
        var label = ""
        for (flag,mask,symbol) in [(NSEvent.ModifierFlags.control,controlKey,"⌃"),(.option,optionKey,"⌥"),(.shift,shiftKey,"⇧"),(.command,cmdKey,"⌘")] where event.modifierFlags.contains(flag) {
            flags |= UInt32(mask)
            label += symbol
        }
        guard flags & UInt32(controlKey|optionKey|cmdKey) != 0 else { return nil }
        let special: [UInt16:String] = [36:"↩",49:g3Text("Пробел","Space"),48:"⇥",51:"⌫",123:"←",124:"→",125:"↓",126:"↑"]
        let name = special[event.keyCode] ?? event.charactersIgnoringModifiers?.uppercased() ?? ""
        guard !name.isEmpty else { return nil }
        self.init(code:UInt32(event.keyCode),flags:flags,label:label+name)
    }
}

// Main-thread snapshots. The engine never touches views or layers.
private final class PeakLevels {
    let views = NSHashTable<MeterSurface>.weakObjects()
    private(set) var values = [String:Float]()
    private(set) var spectrum = [Float]()

    func update(_ next:[String:Float], spectrum bins:[Float]) {
        guard values != next || spectrum != bins else { return }
        values = next
        spectrum = bins
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for view in views.allObjects { view.paint() }
        CATransaction.commit()
    }
}

private struct LevelMeter: NSViewRepresentable {
    enum Kind { case strip, bus, input, router, spectrum }
    let levels: PeakLevels
    let kind: Kind
    let key: String
    var scale: Float = 1
    var color: Color = .green

    func makeNSView(context: Context) -> MeterSurface { MeterSurface(frame:.zero) }
    func updateNSView(_ view:MeterSurface,context:Context) { view.configure(self) }
    static func dismantleNSView(_ view:MeterSurface,coordinator:()) { view.detach() }
}

private final class MeterSurface: NSView {
    private var config: LevelMeter?
    private var bars = [CALayer]()
    private let number = CATextLayer()
    private let curve = CAShapeLayer()
    private var tint = NSColor.systemGreen.cgColor
    private var last = [Float]()
    private var label = ""
    override var isFlipped: Bool { true }
    override func hitTest(_ point:NSPoint) -> NSView? { nil }

    func detach() {
        config?.levels.views.remove(self)
        config = nil
    }
    func configure(_ next:LevelMeter) {
        if config?.levels !== next.levels {
            detach()
            next.levels.views.add(self)
        }
        let rebuild = config?.kind != next.kind
        config = next
        tint = NSColor(next.color).cgColor
        if rebuild {
            wantsLayer = true
            bars.forEach { $0.removeFromSuperlayer() }
            number.removeFromSuperlayer()
            curve.removeFromSuperlayer()
            let count = next.kind == .spectrum ? 10 : next.kind == .strip || next.kind == .bus ? 2 : 1
            bars = (0..<count).map { _ in
                let bar = CALayer()
                layer?.addSublayer(bar)
                return bar
            }
            if next.kind == .strip {
                number.font = NSFont.monospacedDigitSystemFont(ofSize:9,weight:.regular)
                number.fontSize = 9
                number.alignmentMode = .right
                number.foregroundColor = NSColor.white.cgColor
                layer?.addSublayer(number)
            } else if next.kind == .spectrum {
                curve.strokeColor = NSColor.systemYellow.cgColor
                curve.fillColor = nil
                curve.lineWidth = 1.6
                layer?.addSublayer(curve)
            }
        }
        last = []
        needsLayout = true
    }
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }
    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        number.contentsScale = window?.backingScaleFactor ?? 2
        number.frame = CGRect(x:0,y:0,width:bounds.width,height:13)
        curve.frame = bounds
        last = []
        paint()
        CATransaction.commit()
    }
    func paint() {
        guard let c = config, bounds.width > 0, bounds.height > 0 else { return }
        let values = c.levels.values
        let w = bounds.width, h = bounds.height
        if c.kind == .spectrum {
            let bins = c.levels.spectrum
            let path = CGMutablePath()
            let dx = w/10
            for (i,bar) in bars.enumerated() {
                let v = bins.indices.contains(i) ? bins[i] : 0
                let height = h * CGFloat(min(1,max(0,1+log10(max(v,0.001))/3)))
                let x = dx*(CGFloat(i)+0.5)
                let point = CGPoint(x:x,y:h-height)
                if i == 0 { path.move(to:point) } else { path.addLine(to:point) }
                bar.frame = CGRect(x:x-dx*0.36,y:h-height,width:dx*0.72,height:height)
                bar.cornerRadius = 3
                bar.backgroundColor = NSColor.systemPurple.withAlphaComponent(0.55).cgColor
            }
            curve.path = path
            return
        }
        let base = values[c.key] ?? 0
        var peak:Float = 0
        for (i,bar) in bars.enumerated() {
            let raw:Float
            switch c.kind {
            case .strip: raw = (values[c.key+(i == 0 ? "·L":"·R")] ?? base)*c.scale
            case .bus: raw = values[c.key+(i == 0 ? "L":"R")] ?? 0
            default: raw = base
            }
            let v = raw.isFinite ? max(0,raw) : 0
            peak = max(peak,v)
            if last.indices.contains(i) {
                if last[i] == v { continue }
                last[i] = v
            } else { last.append(v) }
            let fraction:CGFloat
            switch c.kind {
            case .input: fraction = CGFloat(min(1,v).squareRoot())
            case .router: fraction = CGFloat(min(1,v))
            default: fraction = CGFloat(min(1,max(0,1+log10(max(0.001,v))/3)))
            }
            let clip:Bool, warn:Bool
            switch c.kind {
            case .strip: clip = v >= 1; warn = v > 0.7
            case .bus: clip = v >= 1; warn = v >= 0.5011872
            case .input: clip = v > 0.95; warn = v > 0.65
            default: clip = false; warn = false
            }
            bar.backgroundColor = clip ? NSColor.systemRed.cgColor : warn ? NSColor.systemYellow.cgColor : tint
            bar.cornerRadius = 2
            if c.kind == .strip {
                let height = max(0,h-13)*fraction
                bar.frame = CGRect(x:w-10+CGFloat(i)*6,y:h-height,width:4,height:height)
            } else {
                bar.frame = CGRect(x:0,y:CGFloat(i)*6,width:w*fraction,height:c.kind == .bus ? 4 : h)
            }
        }
        if c.kind == .strip {
            let next = peak < 0.001 ? "−∞" : String(format:"%.0f",20*log10(peak))
            if next != label { label = next; number.string = next }
        }
    }
}

// Track the mixer window itself. The menu extra may remain visible independently.
private struct MixerWindowProbe: NSViewRepresentable {
    let model: ArenaController
    final class Probe: NSView {
        weak var model: ArenaController?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            model?.mixerWindow = window
        }
    }
    func makeNSView(context: Context) -> Probe {
        let view = Probe()
        view.model = model
        return view
    }
    func updateNSView(_ view: Probe, context: Context) {}
}

final class ArenaController: ObservableObject {
    fileprivate weak var mixerWindow: NSWindow?
    private var spectrumKey: String?
    private var lastMeterVisibility = true
    private var nextBackgroundCheck = 0.0
    private func metersVisible() -> Bool {
        guard let w = mixerWindow, !NSApp.isHidden, w.isVisible, !w.isMiniaturized else { return false }
        return w.occlusionState.contains(.visible) || w.attachedSheet?.occlusionState.contains(.visible) == true
    }
    let updates = ReleaseCheck()
    @Published var warnings:[String] = []
    @Published var notice = ""
    private var lightingCycle = 0
    private var noticeToken = 0
    private func notify(_ text:String) {
        noticeToken += 1
        let token = noticeToken
        notice = text
        DispatchQueue.main.asyncAfter(deadline:.now()+4) { [weak self] in
            if self?.noticeToken == token { self?.notice = "" }
        }
    }
    func focusSpectrum(_ key:String?) {
        spectrumKey = key
        let selected = lastMeterVisibility ? key : nil
        queue.async { self.engine.analyze(selected) }
    }
    func restoreCheckpoint() {
        guard !running, !busy, !awaitingDevice, importing.isEmpty else { return }
        let url = MatrixSettings.profileURL(settings.profile ?? 0)
        guard var prior = MatrixSettings.readSnapshot(MatrixSettings.previous(url)) else {
            notify(g3Text("Резервная копия пока не создана","No backup available yet")); return
        }
        prior.migrateTabs(); prior.pc2OutputSource = nil
        settings = prior; bindKeys(); commit()
        notify(g3Text("Профиль восстановлен","Profile restored"))
    }
    @Published var profileNote = ""
    func exchangeProfile(url:URL, importingFile:Bool, plugins:[String]) {
        guard !running, !busy, !awaitingDevice, importing.isEmpty else { return }
        busy = true
        exchangingProfile = true
        profileNote = ""
        let original = settings
        libraryQueue.async {
            let result = Result { () throws -> MatrixSettings? in
                let backup = try ProfileArchive.pack(original,root:g3ConfigDir)
                if !importingFile {
                    try backup.write(to:url,options:.atomic)
                    return nil
                }
                let meta = try url.resourceValues(forKeys:[.fileSizeKey,.isRegularFileKey])
                guard meta.isRegularFile == true, let size = meta.fileSize, size <= ProfileArchive.limit else {
                    throw MatrixError.message("Invalid profile or file exceeds 192 MiB")
                }
                let dir = g3ConfigDir.appendingPathComponent("ProfileBackups")
                try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
                try backup.write(to:dir.appendingPathComponent(UUID().uuidString+".g3profile"),options:.atomic)
                return try ProfileArchive.unpack(Data(contentsOf:url),into:original.profile ?? 0,installed:plugins,root:g3ConfigDir)
            }
            DispatchQueue.main.async {
                self.busy = false
                self.exchangingProfile = false
                switch result {
                case let .success(next):
                    if let next {
                        self.settings = next
                        self.recordingKey = nil
                        self.bindKeys()
                        self.commit()
                        self.lastAppScan = -10
                        self.refresh()
                        self.profileNote = g3Text("Профиль загружен. Копия сохранена в ~/.config/g3d/ProfileBackups","Profile loaded. Backup in ~/.config/g3d/ProfileBackups")
                    } else { self.profileNote = g3Text("Профиль сохранён","Profile saved") }
                case let .failure(error): self.profileNote = String(describing:error)
                }
            }
        }
    }
    @Published var settings = MatrixSettings.load()
    var bus: MixBus { settings.monitorBus }
    @Published var running = false {
        didSet {
            if !running && oldValue {
                peaks = [:]
                aiOverloaded = false
                pluginStatus = ""
            }
        }
    }
    @Published var status = g3Text("Микшер остановлен","Mixer stopped")
    fileprivate let peakLevels = PeakLevels()
    var peaks: [String:Float] {
        get { peakLevels.values }
        set { peakLevels.update(newValue,spectrum:[]) }
    }
    var slots: [String] { settings.layout(bus) }
    fileprivate(set) var icons: [String:NSImage] = [:]
    private func cacheIcon(_ id: String, path: String? = nil) {
        guard icons[id] == nil, let file = path ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier:id)?.path else { return }
        let icon = NSWorkspace.shared.icon(forFile:file)
        icon.size = NSSize(width:18,height:18)
        icons[id] = icon
    }
    @Published var available: [PickerApp] = []
    @Published var endpoints = ""
    @Published var routerInstalled = false
    @Published var aiReady = false
    @Published var hostActive = false
    @Published var busy = false
    private let queue = DispatchQueue(label: "g3.matrix.control", qos: .userInitiated)
    private let engine = MatrixEngine()
    private let channelsSession = VirtualChannelSession()
    private var publishingChannels = false
    private func enableChannels() {
        #if !STUDIO_PREVIEW
        guard !publishingChannels else { return }
        publishingChannels = true
        queue.async {
            defer { DispatchQueue.main.async { self.publishingChannels = false } }
            do { try self.channelsSession.activate() }
            catch { DispatchQueue.main.async { self.displayWarning = String(describing:error) } }
        }
        #endif
    }
    private let hid = G3HID()
    private var positionTimer: Timer?
    private var saveTimer: Timer?
    private var timer: Timer?
    private var displayTimer: DispatchSourceTimer?
    private var desiredDisplay: [(UInt16, UInt16)] = []
    @Published var pluginStatus = ""
    @Published var displayWarning = ""
    @Published var capturing = false
    @Published var rules = UserDefaults.standard.dictionary(forKey:"g3.rules") as? [String:Int] ?? [:] {
        didSet { UserDefaults.standard.set(rules,forKey:"g3.rules") }
    }
    private var reactive = false
    private var energy:Double = 0
    func toggleStems() {
        if capturing {
            queue.async { self.engine.stopStems() }
            capturing = false
            return
        }
        let picker = NSOpenPanel()
        picker.canChooseFiles = false; picker.canChooseDirectories = true
        picker.prompt = g3Text("Записать все входы, включая заглушённые","Record all inputs including muted")
        guard picker.runModal() == .OK, let url = picker.url, running, !busy else { return }
        capturing = true
        queue.async {
            do { try self.engine.startStems(url) }
            catch { DispatchQueue.main.async { self.capturing = false; self.displayWarning = String(describing:error) } }
        }
    }
    private var brightness: Int?
    private var breathing = false
    private var padDisplay: [(UInt16,UInt16)] = []
    @Published var padActivity = 0
    @Published var padProgress = [Double](repeating:0,count:4)
    @Published var padMessage = ""
    @Published var importing = Set<Int>()
    private let libraryQueue = DispatchQueue(label:"g3.pad.library",qos:.userInitiated)
    private var retries = 0
    private var meters: Timer?
    private var hotkeys: [EventHotKeyRef] = []
    private var eventHandler: EventHandlerRef?
    @Published var hotkeyError = ""
    @Published var takeSeconds = 0.0
    @Published var recordingTake = false
    @Published var playingTake = false
    @Published var takeError = ""
    func toggleTake() {
        let finish = recordingTake
        queue.async {
            if finish { self.engine.finishTake() } else { self.engine.beginTake() }
        }
    }
    func togglePreview() {
        let value = settings, stop = playingTake
        takeError = ""
        queue.async {
            if stop { self.engine.endAudition() }
            else { self.engine.audition(value) { message in DispatchQueue.main.async { self.takeError = message } } }
        }
    }
    func saveWAV() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.wav]
        panel.nameFieldStringValue = "G3-XLR.wav"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        takeError = ""
        libraryQueue.async {
            do { try self.engine.exportTake(url) }
            catch { DispatchQueue.main.async { self.takeError = String(describing:error) } }
        }
    }
    func discardTake() {
        queue.async { self.engine.discardTake() }
        takeSeconds = 0
    }
    func editor(_ id: UUID) { queue.async { self.engine.editor(id) } }
    func pad(_ i: Int) -> PadOptions { settings.padOptions?[i] ?? PadOptions() }
    func setPad(_ i: Int, _ change: (inout PadOptions)->Void) {
        var option = pad(i)
        let old = option.key
        change(&option)
        var options = settings.padOptions ?? [:]
        if option.key != 0 && (0..<4).contains(where: { $0 != i && pad($0).key == option.key }) {
            hotkeyError = g3Text("Сочетание уже назначено другому пэду","Another pad uses this shortcut")
            return
        }
        options[i] = option
        settings.padOptions = options
        if old != option.key { bindKeys() }
        commit(deferSave:true)
    }
    var reopenWindow: (() -> Void)?
    @Published var recordingKey: Int?
    private var keyMonitor: Any?
    private var down = Set<Int>()
    static var actions: [String] { ["P1","P2","P3","P4",g3Text("Остановить все звуки","Stop all sounds"),g3Text("Mute · Стрим","Mute · Stream"),g3Text("Mute · Чат","Mute · Chat"),g3Text("Mute · Наушники","Mute · Headphones"),g3Text("Стрим −5%","Stream −5%"),g3Text("Стрим +5%","Stream +5%"),g3Text("Чат −5%","Chat −5%"),g3Text("Чат +5%","Chat +5%"),g3Text("Наушники −5%","Headphones −5%"),g3Text("Наушники +5%","Headphones +5%"),g3Text("Показать или скрыть окно","Show or hide window"),g3Text("Обход VST3","Bypass VST3")] }
    func shortcut(_ i: Int) -> MixerShortcut? {
        if let keys = settings.shortcuts { return keys[i] }
        let digits = [18,19,20,21,23,22,26,28,25]
        guard i < 4, (1...9).contains(pad(i).key) else { return nil }
        return MixerShortcut(code:UInt32(digits[pad(i).key-1]),flags:UInt32(cmdKey|optionKey),label:"⌘⌥" + String(pad(i).key))
    }
    func assignShortcut(_ i:Int, _ key:MixerShortcut?) {
        var map = Dictionary(uniqueKeysWithValues:Self.actions.indices.compactMap { n in shortcut(n).map { (n,$0) } })
        if let key, map.contains(where:{ $0.key != i && $0.value.matches(key) }) {
            hotkeyError = g3Text("Сочетание уже занято в микшере","Shortcut already assigned")
            return
        }
        let old = settings.shortcuts
        map[i] = key
        settings.shortcuts = map
        recordingKey = nil
        bindKeys()
        if !hotkeyError.isEmpty && key != nil {
            let error = hotkeyError
            settings.shortcuts = old
            bindKeys()
            hotkeyError = error
            return
        }
        commit()
    }
    func toggleGlobal(_ on:Bool) {
        settings.globalKeys = on
        bindKeys()
        commit()
    }
    private func dispatchShortcut(_ i:Int, pressed:Bool) {
        if !pressed {
            down.remove(i)
            if i < 4 { queue.async { self.engine.releasePad(i) } }
            return
        }
        guard !busy, (!offerConnection || i == 14), !asleep, down.insert(i).inserted else { return }
        let buses: [MixBus] = [.stream,.chat,.headphone]
        switch i {
        case 0...3: play(i)
        case 4: stopPads()
        case 5...7: master(buses[i-5]) { $0.muted.toggle() }
        case 8...13: master(buses[(i-8)/2]) { $0.level = min(1,max(0,$0.level + (i.isMultiple(of:2) ? -0.05 : 0.05))) }
        case 14:
            if NSApp.isActive && NSApp.keyWindow != nil { NSApp.hide(nil) }
            else { reopenWindow?(); NSApp.unhide(nil); NSApp.activate(ignoringOtherApps:true); NSApp.windows.first(where:{$0.canBecomeMain})?.makeKeyAndOrderFront(nil) }
        case 15: settings.bypassAll = !(settings.bypassAll ?? false); commit()
        default: break
        }
    }
    func localKey(_ event:NSEvent) -> NSEvent? {
        let pressed = event.type == .keyDown
        if let i = recordingKey {
            guard pressed, !event.isARepeat else { return nil }
            if event.keyCode == 53 { recordingKey = nil; bindKeys(); return nil }
            guard let key = MixerShortcut(event) else { hotkeyError = g3Text("Нажми ⌘, ⌥ или ⌃ вместе с клавишей","Press ⌘, ⌥ or ⌃ with another key"); return nil }
            assignShortcut(i,key)
            return nil
        }
        guard settings.globalKeys == false else { return event }
        if !pressed, let i = down.first(where:{shortcut($0)?.code == UInt32(event.keyCode)}) {
            dispatchShortcut(i,pressed:false)
            return nil
        }
        guard pressed, let key = MixerShortcut(event), let i = Self.actions.indices.first(where:{shortcut($0)?.matches(key) == true}) else { return event }
        if !event.isARepeat { dispatchShortcut(i,pressed:true) }
        return nil
    }
    func recordShortcut(_ i:Int?) {
        recordingKey = i
        bindKeys()
    }
    private var wheelMonitor: Any?
    private var outsideWheel: Any?
    private var wheelTime = -1.0
    private func wheel(_ event:NSEvent) -> Bool {
        guard let id = settings.wheelBus, let bus = MixBus(rawValue:id), running, !busy, recordingKey == nil,
              event.modifierFlags.intersection([.command,.option,.control,.shift]) == .option,
              event.scrollingDeltaY != 0, event.momentumPhase.isEmpty else { return false }
        guard event.timestamp-wheelTime > 0.045 else { return true }
        wheelTime = event.timestamp
        let up = (event.scrollingDeltaY > 0) != event.isDirectionInvertedFromDevice
        master(bus) { $0.level = min(1,max(0,$0.level + (up ? 0.025 : -0.025))) }
        return true
    }
    private func bindKeys() {
        for i in Array(down) { dispatchShortcut(i,pressed:false) }
        hotkeys.forEach { UnregisterEventHotKey($0) }
        hotkeys.removeAll()
        hotkeyError = ""
        if keyMonitor == nil {
            wheelMonitor = NSEvent.addLocalMonitorForEvents(matching:.scrollWheel) { [weak self] event in
                self?.wheel(event) == true ? nil : event
            }
            outsideWheel = NSEvent.addGlobalMonitorForEvents(matching:.scrollWheel) { [weak self] event in
                if self?.settings.globalKeys != false { _ = self?.wheel(event) }
            }
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching:[.keyDown,.keyUp]) { [weak self] event in
                guard let self else { return event }
                return self.localKey(event)
            }
            observers.append(NotificationCenter.default.addObserver(forName:NSApplication.didResignActiveNotification,object:nil,queue:.main) { [weak self] _ in
                guard let self else { return }
                if self.recordingKey != nil { self.recordShortcut(nil) }
                if self.settings.globalKeys == false { for i in Array(self.down) { self.dispatchShortcut(i,pressed:false) } }
            })
        }
        guard settings.globalKeys != false, recordingKey == nil else { return }
        if eventHandler == nil {
            var types = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)), EventTypeSpec(eventClass: OSType(kEventClassKeyboard),eventKind: UInt32(kEventHotKeyReleased))]
            InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
                guard let event, let context else { return OSStatus(eventNotHandledErr) }
                var key = EventHotKeyID()
                guard GetEventParameter(event,EventParamName(kEventParamDirectObject),EventParamType(typeEventHotKeyID),nil,MemoryLayout<EventHotKeyID>.size,nil,&key) == noErr, key.signature == 0x47335044 else { return OSStatus(eventNotHandledErr) }
                let controller = Unmanaged<ArenaController>.fromOpaque(context).takeUnretainedValue()
                controller.dispatchShortcut(Int(key.id),pressed:GetEventKind(event) == UInt32(kEventHotKeyPressed))
                return noErr
            },2,&types,Unmanaged.passUnretained(self).toOpaque(),&eventHandler)
        }
        for i in Self.actions.indices {
            guard let key = shortcut(i) else { continue }
            var ref: EventHotKeyRef?
            if RegisterEventHotKey(key.code,key.flags,EventHotKeyID(signature:0x47335044,id:UInt32(i)),GetApplicationEventTarget(),0,&ref) == noErr, let ref { hotkeys.append(ref) }
            else { hotkeyError = g3Text("macOS не зарегистрировала ","macOS could not register ") + key.label }
        }
    }
    func switchProfile(_ index: Int) {
        guard !capturing, importing.isEmpty, !busy, !awaitingDevice, index != (settings.profile ?? 0) else { return }
        let existed = FileManager.default.fileExists(atPath: MatrixSettings.profileURL(index).path)
        settings.save()
        var next = existed ? MatrixSettings.load(index) : settings
        next.profile = index
        let restart = running
        running = false
        recordingKey = nil
        discardTake()
        settings = next
        profileNote = ""
        lastAppScan = -10
        bindKeys()
        select(.headphone)
        refresh()
        if restart {
            busy = true
            queue.async {
                let warning = self.stopConfigured()
                DispatchQueue.main.async {
                    self.busy = false; self.hostActive = false
                    if let warning { self.status = warning } else { self.start() }
                }
            }
        }
    }
    @Published var physical = [Int?](repeating:nil,count:4)
    @Published var firmware = ""
    @Published var deviceLights = [UInt16:Int]()
    @Published var hardwareMonitor: Bool? {
        didSet {
            let on = hardwareMonitor == true
            queue.async { self.engine.directMonitoring(on) }
        }
    }
    private var noiseButton = G3NoiseButton()
    private func advanceNoise() {
        guard hostActive, running, !busy, !updatingControl,
              let next = noiseButton.next(from:hardwareNoise) else { return }
        setControl(0x205e,next)
    }
    @Published var hardwareNoise: Int?
    @Published var updatingControl = false
    @Published var controlMessage = ""
    private var pendingControl: (UInt16,Int)?
    private var controlCycle = 0
    func setControl(_ address:UInt16,_ value:Int) {
        guard connected, hostActive, running, !updatingControl, !busy,
              (address == 0x2058 && (0...1).contains(value)) || (address == 0x205e && (0...2).contains(value)) else { return }
        updatingControl = true
        controlMessage = g3Text("Ожидаю ответ G3…","Waiting for G3…")
        controlCycle += 1
        let token = controlCycle
        queue.async {
            do {
                guard let host = self.host else { throw MatrixError.message(g3Text("G3 отключена","G3 disconnected")) }
                try host.control(address,UInt16(value))
                DispatchQueue.main.async {
                    guard self.controlCycle == token else { return }
                    self.pendingControl = (address,value)
                    self.hid.refreshControl(address)
                    DispatchQueue.main.asyncAfter(deadline:.now()+0.55) {
                        guard self.controlCycle == token, self.pendingControl != nil else { return }
                        self.pendingControl = nil
                        self.updatingControl = false
                        self.controlMessage = g3Text("Команда принята, но G3 не вернула состояние.","Command accepted but G3 did not report its state.")
                        if address == 0x2058 { self.hardwareMonitor = nil } else { self.hardwareNoise = nil }
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    guard self.controlCycle == token else { return }
                    self.updatingControl = false
                    self.controlMessage = String(describing:error)
                }
            }
        }
    }
    @Published var connected = false
    @Published private(set) var offerConnection = false

    func dismissConnection() { offerConnection = false }

    func acceptConnection() {
        guard offerConnection, hid.isConnected, !asleep, !busy else { return }
        start()
    }
    @Published var awaitingDevice = false
    private var asleep = false
    private var recoveryID = 0
    private var wantsMixer = false
    @Published var deviceNames = Set<String>()
    @Published var aiOverloaded = false
    private var readingMeters = false
    private var checkingAudio = false
    @Published private(set) var exchangingProfile = false
    private var lastAppScan = -10.0
    private var lastRecovery = -100.0
    private var levelSession = 0
    private func prepareLevels(attempt:Int = 0) {
        let token = levelSession
        queue.async {
            guard !G3ConnectionLevels.apply() else { return }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.4) {
                guard self.levelSession == token, self.connected, !self.asleep else { return }
                if attempt < 9 { self.prepareLevels(attempt:attempt+1) }
                else { self.displayWarning = g3Text("Не удалось выставить 0 дБ на входе и выходе G3","Could not set G3 input and output to 0 dB") }
            }
        }
    }
    private func readHardware() {
        physical = Array(repeating:nil,count:4)
        firmware = ""
        deviceLights.removeAll()
        hardwareMonitor = nil
        hardwareNoise = nil
        noiseButton = G3NoiseButton()
        controlCycle += 1; pendingControl = nil; updatingControl = false; controlMessage = ""
        let detected = !connected && hid.isConnected
        if connected != hid.isConnected {
            notify(hid.isConnected ? g3Text("G3 обнаружена","G3 detected") : g3Text("G3 отключена","G3 disconnected"))
        }
        connected = hid.isConnected
        if !connected { levelSession += 1 }
        #if !STUDIO_PREVIEW
        if detected && !asleep { prepareLevels() }
        #endif
        if !connected {
            offerConnection = false
        } else if detected && !asleep && !running && !wantsMixer && !awaitingDevice {
            offerConnection = true
        }
        lightingCycle += 1
        if connected && !asleep {
            hid.requestVersion(); hid.requestState()
            let generation = lightingCycle
            DispatchQueue.main.asyncAfter(deadline:.now()+1.9) { [weak self] in
                guard let self, self.lightingCycle == generation, self.connected, !self.asleep,
                      !self.running, !self.busy, UserDefaults.standard.bool(forKey:"g3.syncLights"),
                      !self.deviceLights.isEmpty else { return }
                self.settings.importLighting(self.deviceLights)
                self.commit()
            }
        }
    }
    private func suspendMixer() {
        recoveryID += 1
        readHardware()
        guard wantsMixer else {
            queue.async { self.channelsSession.end() }
            return
        }
        awaitingDevice = true
        running = false
        busy = true
        queue.async {
            let warning = self.stopConfigured()
            self.channelsSession.end()
            DispatchQueue.main.async {
                self.running = false; self.busy = false; self.hostActive = false
                self.status = warning ?? g3Text("Ожидаю подключения G3…","Waiting for G3…")
            }
        }
    }
    private func readyForAudio(_ names:Set<String>) -> Bool {
        guard settings.canResume(connected:hid.isConnected,devices:names) else { return false }
        let installed = VirtualChannels.installed()
        return ["G3 Chat","G3 Stream"].allSatisfy {
            !installed.contains($0.replacingOccurrences(of:" ",with:"")+"_UID") || names.contains($0)
        }
    }
    private func wakeNow() {
        guard !asleep else { return }
        readHardware()
        if connected { enableChannels() }
        guard wantsMixer, awaitingDevice else { return }
        recoveryID += 1
        let cycle = recoveryID
        retries = 0
        func retry() {
            guard self.recoveryID == cycle, !self.asleep, self.wantsMixer, !self.running else { return }
            self.retries += 1
            let names = Set(matrixDevices().compactMap(g3deviceName))
            if self.awaitingDevice && !self.busy && self.readyForAudio(names) {
                self.start(recovering:true)
            }
            if self.retries < 30 {
                DispatchQueue.main.asyncAfter(deadline:.now()+1) { retry() }
            } else if !self.busy {
                self.status = g3Text("G3 не готова. Ожидаю повторного подключения.","G3 is not ready. Waiting for reconnection.")
            }
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+0.85) { retry() }
    }
    private func audioFailure(_ reason: String, cycle: Int) {
        guard cycle == recoveryID, running, !busy else { return }
        running = false
        hostActive = false
        status = reason
        guard wantsMixer, !asleep else { return }
        awaitingDevice = true
        wakeNow()
    }
    func cancelRecovery() {
        recoveryID += 1
        wantsMixer = false
        awaitingDevice = false
        status = g3Text("Автозапуск отменён","Automatic reconnect cancelled")
    }
    private func refreshDisplay() {
        let state = settings.displayState(bus)
        let brightness = settings.brightness, breathing = settings.breathing == true, reactive = settings.reactive == true
        let pads = settings.padLights(playing:0)
        queue.async { self.padDisplay = pads; self.desiredDisplay = state; self.brightness = brightness; self.breathing = breathing; self.reactive = reactive }
    }
    private var heartbeatTimer: DispatchSourceTimer?
    private var heartbeatCallbacks = 0
    private var observers: [NSObjectProtocol] = []
    private var started = false
    private var lastCallbacks = 0
    private var stalls = 0
    private var fingerprint = ""
    private var host: G3HostClient?
    private var backendHostEnabled = false
    private func audioFingerprint(_ value: MatrixSettings) -> String {
        let endpoints = matrixDevices().compactMap { device -> String? in
            guard let name = g3deviceName(device), (["G3","G3 PC-2","G3 Chat","G3 Stream"].contains(name) || (value.useRouter == true && name == "G3 Router")) else { return nil }
            return name + String(device)
        }.sorted().joined(separator:",") + "|"
        if value.useRouter == true { return endpoints + "router" }
        if #available(macOS 26, *) { return endpoints + value.applications.joined(separator:"|") }
        return endpoints + value.applications.map { name in
            let ids = g3findApp(name).map { g3processObjects(forApp: $0).filter(g3processIsRunningOutput).sorted() } ?? []
            return "\(name):\(ids)"
        }.joined(separator: "|")
    }
    private func stopConfigured() -> String? {
        engine.allowMonitorOutput(false)
        var warning: String?
        if let host {
            if breathing || reactive, let brightness { try? host.syncNext([(0x2023,UInt16(clamping:brightness))]) }
            do { try host.restore() } catch { warning = g3Text("Возврат direct path не подтверждён: \(error)","Direct monitoring restore unconfirmed · \(error)") }
        }
        host = nil; backendHostEnabled = false
        engine.stop()
        DispatchQueue.main.async { self.capturing = false; self.recordingTake = false; self.playingTake = false }
        return warning
    }
    private var lastRouterRepair = -Double.infinity
    private func startConfigured(_ value: MatrixSettings) throws {
        if let warning = stopConfigured() { throw MatrixError.message(warning) }
        do {
            let canRepair = ProcessInfo.processInfo.systemUptime-lastRouterRepair > 30
            try MatrixEngine.startWithRouterRecovery(start:{
                try engine.start(value,monitor:true)
            },repair:{
                guard canRepair else { return false }
                lastRouterRepair = ProcessInfo.processInfo.systemUptime
                engine.stop()
                return VirtualChannels.recoverRouter()
            })
            if value.ai == true { try engine.configureAI(true, library: aiLibrary, model: aiModel) }
            let deadline = ProcessInfo.processInfo.systemUptime + 3
            var healthy = false
            while ProcessInfo.processInfo.systemUptime < deadline {
                let stats = engine.stats()
                if stats.0 >= 3 && stats.1 == 0 { healthy = true; break }
                Thread.sleep(forTimeInterval: 0.02)
            }
            guard healthy else { throw MatrixError.message(g3Text("Нет стабильных PCM callbacks; direct path не переключён","Unstable PCM stream. Direct monitoring unchanged.")) }
            let client = try G3HostClient()
            host = client
            try client.enter()
            if value.useRouter == true && value.automaticOutput == true { try client.routeDefault() }
            engine.allowMonitorOutput(true)
            backendHostEnabled = true
            heartbeatCallbacks = 0
        } catch { _ = stopConfigured(); throw error }
    }

    func rescanHardware() {
        guard !busy, !asleep else { return }
        refresh()
        readHardware()
    }
    func applyPositions() {
        guard !busy, !awaitingDevice else { return }
        let targets = slots
        for (i,v) in physical.enumerated() {
            guard let v, !targets[i].isEmpty else { continue }
            settings.editRoute(settings.source(for:targets[i]),bus) { $0.level = Float(v)/100 }
        }
        commit()
    }
    func setup() {
        guard !started else { return }; started = true
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName:NSWorkspace.didLaunchApplicationNotification,object:nil,queue:.main) { [weak self] note in
            guard let self, !self.capturing, !self.recordingTake, !self.asleep,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  let id = app.bundleIdentifier, let profile = self.rules[id], (0...2).contains(profile) else { return }
            self.switchProfile(profile)
        })
        #if !STUDIO_PREVIEW
        let defaults = UserDefaults.standard
        if defaults.bool(forKey:"g3.wasActive") {
            defaults.removeObject(forKey:"g3.wasActive")
            settings.pc2OutputSource = nil
            status = g3Text("Прошлый сеанс прерван. Проверь выходы и подключись снова.","Session interrupted. Check outputs before reconnecting.")
        }
        #endif
        #if !STUDIO_PREVIEW
        // Explicit one-shot relaunch after replacing a running app. Normal launches still ask.
        if CommandLine.arguments.contains("--resume-mixer") {
            wantsMixer = true
            awaitingDevice = true
        }
        #endif
        updates.check(automatic:true)
        refresh()
        hid.onEvent = { [weak self] event in self?.handle(event) }
        hid.onVersion = { [weak self] value in self?.firmware = value }
        hid.onRead = { [weak self] address,value in
            guard let self else { return }
            guard !self.asleep else { return }
            if let i = G3HID.positions.firstIndex(of:address) {
                // Seed the baseline on connection. Later changes recover missed USB gestures.
                if self.physical[i] == nil || self.awaitingDevice {
                    self.physical[i] = value
                    if self.running && self.settings.followPhysical == true && !self.awaitingDevice && !self.busy && !self.slots[i].isEmpty {
                        let source = self.settings.source(for:self.slots[i])
                        self.settings.editRoute(source,self.bus) { $0.level = Float(value)/100 }
                        self.commit(deferSave:true)
                    }
                } else if self.physical[i] != value {
                    self.handle(.fader(index:i+1,value:value))
                }
            } else {
                if G3HID.lighting.contains(address) { self.deviceLights[address] = value }
                if address == 0x2058 { self.hardwareMonitor = value == 1 }
                if address == 0x205e { self.hardwareNoise = value }
                if let (expected,wanted) = self.pendingControl, expected == address {
                    self.updatingControl = false
                    self.pendingControl = nil
                    self.controlMessage = value == wanted ? "" : g3Text("G3 вернула другое значение. Показано состояние устройства.","G3 reported a different value. Showing device state.")
                }
                if address == 0x205e || address == 0x2058 { self.advanceNoise() }
            }
        }
        hid.onConnect = { [weak self] in self?.wakeNow() }
        hid.onDisconnect = { [weak self] in self?.suspendMixer() }
        hid.start()
        DispatchQueue.main.asyncAfter(deadline:.now()+0.5) { [weak self] in
            guard let self, !self.hid.isConnected else { return }
            self.queue.async { self.channelsSession.end() }
        }
        let poll = Timer(timeInterval:0.04, repeats:true) { [weak self] _ in
            guard let self, !self.asleep, self.connected else { return }
            self.hid.pollPosition()
        }
        positionTimer = poll
        RunLoop.main.add(poll, forMode:.common)
        bindKeys()
        let meter = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self, self.running, !self.readingMeters else { return }
            let visible = self.metersVisible()
            if visible != self.lastMeterVisibility {
                self.lastMeterVisibility = visible
                self.focusSpectrum(self.spectrumKey)
                self.nextBackgroundCheck = 0
            }
            // Keep reactive LEDs responsive. Recording and playback still need
            // completion checks when the main window is closed.
            let now = ProcessInfo.processInfo.systemUptime
            if !visible && self.settings.reactive != true {
                guard now >= self.nextBackgroundCheck else { return }
                self.nextBackgroundCheck = now + 0.25
            }
            let showSpectrum = visible && self.spectrumKey != nil
            self.readingMeters = true
            self.queue.async {
                let peaks = self.engine.stats().2
                let spectrum = showSpectrum ? self.engine.spectrum() : []
                self.energy = max(self.energy*0.86,min(1,Double(peaks["busHeadphone"] ?? 0).squareRoot()*1.7))
                if self.engine.stemError {
                    DispatchQueue.main.async {
                        if self.capturing { self.toggleStems(); self.displayWarning = g3Text("Ошибка записи WAV","WAV write error") }
                    }
                }
                let active = visible ? self.engine.playingPads() : 0
                let progress = visible ? self.engine.padProgress() : []
                let take = self.engine.takeStatus()
                DispatchQueue.main.async {
                    self.readingMeters = false
                    guard self.running else { return }
                    if self.recordingTake != take.recording { self.recordingTake = take.recording }
                    if self.playingTake != take.playing {
                        self.playingTake = take.playing
                        if !take.playing { self.queue.async { if !self.engine.takeStatus().playing { self.engine.endAudition() } } }
                    }
                    guard visible else { return }
                    self.peakLevels.update(peaks,spectrum:spectrum)
                    if self.takeSeconds != take.seconds { self.takeSeconds = take.seconds }
                    if self.padProgress != progress { self.padProgress = progress }
                    if self.padActivity != active { self.padActivity = active }
                }
            }
        }
        meters = meter
        RunLoop.main.add(meter, forMode: .common)
        let heartbeat = DispatchSource.makeTimerSource(queue: queue)
        heartbeat.schedule(deadline: .now() + 0.5, repeating: 0.5)
        heartbeat.setEventHandler { [weak self] in
            guard let self, self.backendHostEnabled else { return }
            let health = self.engine.renderHealth()
            guard health.0 > self.heartbeatCallbacks, health.1 == 0 else { return }
            self.heartbeatCallbacks = health.0
            do { try self.host?.heartbeat() }
            catch {
                let warning = self.stopConfigured()
                DispatchQueue.main.async {
                    guard self.running && !self.busy else { return }
                    self.audioFailure(warning ?? String(describing:error),cycle:self.recoveryID)
                }
            }
        }
        heartbeat.resume(); heartbeatTimer = heartbeat
        refreshDisplay()
        let display = DispatchSource.makeTimerSource(queue: queue)
        display.schedule(deadline: .now() + 0.1, repeating: 0.06)
        display.setEventHandler { [weak self] in
            guard let self, self.backendHostEnabled else { return }
            let playing = self.engine.playingPads()
            var state = self.padDisplay
            if state.isEmpty {
                // Leaving LED sync while playing must not leave the playing light latched.
                state = MatrixSettings.padLEDs.compactMap { address in
                    self.host?.isLitPad(address) == true ? (address, UInt16(1)) : nil
                }
            } else {
                for i in state.indices where playing & (1 << i) != 0 { state[i].1 = 2 }
            }
            state += self.desiredDisplay
            if let level = self.brightness {
                let t = ProcessInfo.processInfo.systemUptime
                let scale = self.reactive ? 0.1 + 0.9*self.energy : self.breathing ? 0.62 + 0.38 * sin(t*1.57) : 1
                state.append((0x2023, UInt16(Double(min(100,max(0,level)))*scale)))
            }
            do { try self.host?.syncNext(state) }
            catch { DispatchQueue.main.async { self.displayWarning = String(describing: error) } }
        }
        display.resume(); displayTimer = display
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.refresh()
            if self.connected && !self.busy && !self.asleep && !self.readyForAudio(self.deviceNames) &&
               self.deviceNames.contains("G3") && self.deviceNames.contains("G3 PC-2") {
                self.enableChannels()
            }
            if self.awaitingDevice && self.retries >= 30 && !self.busy && !self.asleep &&
                self.readyForAudio(self.deviceNames) {
                if self.wantsMixer && ProcessInfo.processInfo.systemUptime-self.lastRecovery >= 5 {
                    self.lastRecovery = ProcessInfo.processInfo.systemUptime
                    self.start(recovering:true)
                }
            }
            guard !self.checkingAudio, self.running, !self.asleep, !self.busy else { return }
            self.checkingAudio = true
            let cycle = self.recoveryID
            let current = self.settings
            self.queue.async {
                defer { DispatchQueue.main.async { self.checkingAudio = false } }
                guard self.backendHostEnabled else { return }
                let signature = self.audioFingerprint(current)
                if signature != self.fingerprint || !self.engine.refreshTapClients() {
                    do {
                        try self.startConfigured(current)
                        self.fingerprint = signature
                        self.lastCallbacks = 0
                        self.stalls = 0
                    } catch {
                        _ = self.stopConfigured()
                        DispatchQueue.main.async { self.audioFailure(String(describing:error),cycle:cycle) }
                        return
                    }
                }
                let stats = self.engine.renderHealth()
                let plugin = self.engine.vstStatus
                let bypass = self.engine.aiOverloaded
                self.stalls = stats.0 == self.lastCallbacks ? self.stalls + 1 : 0
                self.lastCallbacks = stats.0
                if self.stalls >= 2 || !self.engine.isAlive || stats.1 > 0 {
                    let warning = self.stopConfigured()
                    DispatchQueue.main.async {
                        self.audioFailure(warning ?? g3Text("Аудиопоток остановлен","Audio stream stopped"),cycle:cycle)
                    }
                    return
                }
                DispatchQueue.main.async {
                    guard cycle == self.recoveryID, self.running else { return }
                    if self.pluginStatus != plugin { self.pluginStatus = plugin }
                    if self.aiOverloaded != bypass { self.aiOverloaded = bypass }
                    let message = g3Text("Кнопка Mode меняет активный микс.","Press Mode to switch mixes.")
                    if self.status != message { self.status = message }
                }
            }
        }
        if let timer { RunLoop.main.add(timer, forMode: .common) }
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in self?.shutdown() })
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in self?.asleep = true; self?.suspendMixer() })
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in self?.asleep = false; self?.wakeNow() })
    }
    init() {
        refresh()
        #if STUDIO_PREVIEW
        if CommandLine.arguments.contains("--drag-test") {
            settings = MatrixSettings()
            for key in ["soundpad","mix.Game","mix.Chat"] { settings.addChannel(key,on:.headphone) }
        }
        if CommandLine.arguments.contains("--many") {
            settings.monitorBus = .headphone
            for id in ["soundpad","mix.Game","mix.Chat"] { settings.addChannel(id,on:bus) }
        }
        #endif
    }
    private func refresh() {
        let ready = FileManager.default.fileExists(atPath: aiLibrary) && FileManager.default.fileExists(atPath:aiModel)
        if aiReady != ready { aiReady = ready }
        let devices = matrixDevices()
        let names = devices.compactMap(g3deviceName)
        var issues = [String]()
        for name in ["G3","G3 PC-2","G3 Stream","G3 Chat","G3 Router"] {
            let ids = devices.filter { g3deviceName($0) == name }
            if ids.count > 1 { issues.append(name + g3Text(" · дубликат устройства"," · duplicate device")) }
            if let id = ids.first, let rate = g3getF64(id,kAudioDevicePropertyNominalSampleRate), rate != 48000 {
                issues.append(name + " · " + String(Int(rate)) + " Hz → 48000 Hz")
            }
        }
        if let output = g3defaultOutputDevice().flatMap(g3deviceName), ["G3 Chat","G3 Stream"].contains(output) {
            issues.append(output + g3Text(" выбран системным выходом. Возможна петля."," is the default output. Possible loop."))
        }
        if warnings != issues { warnings = issues }
        if Set(names) != deviceNames { deviceNames = Set(names) }
        let installed = VirtualChannels.installed()
        let hasRouter = installed.contains(VirtualChannels.router)
        if routerInstalled != hasRouter { routerInstalled = hasRouter }
        let endpoints = ["G3 Stream", "G3 Chat"].map { "\($0): \(names.contains($0) ? g3Text("есть","ready") : installed.contains($0.replacingOccurrences(of:" ",with:"")+"_UID") ? g3Text("ожидание","standby") : g3Text("не установлен","missing"))" }.joined(separator: " · ")
        if self.endpoints != endpoints { self.endpoints = endpoints }
        let now = ProcessInfo.processInfo.systemUptime
        if now-lastAppScan < 2 && !available.isEmpty { return }
        lastAppScan = now
        var available = [PickerApp(id: "", name: "—"), PickerApp(id: "mic", name: "XLR / G3"), PickerApp(id: "pc2", name: "PC-2"), PickerApp(id: "soundpad", name: "SoundPad")]
        available += MatrixSettings.channels.map { PickerApp(id: $0, name: String($0.dropFirst(4))) }
        var seen = Set(available.map(\.id))
        for app in g3runningApps() {
            guard let id = app.bundleID, id != Bundle.main.bundleIdentifier, seen.insert(id).inserted else { continue }
            cacheIcon(id,path:app.bundlePath)
            available.append(PickerApp(id: id, name: app.name))
        }
        for id in settings.applications where seen.insert(id).inserted {
            cacheIcon(id)
            let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier:id)
            let name = url?.deletingPathExtension().lastPathComponent ?? g3targetName(id)
            available.append(PickerApp(id:id,name:name))
        }
        if self.available != available {
            self.available = available
            icons = icons.filter { seen.contains($0.key) }
        }
    }
    func start(recovering: Bool = false) {
        guard !running, !busy, !asleep else { return }
        dismissConnection()
        if !recovering { recoveryID += 1; awaitingDevice = false; wantsMixer = true }
        if settings.useRouter == true && !VirtualChannels.installed().contains(VirtualChannels.router) && !recovering {
            cancelRecovery()
            status = g3Text("Установи G3 Router или отключи его в «Приложениях»","Install G3 Router or turn it off in Apps")
            return
        }
        if !recovering && !readyForAudio(Set(matrixDevices().compactMap(g3deviceName))) {
            wantsMixer = true
            awaitingDevice = true
            status = g3Text("Ожидаю подключения G3 и аудиоустройств…","Waiting for G3 and audio devices…")
            wakeNow()
            return
        }
        let cycle = recoveryID
        let permission = AVCaptureDevice.authorizationStatus(for:.audio)
        if permission == .denied || permission == .restricted {
            cancelRecovery()
            status = g3Text("Разреши доступ к микрофону в настройках macOS","Allow microphone access in macOS settings")
            return
        }
        if permission == .notDetermined {
            awaitingDevice = false
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self, self.recoveryID == cycle else { return }
                    if granted { self.start(recovering:recovering) }
                    else { self.cancelRecovery(); self.status = g3Text("Нужен доступ к микрофону для G3/PC-2","G3 and PC-2 need microphone access") }
                }
            }
            return
        }
        if settings.useRouter == true && !settings.routerFits {
            cancelRecovery()
            status = g3Text("Нет свободной стереопары G3 Router. Объедини приложения в группу.","No free G3 Router stereo pairs. Group some apps.")
            return
        }
        let value = settings
        wantsMixer = true
        awaitingDevice = false
        busy = true
        status = recovering ? g3Text("Восстанавливаю микшер…","Restoring mixer…") : g3Text("Запускаю микшер…","Starting mixer…")
        refreshDisplay()
        queue.async {
            do {
                self.lastCallbacks = 0; self.stalls = 0
                self.fingerprint = self.audioFingerprint(value)
                try self.startConfigured(value)
                DispatchQueue.main.async {
                    guard cycle == self.recoveryID else { return }
                    self.running = true; self.busy = false; self.hostActive = true
                    #if !STUDIO_PREVIEW
                    UserDefaults.standard.set(true,forKey:"g3.wasActive")
                    #endif
                    self.awaitingDevice = false; self.displayWarning = ""
                    if self.settings.followPhysical == true { self.applyPositions() }
                    self.status = g3Text("G3 подключена","G3 connected")
                }
            } catch {
                _ = self.stopConfigured()
                DispatchQueue.main.async {
                    guard cycle == self.recoveryID else { return }
                    self.busy = false; self.status = String(describing:error)
                    self.running = false; self.hostActive = false
                    // Persistent property failure needs a manual retry, not an endless
                    // cycle of helper restarts and UI invalidations.
                    let resume = recovering && !(error is MatrixEngine.RouterUnavailable)
                    self.awaitingDevice = resume
                    self.wantsMixer = resume
                }
            }
        }
    }
    func stop() {
        guard !busy else { return }
        noiseButton = G3NoiseButton()
        UserDefaults.standard.removeObject(forKey:"g3.wasActive")
        cancelRecovery()
        running = false; busy = true
        queue.async {
            let warning = self.stopConfigured()
            DispatchQueue.main.async { self.busy = false; self.hostActive = false; self.status = warning ?? g3Text("Микшер отключён","Mixer disconnected") }
        }
    }
    func shutdown() {
        levelSession += 1
        #if !STUDIO_PREVIEW
        UserDefaults.standard.removeObject(forKey:"g3.wasActive")
        #endif
        observers.forEach { NotificationCenter.default.removeObserver($0); NSWorkspace.shared.notificationCenter.removeObserver($0) }
        for monitor in [keyMonitor,wheelMonitor,outsideWheel].compactMap({$0}) { NSEvent.removeMonitor(monitor) }
        positionTimer?.invalidate()
        #if !STUDIO_PREVIEW
        if saveTimer != nil { saveTimer?.invalidate(); settings.save() }
        #endif
        meters?.invalidate()
        hotkeys.forEach { UnregisterEventHotKey($0) }
        if let eventHandler { RemoveEventHandler(eventHandler) }
        timer?.invalidate(); displayTimer?.cancel(); heartbeatTimer?.cancel(); queue.sync { _ = stopConfigured(); channelsSession.end() } }
    func select(_ b: MixBus) {
        settings.monitorBus = b
        commit()
    }
    func master(_ bus: MixBus, _ edit: (inout MatrixRoute)->Void) {
        var map = settings.masters ?? [:]
        var r = settings.master(bus)
        edit(&r)
        map[bus.rawValue] = r
        settings.masters = map
        commit()
    }
    func moveChannel(_ id: String, to index: Int) {
        guard !busy, settings.channels(on:bus).indices.contains(index) else { return }
        settings.moveChannel(id,to:index,on:bus)
        #if STUDIO_PREVIEW
        NotificationCenter.default.post(name:Notification.Name("testBinding"),object:slots)
        #endif
        commit()
    }
    func addChannel(_ id: String, on destination: MixBus) {
        guard !busy else { return }
        var next = settings
        next.addChannel(id,on:destination)
        guard next.useRouter != true || next.routerFits else { displayWarning = g3Text("Все пары G3 Router заняты. Объедини приложения в группу.","All G3 Router pairs are in use. Group some apps."); return }
        settings = next
        if displayWarning.hasPrefix(g3Text("Все пары","All G3 Router pairs")) { displayWarning = "" }
        commit()
    }
    func removeChannel(_ id: String, on destination:MixBus? = nil) {
        guard !busy else { return }
        if displayWarning.hasPrefix(g3Text("Все пары","All G3 Router pairs")) { displayWarning = "" }
        settings.removeChannel(id,on:destination ?? bus)
        commit()
    }
    func edit(_ id: String, _ dest: MixBus, _ change: (inout MatrixRoute)->Void) {
        settings.editRoute(id,dest,change)
        commit()
    }
    func change(_ source: String, _ edit: (inout MatrixRoute) -> Void) {
        guard !source.isEmpty else { return }
        settings.editRoute(source,bus,edit)
        commit()
    }
    func setLevelFromUI(_ source: String, _ level: Float) {
        change(source) { $0.level = level }
    }
    func setSourceGainDB(_ source: String, _ decibels: Float) {
        guard !source.isEmpty else { return }
        guard decibels.isFinite else { return }
        settings.setSourceGainDB(source,decibels)
        commit()
    }
    func commit() { commit(deferSave:false) }
    fileprivate func commit(deferSave: Bool, inputsChanged: Bool = false) {
        refreshDisplay()
        #if !STUDIO_PREVIEW
        saveTimer?.invalidate()
        saveTimer = nil
        if deferSave {
            saveTimer = Timer.scheduledTimer(withTimeInterval:0.25,repeats:false) { [weak self] _ in
                self?.settings.save()
                self?.saveTimer = nil
            }
        } else { settings.save() }
        #endif
        let s = settings
        queue.async {
            if s.useRouter == true && (inputsChanged || self.engine.needsRouting(s)) {
                do { try self.engine.applyInputLevels(s) }
                catch { DispatchQueue.main.async { self.displayWarning = String(describing:error) } }
            } else { self.engine.update(s) }
        }
    }
    private var aiLibrary: String { Bundle.main.bundleURL.appendingPathComponent("Contents/Frameworks/libdf.dylib").path }
    private var aiModel: String { Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/DeepFilterNet3_ll_onnx.tar.gz").path }
    func setAI(_ enabled: Bool) {
        guard running else { settings.ai = enabled; commit(); return }
        let lib = aiLibrary, model = aiModel
        queue.async {
            do {
                try self.engine.configureAI(enabled, library: lib, model: model)
                DispatchQueue.main.async { self.settings.ai = enabled; self.commit() }
            } catch { DispatchQueue.main.async { self.status = String(describing: error) } }
        }
    }
    func setInput(_ id: String, _ amount: Float) {
        settings.setInputLevel(id,amount)
        commit(deferSave:true,inputsChanged:true)
    }
    func setGroup(_ id: String, _ group: String) {
        guard !busy else { return }
        let old = settings.source(for:id)
        var next = settings
        next.assignApp(id,to:group)
        if !group.isEmpty && !MixBus.allCases.contains(where:{next.includes(group,$0)}) {
            next.addChannel(group,on:bus)
        }
        guard next.useRouter != true || next.routerFits else { displayWarning = g3Text("Все пары G3 Router заняты.","All G3 Router pairs are in use."); return }
        settings = next
        if displayWarning.hasPrefix(g3Text("Все пары","All G3 Router pairs")) { displayWarning = "" }
        if old != settings.source(for:id) {
            for b in MixBus.allCases where !settings.includes(old,b) { settings.solos?[b.rawValue]?.remove(old) }
        }
        commit()
    }
    func releasePad(_ i:Int) { queue.async { self.engine.releasePad(i) } }
    func stopPads() { queue.async { self.engine.stopPads() } }
    func play(_ i: Int) {
        let path = settings.pads[i]
        guard running else { status = g3Text("Сначала нажми «Подключить»","Click Connect first"); return }
        guard !path.isEmpty else { return }
        guard MixBus.allCases.contains(where:{settings.includes(settings.source(for:"soundpad"),$0)}) else {
            padMessage = g3Text("Добавь SoundPad в микс или назначь ему канал в «Приложениях».","Add SoundPad to a mix or assign it to a channel under Apps.")
            return
        }
        padMessage = ""
        let mode = settings.padMode(i)
        queue.async {
            self.engine.trigger(path, pad: i, mode: mode) { error in
                DispatchQueue.main.async { self.status = String(describing: error) }
            }
        }
    }
    func pick(_ i: Int) {
        let panel = NSOpenPanel(); panel.allowsMultipleSelection = false; panel.canChooseDirectories = false
        panel.allowedContentTypes = [.audio]
        if panel.runModal() == .OK, let url = panel.url { importSound(url,i) }
    }
    func importSound(_ url:URL,_ i:Int) {
        guard importing.insert(i).inserted else { return }
        padMessage = ""
        libraryQueue.async {
            let result = Result { try MatrixEngine.importPad(url,directory:g3ConfigDir.appendingPathComponent("SoundPad")) }
            DispatchQueue.main.async {
                self.importing.remove(i)
                switch result {
                case let .success((file,wave)):
                    self.queue.async { self.engine.clearVoice(i) }
                    self.settings.pads[i] = file.path
                    self.setPad(i) { $0.name = String(url.deletingPathExtension().lastPathComponent.prefix(12)); $0.waveform = wave }
                case let .failure(error): self.padMessage = g3Text("Ошибка импорта · ","Import failed · ") + String(describing:error)
                }
            }
        }
    }
    func removeSound(_ i:Int) {
        queue.async { self.engine.clearVoice(i) }
        settings.pads[i] = ""
        setPad(i) { $0.name = nil; $0.waveform = nil }
    }
    func exportSound(_ i:Int) {
        let file = URL(fileURLWithPath:settings.pads[i])
        let panel = NSSavePanel()
        panel.nameFieldStringValue = (pad(i).name ?? "P" + String(i+1)).replacingOccurrences(of:"/",with:"-") + "." + file.pathExtension
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try Data(contentsOf:file).write(to:url,options:.atomic); padMessage = "" }
        catch { padMessage = error.localizedDescription }
    }
    func handle(_ event: G3Event) {
        guard !asleep, !awaitingDevice, !exchangingProfile else { return }
        guard connected || running else { return }
        switch event {
        case .fader(let index, let value) where (1...4).contains(index):
            guard physical[index-1] != value else { return }
            physical[index-1] = value
            let i = index - 1; let source = settings.source(for: slots[i])
            guard !source.isEmpty else { return }
            let level = Float(value) / 100
            guard settings.route(source,bus).level != level else { return }
            settings.editRoute(source,bus) { $0.level = level }
            commit(deferSave:true)
        case .button(let b, let pressed):
            if b == .noise {
                guard hostActive, running else { return }
                noiseButton.receive(pressed)
                if pressed && hardwareNoise == nil { hid.refreshControl(0x205e) }
                advanceNoise()
                return
            }
            // DeviceFaderSync dispatches Mode and Mute on value 1 (release).
            if b.rawValue.hasPrefix("mute") || b == .mode {
                guard !pressed else { return }
            } else if !pressed {
                if b.rawValue.hasPrefix("pad"), let n = Int(b.rawValue.suffix(1)) {
                    queue.async { self.engine.releasePad(n - 1) }
                }
                return
            }
            switch b {
            case .monitor: hid.refreshControl(0x2058)
            case .noise: break
            case .mode: select(MixBus(rawValue: (bus.rawValue + 1) % 3)!)
            case .mute1, .mute2, .mute3, .mute4:
                if let n = Int(b.rawValue.suffix(1)) { change(settings.source(for: slots[n - 1])) { $0.muted.toggle() } }
            case .pad1, .pad2, .pad3, .pad4:
                if let n = Int(b.rawValue.suffix(1)) { play(n - 1) }
            }
        default: break
        }
    }
}

// Keep the mouse sequence in one AppKit view, even when it leaves the scroll view.
private struct DragHandle: NSViewRepresentable {
    let move: (CGPoint, Bool) -> Void
    final class Handle: NSView {
        var move: ((CGPoint,Bool) -> Void)?
        private var start: CGPoint?
        private var dragging = false
        override var isFlipped: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds,cursor:.openHand) }
        override func mouseDown(with event: NSEvent) {
            start = event.locationInWindow
            dragging = false
        }
        override func mouseDragged(with event: NSEvent) {
            guard let start else { return }
            let p = event.locationInWindow
            if !dragging && hypot(p.x-start.x,p.y-start.y) < 3 { return }
            dragging = true
            move?(convert(p,from:nil),false)
        }
        override func mouseUp(with event: NSEvent) {
            if dragging { move?(convert(event.locationInWindow,from:nil),true) }
            dragging = false
            start = nil
        }
    }
    func makeNSView(context: Context) -> Handle { Handle() }
    func updateNSView(_ view: Handle, context: Context) { view.move = move }
}

private struct SlotBounds: PreferenceKey {
    static var defaultValue: [Int:CGRect] { [:] }
    static func reduce(value: inout [Int:CGRect], nextValue: () -> [Int:CGRect]) {
        value.merge(nextValue(),uniquingKeysWith: { _, latest in latest })
    }
}

// Keep partially typed numbers intact while live meters refresh the strip.
private struct GainField: View {
    @Binding var value: Float
    @State private var draft: String?
    @FocusState private var focused: Bool

    var body: some View {
        TextField("dB", text: Binding(
            get: { draft ?? value.formatted(.number.grouping(.never)) },
            set: { text in
                draft = text
                let number = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: ",", with: ".")
                    .replacingOccurrences(of: "−", with: "-")
                guard let gain = Float(number), gain.isFinite else { return }
                value = gain
            }
        ))
        .focused($focused)
        .onSubmit { draft = nil; focused = false }
        .onChange(of: focused) { _, active in
            if !active { draft = nil }
        }
    }
}

struct ArenaView: View {
    @ObservedObject var model: ArenaController
    init(model: ArenaController = ArenaController()) { self.model = model }
    @AppStorage("g3.background") private var background = false
    @AppStorage("g3.language") private var language = "ru"
    @State private var launchStatus = SMAppService.mainApp.status
    @State private var launchError = ""
    @Environment(\.openWindow) private var openWindow
    @State private var filterText = ""
    @State private var selectedGroup: String?
    @State private var zone = 0
    @State private var settingsPage = 0
    @State private var page = 0
    @State private var choosing = false
    @State private var heldPad: Int?
    @State private var removingPad: Int?
    @AppStorage("g3.syncLights") private var syncLights = false
    @AppStorage("g3.channelWidth") private var channelWidth = 141.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var presetNote = ""
    @State private var restoring = false
    @State private var editingStrip:PickerApp?
    @State private var routing = false
    @State private var plugins: [String] = []
    private let colors: [Int] = [0xffa959,0xffdd00,0x00f87c,0x0077ff,0x7b5eff,0xff2ee7,0xff3062,0xffffff]
    private let accent = Color(red: 1.0, green: 0.76, blue: 0.15)
    private func scan() {
        let fm = FileManager.default
        var paths = Set<String>()
        for dir in ["/Library/Audio/Plug-Ins/VST3",fm.homeDirectoryForCurrentUser.path + "/Library/Audio/Plug-Ins/VST3"] {
            if let files = fm.enumerator(atPath: dir) {
                for case let file as String in files where file.lowercased().hasSuffix(".vst3") {
                    paths.insert(dir + "/" + file)
                    files.skipDescendants()
                }
            }
        }
        if let selected = model.settings.vstPath { paths.insert(selected) }
        for fx in model.settings.inserts ?? [] { paths.insert(fx.path) }
        plugins = paths.sorted()
    }
    private func choosePlugin() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url, url.pathExtension == "vst3" {
            appendPlugin(url.path)
            scan()
        }
    }
    private var ringNames: [String] { [g3Text("Динамика 1","Dynamic 1"),g3Text("Динамика 2","Dynamic 2"),g3Text("Динамика 3","Dynamic 3"),
        g3Text("Постоянный · оранжевый","Solid · Orange"),g3Text("Постоянный · зелёный","Solid · Green"),g3Text("Постоянный · фиолетовый","Solid · Purple"),g3Text("Постоянный · красный","Solid · Red"),
        g3Text("Дыхание · оранжевый","Breathing · Orange"),g3Text("Дыхание · зелёный","Breathing · Green"),g3Text("Дыхание · фиолетовый","Breathing · Purple"),g3Text("Дыхание · красный","Breathing · Red")] }
    private func chooseProfile(_ importing:Bool) {
        if importing {
            let panel = NSOpenPanel()
            panel.message = g3Text("Выбери доверенный файл .g3profile. Он заменит настройки, сочетания и эффекты текущего профиля. Перед заменой будет создана копия.","Select a trusted .g3profile file. It will replace settings, shortcuts and effects in the current profile after a backup.")
            guard panel.runModal() == .OK, let url = panel.url else { return }
            scan()
            model.exchangeProfile(url:url,importingFile:true,plugins:plugins)
        } else {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "G3-Profile.g3profile"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            model.exchangeProfile(url:url,importingFile:false,plugins:[])
        }
    }
    private var settingsItems: [(Int,String,String)] {
        [(0,g3Text("Подсветка","Lighting"),"lightbulb"),
         (1,g3Text("Микрофон","Microphone"),"mic"),
         (2,"VST3","waveform"),
         (3,g3Text("Приложение","General"),"gearshape"),
         (5,g3Text("Автоматика","Automation"),"bolt"),
         (4,g3Text("Диагностика","Diagnostics"),"stethoscope")]
    }
    private var settingsNavigation: some View {
        VStack(alignment:.leading,spacing:6) {
            Button { page = 0 } label: {
                Label(g3Text("К микшеру","Back to mixer"),systemImage:"chevron.left")
                    .font(.headline).padding(10)
            }.buttonStyle(.plain)
            Divider()
            ForEach(settingsItems.filter { $0.0 != 4 },id:\.0) { item in
                let selected = settingsPage == item.0
                Button { settingsPage = item.0 } label: {
                    HStack(spacing:9) {
                        Image(systemName:item.2).frame(width:18)
                        Text(item.1).font(.system(size:13,weight:.medium))
                        Spacer(minLength:0)
                    }.padding(11).foregroundStyle(selected ? Color.black : Color.white)
                        .background(selected ? accent : .clear,in:RoundedRectangle(cornerRadius:10))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            Spacer()
        }
    }
    private func settingsBlock<Content:View>(_ title:String,_ symbol:String,@ViewBuilder content:()->Content) -> some View {
        VStack(alignment:.leading,spacing:12) {
            Label(title,systemImage:symbol).font(.headline).foregroundStyle(accent)
            content()
        }.padding(15).frame(maxWidth:.infinity,alignment:.leading)
            .background(.white.opacity(0.055),in:RoundedRectangle(cornerRadius:12))
    }
    private var settingsContent: some View {
        VStack(alignment:.leading,spacing:14) {
            HStack {
                Text(g3Text("Настройки","Settings")).foregroundStyle(.secondary)
                Image(systemName:"chevron.right").font(.caption).foregroundStyle(.secondary)
                Text(settingsItems.first { $0.0 == settingsPage }?.1 ?? "").font(.title3.bold())
                Spacer()
                Button { page = 0 } label: { Image(systemName:"xmark.circle.fill").font(.title2) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help(g3Text("Закрыть настройки","Close settings"))
            }
            switch settingsPage {
            case 0: lights
            case 1: voice
            case 2: settingsBlock(g3Text("Эффекты XLR","XLR effects"),"waveform") { effects }
            case 3: softwareSettings
            case 4:
                Button { settingsPage = 3 } label: { Label(g3Text("Приложение","General"),systemImage:"chevron.left") }
                diagnostics
            default: automation
            }
        }.toggleStyle(PanelSwitch()).buttonStyle(PanelButton()).menuStyle(PanelMenu()).tint(accent)
    }
    private var diagnostics: some View {
        VStack(alignment:.leading,spacing:7) {
            HStack {
                Label(g3Text("Устройства и доступ","Devices and permissions"),systemImage:"cable.connector").font(.headline).foregroundStyle(accent)
                Spacer()
                Button(g3Text("Прочитать G3","Read G3")) { model.rescanHardware() }.disabled(!model.connected || model.busy)
            }
            HStack(spacing:18) {
                diagnosticRow("USB · HID",model.connected)
                diagnosticRow(g3Text("Микрофон","Microphone"),AVCaptureDevice.authorizationStatus(for:.audio) == .authorized)
            }
            if !model.firmware.isEmpty { Text(model.firmware).font(.caption.monospacedDigit()) }
            ForEach(model.warnings,id:\.self) { issue in Label(issue,systemImage:"exclamationmark.triangle").foregroundStyle(.orange) }
            ForEach(["G3","G3 PC-2","G3 Router","G3 Chat","G3 Stream"],id:\.self) { name in
                diagnosticRow(name,model.deviceNames.contains(name))
            }
            HStack(spacing:18) {
                diagnosticRow("DeepFilterNet",model.aiReady && !model.aiOverloaded)
                diagnosticRow(g3Text("Стереопары G3 Router","G3 Router stereo pairs"),model.settings.routerFits)
            }
            Divider()
            HStack {
                ForEach(0..<4,id:\.self) { i in
                    VStack {
                        Text("F"+String(i+1)).bold().foregroundStyle(accent)
                        Text(model.physical[i].map { String($0)+"%" } ?? "—").monospacedDigit()
                    }.frame(maxWidth:.infinity).padding(10).background(.white.opacity(0.06),in:RoundedRectangle(cornerRadius:10))
                }
            }
            Button(g3Text("Применить положения F1–F4 к выбранному миксу","Apply F1–F4 positions to the selected mix")) { model.applyPositions() }
                .disabled(model.busy || model.awaitingDevice || model.physical.contains(nil))
            Toggle(g3Text("Брать уровни с фейдеров при подключении и после сна","Use physical fader positions on connection and wake"),isOn:Binding(get:{model.settings.followPhysical == true},set:{model.settings.followPhysical = $0; model.commit()}))

        }
    }
    private func diagnosticRow(_ name:String,_ ok:Bool) -> some View {
        HStack {
            Image(systemName:ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill").foregroundStyle(ok ? Color.green : Color.orange)
            Text(name)
            Spacer()
            Text(ok ? g3Text("Готово","Ready") : g3Text("Проверь","Check")).foregroundStyle(.secondary)
        }
    }
    private var softwareSettings: some View {
        VStack(alignment:.leading,spacing:16) {
            settingsBlock(g3Text("Интерфейс","Interface"),"macwindow") {
                HStack {
                    Text(g3Text("Ширина канала","Channel width"))
                    Slider(value:$channelWidth,in:141...220,step:1).frame(width:180)
                    Text("\(Int(channelWidth)) pt")
                    Button(g3Text("Сбросить","Reset")) { channelWidth = 141 }
                }
                Picker(g3Text("Язык","Language"),selection:$language) {
                    Text("Русский").tag("ru")
                    Text("English").tag("en")
                }.pickerStyle(.segmented).frame(width:300)
                    .onChange(of:language) { _,_ in
                        if !model.running && !model.busy && !model.awaitingDevice {
                            model.status = g3Text("Микшер остановлен","Mixer stopped")
                        }
                    }
            }
            settingsBlock(g3Text("Профили","Profiles"),"person.crop.rectangle") {
                Button(g3Text("Восстановить резервную копию профиля…","Restore profile backup…")) { restoring = true }
                    .disabled(model.busy || model.running || model.awaitingDevice)
                    .confirmationDialog(g3Text("Заменить текущие настройки профиля?","Replace current profile settings?"),isPresented:$restoring) {
                        Button(g3Text("Восстановить","Restore")) { model.restoreCheckpoint() }
                    }
                HStack {
                    Text(g3Text("Текущий профиль","Current profile")).bold()
                    Spacer()
                    Button(g3Text("Экспорт профиля…","Export profile…")) { chooseProfile(false) }
                    Button(g3Text("Импорт профиля…","Import profile…")) { chooseProfile(true) }
                }.disabled(model.running || model.busy || model.awaitingDevice || !model.importing.isEmpty)
                Text(g3Text("Отключи микшер для переноса настроек, звуков и пресетов VST3 одним файлом.","Disconnect the mixer to transfer settings, sounds and VST3 presets in a single file.")).font(.caption).foregroundStyle(.secondary)
                if model.exchangingProfile { ProgressView().controlSize(.small) }
                if !model.profileNote.isEmpty { Text(model.profileNote).textSelection(.enabled) }
            }
            settingsBlock(g3Text("Запуск и выход","Startup and exit"),"power") {
                Toggle(g3Text("Оставлять микшер в строке меню после закрытия окна","Keep the mixer in the menu bar when closing the window"),isOn:$background)
                Text(g3Text("Миксы, кнопки и фейдеры продолжат работать. Чтобы полностью выйти, выбери «Завершить G3 Mixer» в строке меню.","Mixes, buttons and faders stay active. To exit, choose Quit G3 Mixer in the menu bar.")).foregroundStyle(.secondary)
                Divider()
                Toggle(g3Text("Открывать при входе в macOS","Open at login"),isOn:Binding(get:{
                    launchStatus == .enabled || launchStatus == .requiresApproval
                },set:{ enabled in
                    launchError = ""
                    do {
                        if enabled { try SMAppService.mainApp.register() }
                        else { try SMAppService.mainApp.unregister() }
                    } catch { launchError = error.localizedDescription }
                    launchStatus = SMAppService.mainApp.status
                }))
                if launchStatus == .requiresApproval {
                    Button(g3Text("Разрешить в настройках macOS","Allow in macOS settings")) { SMAppService.openSystemSettingsLoginItems() }
                }
                if !launchError.isEmpty { Text(launchError).foregroundStyle(.orange) }
            }
            UpdatePanel(checker:model.updates)
            Button { settingsPage = 4 } label: {
                Label(g3Text("Дополнительно · Диагностика","Advanced · Diagnostics"),systemImage:"stethoscope")
            }
        }.onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) { _ in
            launchStatus = SMAppService.mainApp.status
        }
    }
    private var ringOptions:[(Int,String)] {
        [(-2,g3Text("Не менять","Keep current")),(-1,g3Text("Выключить","Turn off"))] + ringNames.enumerated().map { ($0.offset,$0.element) }
    }
    private func setRing(_ value:Int) {
        model.settings.ringEffect = value == -2 ? nil : value
        if value >= -1 { model.settings.breathing = false }
        model.commit()
    }
    private var hardwareLights: some View {
        VStack(alignment:.leading,spacing:9) {
            Toggle(g3Text("При обнаружении копировать цвета G3 в неактивный профиль","Read device colors into the idle profile on detection"),isOn:$syncLights)
            PanelChoice(title:g3Text("Световое кольцо","Light ring"),selection:Binding(get:{model.settings.ringEffect ?? -2},set:setRing),options:ringOptions)
            PanelChoice(title:g3Text("Monitor и NR в выключенном состоянии","Inactive Monitor and NR buttons"),selection:Binding(get:{model.settings.inactiveKeyColor ?? -1},set:{ value in
                model.settings.inactiveKeyColor = value < 0 ? nil : value
                model.commit()
            }),options:[(-1,g3Text("Не менять","Keep current")),(0,g3Text("Погасить","Dark")),(1,g3Text("Белый","White"))])
            Toggle(g3Text("Показывать состояние SoundPad на кнопках G3","Show SoundPad status on G3 buttons"),isOn:Binding(get:{model.settings.syncPadLights == true},set:{ value in
                model.settings.syncPadLights = value
                model.commit()
            }))
        }
    }
    private var lights: some View {
        VStack(alignment: .leading, spacing: 14) {
            settingsBlock(g3Text("Зоны G3","G3 zones"),"lightbulb.fill") { lightingMap }
            settingsBlock(g3Text("Яркость и эффекты","Brightness and effects"),"sun.max") {
                if model.connected {
                    HStack {
                        Text(model.firmware.isEmpty ? g3Text("Версии G3 не получены","G3 versions unavailable") : model.firmware).font(.callout.monospacedDigit()).textSelection(.enabled)
                        Spacer()
                        Button(g3Text("Взять цвета G3","Read G3 colors")) {
                            model.settings.importLighting(model.deviceLights)
                            model.commit()
                        }.disabled(model.deviceLights.isEmpty || model.busy)
                        .help(g3Text("Скопировать доступные значения подсветки при подключении в профиль","Copy available device colors into this profile"))
                    }
                }
                HStack {
                    Text(g3Text("Яркость","Brightness"))
                    Slider(value: Binding(get: { Double(model.settings.brightness ?? 80) }, set: { model.settings.brightness = Int($0); model.commit() }), in: 0...100).frame(width: 210)
                    Text(model.settings.brightness.map { "\($0)%" } ?? g3Text("Как на G3","Device"))
                    Toggle(g3Text("Пульсация яркости с Mac","Pulse brightness from Mac"), isOn: Binding(get: { model.settings.breathing == true }, set: {
                        model.settings.breathing = $0
                        if $0 { model.settings.reactive = false }
                        if model.settings.brightness == nil { model.settings.brightness = 80 }
                        model.commit()
                    }))
                }
                hardwareLights
            }
        }
    }
    private func zoneName(_ i:Int) -> String {
        if i >= 5 { return "P\(i-4)" }
        return [g3Text("Стрим","Stream"),g3Text("Наушники","Headphones"),g3Text("Чат","Chat"),"Mute",g3Text("Звук включён","Unmuted")][i]
    }
    private func lightTint(_ i:Int) -> Color {
        guard let n = model.settings.lights?[String(i)],colors.indices.contains(n) else { return .gray }
        let rgb = n == 7 && i < 3 ? 0x01fff7 : colors[n]
        return Color(red:Double(rgb>>16)/255,green:Double((rgb>>8)&255)/255,blue:Double(rgb&255)/255)
    }
    private var lightingMap: some View {
        HStack(spacing:22) {
            G3LightingPanel(zone:$zone,tint:lightTint,name:zoneName,positions:model.physical,
                            mode:model.settings.ringEffect ?? -2,modes:ringOptions,setMode:setRing)
            VStack(alignment:.leading,spacing:11) {
                HStack { Circle().fill(lightTint(zone)).frame(width:12,height:12); Text(zoneName(zone)).bold() }
                HStack(spacing:9) { ForEach(MatrixSettings.palette(zone),id:\.self) { n in swatch(zone,n) } }
                Button(g3Text("Оставить цвет G3","Use G3 color")) {
                    model.settings.lights?.removeValue(forKey:String(zone))
                    model.commit()
                }.disabled(model.settings.lights?[String(zone)] == nil)
                Text(g3Text("Два значка динамика показывают цвета всех четырёх кнопок при выключенном и включённом звуке.","Speaker icons set muted and active colors for all four buttons.")).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
        }
    }
    private func swatch(_ i: Int, _ n: Int) -> some View {
        let rgb = n == 7 && i < 3 ? 0x01fff7 : colors[n]
        let tint = Color(red: Double(rgb >> 16)/255, green: Double((rgb >> 8)&255)/255, blue: Double(rgb&255)/255)
        let selected = model.settings.lights?[String(i)] == n
        return Button {
            var values = model.settings.lights ?? [:]
            values[String(i)] = n
            model.settings.lights = values
            model.commit()
        } label: {
            Circle().fill(tint).frame(width: 24,height: 24)
                .overlay { if selected { Image(systemName: "checkmark").bold().foregroundStyle(.black) } }
        }.buttonStyle(.plain).accessibilityLabel(g3Text("Цвет \(n+1)","Color \(n+1)"))
    }
    private var applications: [PickerApp] {
        model.available.filter { !["", "mic"].contains($0.id) && !MatrixSettings.channels.contains($0.id) }
    }
    private func inputRow(_ item: PickerApp) -> some View {
        let id = item.id
        let group = model.settings.assignments?[id] ?? ""
        let active = !group.isEmpty || model.settings.allSlots.contains(id) || ["pc2","soundpad"].contains(id) || model.settings.useRouter != true
        return HStack(spacing:12) {
            sourceLabel(item).frame(maxWidth:.infinity,alignment:.leading)
            Picker(g3Text("Канал","Channel"),selection:Binding(get:{model.settings.assignments?[id] ?? ""},set:{model.setGroup(id,$0)})) {
                Text(g3Text("Без группы","Ungrouped")).tag("")
                ForEach(MatrixSettings.channels,id:\.self) { Text(String($0.dropFirst(4))).tag($0) }
            }.labelsHidden().frame(width:140)
            Slider(value:Binding(get:{model.settings.inputLevel(id)},set:{model.setInput(id,$0)}),in:0...1,step:0.01)
                .frame(width:136).disabled(!active).accessibilityLabel(g3Text("Вход ","Input ") + item.name)
            Text(active ? "\(Int((model.settings.inputLevel(id)*100).rounded()))%" : "—")
                .monospacedDigit().frame(width:45,alignment:.trailing)
        }.padding(.horizontal,10).frame(height:38)
            .background(.white.opacity(group.isEmpty ? 0.025 : 0.075),in:RoundedRectangle(cornerRadius:7))
            .disabled(model.busy)
    }
    private var groups: some View {
        VStack(alignment:.leading,spacing:10) {
            Text(g3Text("Маршрутизация приложений","App routing")).font(.title2.bold())
            Toggle(g3Text("Использовать устройство G3 Router","Use G3 Router"),isOn:Binding(get:{model.settings.useRouter == true},set:{model.settings.useRouter = $0;model.commit()}))
                .disabled(model.running || model.busy || model.awaitingDevice || (!model.routerInstalled && model.settings.useRouter != true))
            if !model.routerInstalled { Text(g3Text("Драйвер G3 Router не установлен","G3 Router driver missing")).font(.caption).foregroundStyle(.secondary) }
            if model.settings.useRouter == true {
                Toggle(g3Text("При подключении временно выбрать G3 Router выходом macOS","Temporarily use G3 Router as macOS output on connection"),isOn:Binding(get:{model.settings.automaticOutput == true},set:{ on in
                    model.settings.automaticOutput = on
                    if on { model.addChannel("mix.System",on:.headphone) }
                    model.commit()
                })).disabled(model.running || model.busy)
            }
            Text(model.settings.useRouter == true ? g3Text("System принимает остальные приложения. Для отдельных приложений и групп доступны ещё пять стереопар.","System receives unassigned apps. Five more stereo pairs are available for apps and groups.") : g3Text("Громкость входа действует во всех миксах до фейдера канала.","Input level applies before the channel fader in all mixes."))
                .font(.callout).foregroundStyle(.secondary)
            TextField(g3Text("Найти приложение или источник","Find an app or source"),text:$filterText).textFieldStyle(.roundedBorder)
            HStack {
                Text(g3Text("Источник","Source")); Spacer()
                Text(g3Text("Канал","Channel")).frame(width:140,alignment:.leading)
                Text(g3Text("Громкость входа","Input level")).frame(width:195,alignment:.trailing)
            }.font(.caption.bold()).foregroundStyle(.secondary).padding(.horizontal,10)
            LazyVStack(spacing:4) {
                ForEach(applications.filter { filterText.isEmpty || $0.name.localizedCaseInsensitiveContains(filterText) }) { item in inputRow(item) }
            }
        }
    }
    private func groupPanel(_ id: String) -> some View {
        VStack(alignment:.leading) {
            Text(g3Text("Источники · ","Sources · ") + String(id.dropFirst(4))).font(.headline)
            ScrollView {
                LazyVStack(alignment:.leading) {
                    ForEach(applications) { item in
                        let assigned = model.settings.assignments?[item.id] == id
                        HStack {
                            Toggle(isOn:Binding(get:{model.settings.assignments?[item.id] == id},set:{model.setGroup(item.id,$0 ? id : "")})) { sourceLabel(item) }
                            Spacer()
                            if assigned {
                                Slider(value:Binding(get:{model.settings.inputLevel(item.id)},set:{model.setInput(item.id,$0)}),in:0...1,step:0.01).frame(width:110)
                                Text("\(Int((model.settings.inputLevel(item.id)*100).rounded()))%").monospacedDigit().frame(width:43)
                            }
                        }.frame(height:27)
                    }
                }
            }
        }.padding().frame(width:425,height:350)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            HStack(spacing: 12) {
                Image(systemName: "slider.vertical.3").font(.title).foregroundStyle(accent)
                if model.recordingTake { Label(g3Text("Запись XLR","XLR recording"),systemImage:"record.circle").foregroundStyle(.red) }
                Text("G3 MIXER").font(.headline.bold())
                Picker(g3Text("Профиль","Profile"), selection: Binding(get: { model.settings.profile ?? 0 }, set: model.switchProfile)) {
                    Text(g3Text("Обычный","Default")).tag(0)
                    Text(g3Text("Игры","Gaming")).tag(1)
                    Text(g3Text("Стрим","Stream")).tag(2)
                }.frame(width: 200).disabled(model.busy || model.awaitingDevice || !model.importing.isEmpty)
                Spacer()
                Circle().fill(model.running ? accent : .gray).frame(width: 8, height: 8)
                Text(model.running ? g3Text("G3 подключена","G3 connected") : model.connected ? g3Text("G3 обнаружена","G3 detected") : g3Text("Нет USB","No USB")).font(.callout)
                Button(model.running ? g3Text("Отключить","Disconnect") : model.awaitingDevice ? g3Text("Отменить ожидание","Stop waiting") : g3Text("Подключить","Connect")) {
                    if model.running { model.stop() }
                    else if model.awaitingDevice { model.cancelRecovery() }
                    else { model.start() }
                }
                    .buttonStyle(.borderedProminent).disabled(model.busy)
            }
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 8) {
                    if page == 4 {
                        settingsNavigation
                    } else {
                        nav(0,g3Text("Микшер","Mixer"),"slider.vertical.3")
                        nav(1,g3Text("Приложения","Apps"),"square.grid.2x2")
                        nav(3,"SoundPad","square.grid.3x3")
                        nav(6,g3Text("Горячие клавиши","Shortcuts"),"keyboard")
                        nav(4,g3Text("Настройки","Settings"),"gearshape")
                        Spacer()
                        if page == 0 { quickPads }
                    }
                }.frame(width: 160).padding(.vertical,8)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch page {
                    case 1: groups
                    case 6: shortcuts
                    case 3:
                        HStack {
                            Text("SoundPad").font(.title2.bold())
                            Spacer()
                            Button(g3Text("Остановить все","Stop all")) { model.stopPads() }.disabled(!model.running)
                        }
                        pads
                    case 4:
                        settingsContent
                    default: mixer
                    }
                }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
            }.id(page == 4 ? settingsPage : -1).frame(height: 485).background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 18))
            }.frame(height:485)
            HStack(spacing: 22) {
                meter("XLR", "mic")
                meter("PC-2", "pc2")
                meter("Stream", "return:Stream")
                meter("Chat", "return:Chat")
            }
            if model.aiOverloaded { Text(g3Text("Перегрузка DeepFilter · временно без AI","DeepFilter overloaded · AI temporarily bypassed")).foregroundStyle(.orange) }
            Text(model.displayWarning.isEmpty ? model.status : model.displayWarning).font(.callout).textSelection(.enabled)
            HStack {
                Text(model.endpoints)
                Spacer()
                if model.connected {
                    Text("G3  " + model.physical.enumerated().map { "F" + String($0.offset+1) + " " + ($0.element.map(String.init) ?? "—") }.joined(separator:"   "))
                    Text("Monitor " + (model.hardwareMonitor.map { $0 ? g3Text("вкл","on") : g3Text("выкл","off") } ?? "—"))
                } else { Text(g3Text("G3 · нет USB","G3 · no USB")) }
            }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }.padding(20).frame(width: 1000)
            .background(MixerWindowProbe(model:model))
            .background(Color(red: 0.065, green: 0.075, blue: 0.105))
            .disabled(model.exchangingProfile || (model.offerConnection && !routing && !choosing))
            .overlay {
                if model.offerConnection && !routing && !choosing { connectionPrompt }
            }
            .overlay(alignment:.bottom) {
                if !model.notice.isEmpty {
                    Text(model.notice).padding(10).background(.regularMaterial,in:Capsule()).allowsHitTesting(false)
                }
            }
            .environment(\.locale,Locale(identifier:language))
            .preferredColorScheme(.dark).tint(accent)
            .sheet(isPresented:$microphonePanel) {
                VStack {
                    HStack {
                        Picker("XLR",selection:$micTab) { Text(g3Text("Микрофон","Microphone")).tag(0); Text("VST3").tag(1) }.pickerStyle(.segmented)
                        Button(g3Text("Готово","Ready")) { microphonePanel = false }.keyboardShortcut(.defaultAction)
                    }
                    ScrollView { if micTab == 0 { voice } else { effects } }
                }.padding(20).frame(width:770,height:560).buttonStyle(PanelButton()).toggleStyle(PanelSwitch()).tint(accent)
            }
            .sheet(item:$editingStrip) { item in ScrollView { channelOptions(item.id) }.frame(width:590,height:590).buttonStyle(PanelButton()).toggleStyle(PanelSwitch()).tint(accent) }
            .sheet(isPresented:$routing) { routerTable }
            .onAppear {
                #if !STUDIO_PREVIEW
                let open = openWindow
                model.reopenWindow = { open(id:"matrix") }
                model.setup(); scan()
                #endif
            }
    }
    private var connectionPrompt: some View {
        ZStack {
            Color.black.opacity(0.55).contentShape(Rectangle())
            VStack(alignment:.leading,spacing:16) {
                HStack(spacing:12) {
                    Image(systemName:"slider.vertical.3").font(.title).foregroundStyle(accent)
                        .frame(width:44,height:44).background(accent.opacity(0.12),in:RoundedRectangle(cornerRadius:12))
                    VStack(alignment:.leading,spacing:4) {
                        Text("Maono G3").font(.title2.bold())
                        HStack(spacing:6) {
                            Circle().fill(.green).frame(width:7,height:7)
                            Text(g3Text("Обнаружена по USB","Detected via USB")).foregroundStyle(.secondary)
                        }
                    }
                }
                Text(g3Text("Подключить G3 к микшеру?","Connect G3 to the mixer?")).font(.headline)
                Text(g3Text("В наушниках зазвучит микс «","Headphones will play «") + title(model.bus) + "».")
                    .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                HStack(spacing:12) {
                    Spacer()
                    Button(g3Text("Позже","Later")) { model.dismissConnection() }.keyboardShortcut(.cancelAction)
                    Button(g3Text("Подключить","Connect")) { model.acceptConnection() }
                        .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(model.busy)
                }.controlSize(.large)
            }.padding(24).frame(width:390)
                .background(Color(red:0.15,green:0.16,blue:0.20),in:RoundedRectangle(cornerRadius:18))
                .overlay(RoundedRectangle(cornerRadius:18).stroke(.white.opacity(0.10)))
                .shadow(color:.black.opacity(0.35),radius:24,y:12)
        }
    }
    private func meter(_ name: String, _ key: String) -> some View {
        VStack(alignment:.leading) {
            Text(name).font(.caption.bold())
            LevelMeter(levels:model.peakLevels,kind:.input,key:key)
                .frame(height:5).background(.white.opacity(0.13),in:Capsule())
                .accessibilityLabel(name)
        }
    }
    private func title(_ bus: MixBus) -> String {
        [g3Text("Наушники","Headphones"),g3Text("Стрим","Stream"),g3Text("Чат","Chat")][bus.rawValue]
    }
    private func nav(_ index: Int, _ name: String, _ symbol: String) -> some View {
        Button { withAnimation(.easeOut(duration:0.14)) { page = index } } label: {
            Label(name,systemImage:symbol).font(.system(size:14,weight:.medium))
                .frame(maxWidth:.infinity,alignment:.leading).padding(11)
                .foregroundStyle(page == index ? Color.black : Color.white)
                .background(page == index ? accent : Color.clear,in:RoundedRectangle(cornerRadius:10))
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
    private let order: [MixBus] = [.stream,.chat,.headphone]
    private func tint(_ b: MixBus) -> Color {
        switch b {
        case .stream: return Color(red:0.965,green:0.706,blue:0.212)
        case .chat: return Color(red:0.078,green:0.722,blue:0.651)
        case .headphone: return Color(red:0.545,green:0.361,blue:0.965)
        }
    }
    private func mixTab(_ b: MixBus) -> some View {
        let active = model.bus == b
        let color = tint(b)
        let r = model.settings.master(b)
        let symbol = b == .headphone ? "headphones" : b == .stream ? "dot.radiowaves.left.and.right" : "bubble.left.fill"
        return VStack(spacing:4) {
            HStack(spacing:6) {
                Image(systemName:symbol).foregroundStyle(color)
                Text(title(b)).bold()
                Spacer()
                if b != .stream {
                    let linked = model.settings.links?[b.rawValue] == true
                    Button { model.settings.setLink(b,enabled:!linked); model.commit() } label: {
                        Image(systemName:"link").foregroundStyle(linked ? color : .secondary)
                    }.buttonStyle(.plain).help(g3Text("Связать общие каналы со стримом","Link shared channels to Stream"))
                }
                Text("\(Int((r.level*100).rounded()))%").monospacedDigit()
                Button { model.master(b) { $0.muted.toggle() } } label: {
                    Image(systemName:r.muted ? "speaker.slash.fill" : "speaker.wave.2.fill").foregroundStyle(r.muted ? Color.red : Color.secondary)
                }.buttonStyle(.plain).help("Mute · " + title(b))
            }
            Slider(value:Binding(get:{r.level},set:{ x in model.master(b){ $0.level=x } }),in:0...1).controlSize(.small).tint(color)
            LevelMeter(levels:model.peakLevels,kind:.bus,key:b.title.lowercased(),color:color)
                .frame(height:10)
                .background {
                    VStack(spacing:2) {
                        Capsule().fill(.white.opacity(0.1))
                        Capsule().fill(.white.opacity(0.1))
                    }
                }.help("L / R · dBFS")
            HStack { Text("−60"); Spacer(); Text("−40"); Spacer(); Text("−20"); Spacer(); Text("0 dB") }
                .font(.system(size:9,design:.monospaced)).foregroundStyle(.secondary)
        }.padding(9).frame(maxWidth:.infinity)
            .background(active ? color.opacity(0.16) : .white.opacity(0.04),in:RoundedRectangle(cornerRadius:10))
            .overlay(RoundedRectangle(cornerRadius:10).stroke(active ? color : .clear,lineWidth:1.5).allowsHitTesting(false))
            .contentShape(Rectangle()).onTapGesture { choosing = false; moving = nil; model.select(b) }
    }
    private var quickPads: some View {
        VStack(alignment:.leading,spacing:6) {
            HStack {
                Button("SoundPad") { page = 3 }.buttonStyle(.plain).bold()
                Spacer()
                Button { model.stopPads() } label: { Image(systemName:"stop.fill") }.buttonStyle(.plain).help(g3Text("Остановить все","Stop all"))
            }
            ForEach(0..<4,id:\.self) { i in
                let empty = model.settings.pads[i].isEmpty
                let name = model.pad(i).name ?? (model.settings.pads[i] as NSString).lastPathComponent
                Button { if empty { model.pick(i) } else { model.play(i) } } label: {
                    HStack {
                        Text("P\(i+1)").bold().foregroundStyle(accent)
                        Text(empty ? g3Text("Добавить","Add") : name).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Image(systemName:empty ? "plus" : "play.fill")
                    }.padding(7).background(.white.opacity(model.padActivity & (1 << i) != 0 ? 0.22 : 0.055),in:RoundedRectangle(cornerRadius:6))
                }.buttonStyle(.plain)
            .overlay {
                if !empty && model.settings.padMode(i) == "hold" {
                    Color.clear.contentShape(Rectangle()).gesture(DragGesture(minimumDistance:0)
                        .onChanged { _ in
                            if heldPad == nil { heldPad = i; model.play(i) }
                        }.onEnded { _ in
                            if heldPad == i { heldPad = nil; model.releasePad(i) }
                        })
                        .onDisappear { if heldPad == i { heldPad = nil; model.releasePad(i) } }
                }
            }
            .dropDestination(for:URL.self) { urls,_ in
                guard urls.count == 1, let url = urls.first, url.isFileURL, !model.importing.contains(i) else { return false }
                model.importSound(url,i); return true
            }
            }
        }.font(.caption)
    }
    @State private var microphonePanel = false
    @State private var micTab = 0
    private var tableSources: [String] {
        let options = ["mic","pc2","soundpad"] + MatrixSettings.channels
        let keys = model.settings.channels(on:model.bus) + options + model.settings.allSlots
        var seen = Set<String>()
        return keys.map { model.settings.source(for:$0) }.filter { !$0.isEmpty && seen.insert($0).inserted }
    }
    private func routerSlot(_ id:String,_ bus:MixBus) -> String? {
        model.settings.channels(on:bus).first { model.settings.source(for:$0) == id }
    }
    private func moveRouterRow(_ data:[String],to target:String) -> Bool {
        let prefix = "g3-row-\(model.bus.rawValue):"
        guard !model.busy,let raw = data.first,raw.hasPrefix(prefix),
              let source = routerSlot(String(raw.dropFirst(prefix.count)),model.bus),
              let slot = routerSlot(target,model.bus),source != slot,
              let index = model.settings.channels(on:model.bus).firstIndex(of:slot) else { return false }
        model.moveChannel(source,to:index)
        return true
    }
    @ViewBuilder private func tableCell(_ id: String, _ b: MixBus) -> some View {
        let r = model.settings.route(id,b)
        if let slot = routerSlot(id,b) {
            HStack(spacing:6) {
                Button { model.settings.solo(id,b); model.commit() } label: {
                    Text("S").bold().frame(width:17).foregroundStyle(model.settings.isSolo(id,b) ? accent : Color.gray)
                }.help("Solo")
                Button { model.edit(id,b) { $0.muted.toggle() } } label: {
                    Image(systemName:r.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .foregroundStyle(r.muted ? Color.red : tint(b)).frame(width:18)
                }.help("Mute")
                Slider(value:Binding(get:{r.level},set:{x in model.edit(id,b){$0.level=x}}),in:0...1)
                    .disabled(r.muted).controlSize(.small)
                Text("\(Int((r.level*100).rounded()))").monospacedDigit().frame(width:28)
                Button { model.removeChannel(slot,on:b) } label: {
                    Image(systemName:"minus.circle").foregroundStyle(.secondary)
                }.help(g3Text("Убрать из микса","Remove from mix"))
            }.buttonStyle(.plain).padding(.horizontal,6).tint(tint(b)).frame(width:190).disabled(model.busy)
        } else {
            Button { model.addChannel(id,on:b) } label: {
                Image(systemName:"plus").frame(width:190,height:20).contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(tint(b)).disabled(model.busy).help(g3Text("Добавить в микс","Add to mix"))
        }
    }
    @State private var routingMessage = ""
    private func exportRoutes() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "G3-Router.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try MixerRouting(model.settings).data().write(to:url,options:.atomic)
            routingMessage = g3Text("Сохранено в ","Saved to ") + url.lastPathComponent
        } catch { routingMessage = error.localizedDescription }
    }
    private func changeRoutes(reset: Bool) {
        do {
            let data: Data
            if reset {
                var defaults = MatrixSettings()
                defaults.migrateTabs()
                data = try MixerRouting(defaults).data()
            } else {
                let panel = NSOpenPanel()
                panel.allowedContentTypes = [.json]
                guard panel.runModal() == .OK, let url = panel.url else { return }
                guard let size = try url.resourceValues(forKeys:[.fileSizeKey]).fileSize, size <= 4194304 else {
                    throw MatrixError.message(g3Text("Слишком большой файл маршрутов","Routing file too large"))
                }
                data = try Data(contentsOf:url)
            }
            guard !model.running, !model.busy, !model.awaitingDevice else { return }
            let next = try model.settings.applyingRouting(data)
            let dialog = NSAlert()
            dialog.messageText = reset ? g3Text("Сбросить маршруты профиля?","Reset routing for this profile?") : g3Text("Заменить маршруты профиля?","Replace routing for this profile?")
            dialog.informativeText = g3Text("Изменятся каналы, уровни и назначения приложений. Эффекты, звуки и сочетания останутся прежними. Текущие маршруты сохранятся в резервной копии.","Channels, levels and app assignments will change. Effects, sounds and shortcuts will stay. Current routes will be backed up.")
            dialog.addButton(withTitle:g3Text("Отмена","Cancel"))
            dialog.addButton(withTitle:reset ? g3Text("Сбросить","Reset") : g3Text("Импортировать","Import"))
            guard dialog.runModal() == .alertSecondButtonReturn, !model.running, !model.busy, !model.awaitingDevice else { return }
            let folder = g3ConfigDir.appendingPathComponent("RoutingBackups")
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
            let backup = folder.appendingPathComponent("routes-" + UUID().uuidString + ".json")
            try MixerRouting(model.settings).data().write(to:backup,options:.atomic)
            model.settings = next
            model.commit()
            routingMessage = g3Text("Маршруты обновлены. Копия в ~/.config/g3d/RoutingBackups","Routing updated. Backup in ~/.config/g3d/RoutingBackups")
        } catch { routingMessage = String(describing:error) }
    }
    private var routerTable: some View {
        VStack(alignment:.leading,spacing:14) {
            HStack {
                Text("Pro Router").font(.title2.bold())
                Button(g3Text("Экспорт…","Export…")) { exportRoutes() }
                Button(g3Text("Импорт…","Import…")) { changeRoutes(reset:false) }.disabled(model.running || model.busy || model.awaitingDevice)
                Button(g3Text("Сбросить…","Reset…")) { changeRoutes(reset:true) }.disabled(model.running || model.busy || model.awaitingDevice)
                Button { NSWorkspace.shared.open(g3ConfigDir.appendingPathComponent("RoutingBackups")) } label: { Image(systemName:"folder") }.help(g3Text("Резервные копии","Backups"))
                Spacer()
                Button(g3Text("Готово","Ready")) { routing = false }.keyboardShortcut(.defaultAction)
            }
            if !routingMessage.isEmpty { Text(routingMessage).font(.caption).textSelection(.enabled) }
            if model.running { Text(g3Text("Для импорта и сброса отключи микшер.","Disconnect the mixer before importing or resetting.")).font(.caption) }
            Text(g3Text("Порядок каналов","Channel order") + " · " + title(model.bus) + "   →   F1–F4").font(.callout).foregroundStyle(tint(model.bus))
            HStack {
                Text(g3Text("Источник","Source")).frame(width:190,alignment:.leading)
                ForEach(order,id: \.rawValue) { b in
                    HStack {
                        Text(title(b)).foregroundStyle(tint(b)).bold()
                        if b != .stream {
                            Toggle(g3Text("Связать","Link"),isOn:Binding(get:{model.settings.links?[b.rawValue] == true},set:{on in
                                model.settings.setLink(b,enabled:on)
                                model.commit()
                            })).controlSize(.small)
                        }
                    }.frame(width:190)
                }
            }
            ScrollView { VStack(spacing:10) { ForEach(tableSources,id: \.self) { id in
                HStack {
                    if let slot = routerSlot(id,model.bus), let index = model.settings.channels(on:model.bus).firstIndex(of:slot) {
                        VStack(spacing:1) {
                            Text(index < 4 ? "F\(index+1)" : "#\(index+1)").font(.caption.bold())
                            Image(systemName:"line.3.horizontal")
                        }.foregroundStyle(tint(model.bus)).frame(width:28,height:34).contentShape(Rectangle())
                            .draggable("g3-row-\(model.bus.rawValue):" + id)
                    } else { Color.clear.frame(width:28,height:1) }
                    VStack(alignment:.leading,spacing:4) {
                        if MatrixSettings.channels.contains(id) {
                            Button { selectedGroup = id } label: { HStack { sourceLabel(sourceItem(id)); Image(systemName:"chevron.down") } }
                                .buttonStyle(.plain)
                                .popover(isPresented:Binding(get:{selectedGroup == id},set:{if !$0 { selectedGroup = nil }})) { groupPanel(id) }
                        } else { sourceLabel(sourceItem(id)) }
                        LevelMeter(levels:model.peakLevels,kind:.router,key:id,color:accent)
                            .frame(height:4).background(.white.opacity(0.13),in:Capsule())
                    }.frame(width:154,alignment:.leading)
                    ForEach(order,id: \.rawValue) { b in
                        tableCell(id,b).padding(.vertical,8).background(tint(b).opacity(model.settings.includes(id,b) ? 0.12 : 0.025),in:RoundedRectangle(cornerRadius:6))
                    }
                }.contentShape(Rectangle()).dropDestination(for:String.self) { items,_ -> Bool in return moveRouterRow(items,to:id) }
            }
            } }.frame(height:350)
        }.padding(22).frame(width:860).buttonStyle(PanelButton()).toggleStyle(PanelSwitch()).background(Color(red:0.105,green:0.11,blue:0.14))
    }
    private var channels: [String] { model.settings.channels(on:model.bus) }
    @State private var slotBounds: [Int:CGRect] = [:]
    @State private var moving: (id:String, bus:MixBus, point:CGPoint)?
    private func target(at point: CGPoint) -> Int? {
        slotBounds.first { $0.value.insetBy(dx:-4,dy:-7).contains(point) }?.key
    }
    private func dragHandle(_ key: String) -> some View {
        GeometryReader { geo in
            DragHandle { local, finished in
                let frame = geo.frame(in:.named("mixPanel"))
                let point = CGPoint(x:frame.minX+local.x,y:frame.minY+local.y)
                if finished {
                    defer { moving = nil }
                    guard moving?.bus == model.bus, moving?.id == key, channels.contains(key),
                          let index = target(at:point) else { return }
                    model.moveChannel(key,to:index)
                } else {
                    moving = (key,model.bus,point)
                }
            }
        }
    }
    private var mixer: some View {
        VStack(alignment:.leading,spacing:9) {
            HStack(spacing:10) { ForEach(order,id: \.rawValue) { mixTab($0) } }
            ScrollViewReader { proxy in
                HStack {
                    Button { model.toggleStems() } label: { Label("WAV",systemImage:model.capturing ? "stop.fill" : "record.circle") }
                        .tint(model.capturing ? .red : nil).disabled(!model.running || model.busy)
                        .help(g3Text("Отдельные WAV всех входов до фейдеров и mute","All inputs as separate pre-fader, pre-mute WAV files"))
                    Button { routing = true } label: { Label("Pro Router",systemImage:"tablecells") }
                    Text(g3Text("Первые 4 канала → F1–F4","First 4 channels → F1–F4")).font(.caption).foregroundStyle(.secondary)
                    if channels.count > 5 {
                        Button { withAnimation { proxy.scrollTo(channels.first ?? "",anchor:.leading) } } label: { Image(systemName:"chevron.left") }.help(g3Text("К первому каналу","First channel"))
                        Button { withAnimation { proxy.scrollTo(channels.last ?? "",anchor:.trailing) } } label: { Image(systemName:"chevron.right") }.help(g3Text("К последнему каналу","Last channel"))
                    }
                    Spacer()
                    if model.settings.solos?[model.bus.rawValue]?.isEmpty == false {
                        Button(g3Text("Снять соло","Clear solo")) { model.settings.solos?[model.bus.rawValue] = []; model.commit() }
                    }
                    Button { choosing = true } label: { Label(g3Text("Добавить канал","Add channel"),systemImage:"plus") }
                        .disabled(model.busy).popover(isPresented:$choosing) { sourceMenu(proxy) }
                }
                if channels.isEmpty {
                    Button { choosing = true } label: {
                        Label(g3Text("Добавить первый канал","Add first channel"),systemImage:"plus.circle").font(.headline)
                            .frame(maxWidth:.infinity).frame(height:245).contentShape(Rectangle())
                            .overlay(RoundedRectangle(cornerRadius:10).stroke(.secondary,style:StrokeStyle(lineWidth:1,dash:[5,5])))
                    }.buttonStyle(.plain)
                } else {
                    ScrollView(.horizontal) {
                        HStack(spacing:10) {
                            ForEach(channels,id: \.self) { key in strip(key).frame(width:min(220,max(141,channelWidth))).id(key) }
                        }.padding(.bottom,12)
                    }.id(model.bus.rawValue).frame(height:289)
                }
            }
        }
        .coordinateSpace(name:"mixPanel")
        .dropDestination(for:URL.self) { urls,_ in
            guard !model.busy else { return false }
            var accepted = false
            for url in urls where url.isFileURL && url.pathExtension.lowercased() == "app" {
                guard let id = Bundle(url:url)?.bundleIdentifier, id != Bundle.main.bundleIdentifier else { continue }
                model.icons[id] = NSWorkspace.shared.icon(forFile:url.path)
                model.addChannel(id,on:model.bus)
                accepted = true
            }
            return accepted
        }
        .onPreferenceChange(SlotBounds.self) { slotBounds = $0 }
        .overlay(alignment:.topLeading) {
            if let moving, moving.bus == model.bus {
                sourceLabel(sourceItem(moving.id)).padding(8)
                    .background(.black.opacity(0.9),in:RoundedRectangle(cornerRadius:7))
                    .overlay(RoundedRectangle(cornerRadius:7).stroke(tint(model.bus)))
                    .fixedSize().offset(x:moving.point.x+10,y:moving.point.y-42)
                    .allowsHitTesting(false)
            }
        }
    }
    private var choices: [PickerApp] {
        return model.available.filter { item in
            !item.id.isEmpty && model.settings.source(for:item.id) == item.id && !model.settings.includes(model.settings.source(for:item.id),model.bus)

        }
    }
    private func sourceItem(_ id: String) -> PickerApp {
        if let name = model.settings.strips?[id]?.name, !name.isEmpty { return PickerApp(id:id,name:name) }
        return model.available.first { $0.id == id } ?? PickerApp(id:id,name:g3targetName(id))
    }
    private func sourceLabel(_ item: PickerApp) -> some View {
        Label {
            Text(item.name).lineLimit(1).truncationMode(.tail)
        } icon: {
            if let icon = model.icons[item.id] {
                Image(nsImage:icon).renderingMode(.original).resizable().frame(width:18,height:18)
            } else {
                Image(systemName: ["mic":"mic.fill","pc2":"desktopcomputer","soundpad":"square.grid.3x3.fill"][item.id] ?? "square.grid.2x2")
            }
        }.labelStyle(.titleAndIcon)
    }
    private func sourceMenu(_ proxy: ScrollViewProxy) -> some View {
        ScrollView {
            VStack(alignment:.leading,spacing:4) {
                Text(g3Text("Добавить в ","Add to ") + title(model.bus)).bold().foregroundStyle(tint(model.bus))
                Divider()
                if choices.isEmpty { Text(g3Text("Все доступные каналы добавлены","All available channels added")) }
                ForEach(choices) { item in
                    Button {
                        choosing = false
                        model.addChannel(item.id,on:model.bus)
                        DispatchQueue.main.async { proxy.scrollTo(item.id,anchor:.trailing) }
                    } label: {
                        HStack {
                            sourceLabel(item)
                            Spacer()
                            if let group = model.settings.assignments?[item.id] { Text(group.dropFirst(4)).font(.caption) }
                            Image(systemName:"plus").foregroundStyle(.secondary)
                        }.padding(5).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }.padding(12)
        }.frame(width:255,height:340).preferredColorScheme(.dark)
    }
    private var xlrMonitor: some View {
        Toggle("Monitor", isOn: Binding(
            get: { model.hardwareMonitor == true },
            set: { model.setControl(0x2058, $0 ? 1 : 0) }
        ))
        .toggleStyle(.switch).controlSize(.small).font(.caption)
        .disabled(!model.hostActive || model.busy || model.updatingControl || model.hardwareMonitor == nil)
        .help(g3Text("Прямой мониторинг G3. Фейдер не меняет громкость прямого сигнала в наушниках.",
                     "G3 direct monitoring. The fader does not affect the direct headphone signal."))
    }

    private func strip(_ key: String) -> some View {
        let id = model.settings.source(for:key)
        let position = channels.firstIndex(of:key) ?? 0
        let hovered = moving.map { $0.id != key && target(at:$0.point) == position } ?? false
        let r = model.settings.route(id,model.bus)
        let solo = model.settings.isSolo(id,model.bus)
        let level = id.isEmpty ? 0 : Double(r.level)
        let style = model.settings.strips?[id]?.color ?? 0
        let paint = palette.indices.contains(style) ? palette[style] : Color.white
        return VStack(spacing:8) {
            HStack(spacing:5) {
                Text(position < 4 ? "F\(position+1)" : "№\(position+1)")
                    .bold().foregroundStyle(position < 4 ? tint(model.bus) : Color.secondary)
                    .help(position < 4 ? g3Text("Физический фейдер G3","Physical G3 fader") : g3Text("Только в приложении","Software only"))
                Spacer(minLength:0)
                Text("\(Int(round(level*100)))%").monospacedDigit().bold()
                Button { model.removeChannel(key) } label: {
                    Image(systemName:"xmark.circle.fill").foregroundStyle(.secondary)
                }.buttonStyle(.plain).disabled(model.busy).help(g3Text("Удалить канал из микса","Remove channel from mix"))
            }
            HStack(spacing:3) {
                Image(systemName:"line.3.horizontal").foregroundStyle(.secondary).font(.caption2)
                sourceLabel(sourceItem(key)).font(.system(size:11,weight:.medium)).minimumScaleFactor(0.82)
            }.frame(maxWidth:.infinity,alignment:.leading).frame(height:29).contentShape(Rectangle())
                .background(.white.opacity(0.065),in:RoundedRectangle(cornerRadius:5))
                .overlay(dragHandle(key))
                .help(sourceItem(key).name + g3Text(" · Перетащи, чтобы изменить порядок"," · Drag to reorder"))
            HStack(spacing:15) {
                VStack { Text("100"); Spacer(); Text("75"); Spacer(); Text("50"); Spacer(); Text("25"); Spacer(); Text("0") }.font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                ZStack {
                    Capsule().fill(.black.opacity(0.7)).frame(width:8)
                    Capsule().fill(accent.opacity(0.65)).frame(width:6,height:108*level).offset(y:54*(1-level))
                    RoundedRectangle(cornerRadius:5).fill(.linearGradient(colors:[.white,.gray],startPoint:.top,endPoint:.bottom))
                        .frame(width:42,height:22).overlay(Rectangle().fill(.black).frame(height:2)).shadow(radius:4).offset(y:54-108*level)
                }.frame(width:60,height:108).animation(reduceMotion ? nil : .linear(duration:0.045),value:level).contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance:0).onChanged { e in
                        model.setLevelFromUI(id, Float(max(0,min(1,1-e.location.y/108))))
                    }).disabled(id.isEmpty || r.muted)
                stereoMeter(id)
            }.frame(height:108).padding(.vertical,10).opacity(id.isEmpty ? 0.3 : 1)
            if id == "mic" {
                xlrMonitor
            } else {
                HStack {
                    Text("Gain").foregroundStyle(.secondary).help(g3Text("Все миксы · −48…+48 дБ","All mixes · −48…+48 dB"))
                    GainField(value: Binding(
                        get: { model.settings.route(id, model.bus).gainDB },
                        set: { model.setSourceGainDB(id, $0) }
                    )).id(id).frame(width: 44)
                    Text("dB")
                }.font(.caption).disabled(id.isEmpty)
            }
            HStack(spacing:5) {
                Button {
                    model.settings.solo(id,model.bus)
                    model.commit()
                } label: {
                    Text("S").bold().frame(width:30,height:29).background(solo ? accent : Color.white.opacity(0.09),in:RoundedRectangle(cornerRadius:7)).foregroundStyle(solo ? Color.black : Color.white)
                }.buttonStyle(.plain).help(g3Text("Solo · только этот канал в выбранном миксе","Solo · isolate in the selected mix"))
                Button { model.change(id) { $0.muted.toggle() } } label: {
                Text("M").bold()
                    .frame(maxWidth:.infinity).padding(7).background(r.muted ? Color.red : Color.white.opacity(0.09),in:RoundedRectangle(cornerRadius:7))
                }.buttonStyle(.plain).help(g3Text("Mute · отключить канал","Mute channel"))
                Button { editingStrip = sourceItem(id) } label: {
                    Image(systemName:"slider.horizontal.3").frame(width:31,height:29).background(.white.opacity(0.09),in:RoundedRectangle(cornerRadius:7))
                }.buttonStyle(.plain).help(g3Text("Настроить канал","Channel settings"))
            }
        }.padding(9).frame(maxWidth:.infinity)
            .background(RoundedRectangle(cornerRadius:13).fill(paint.opacity(style == 0 ? 0.055 : 0.18)).overlay(dragHandle(key)))
            .background(GeometryReader { geo in
                Color.clear.preference(key:SlotBounds.self,value:[position:geo.frame(in:.named("mixPanel"))])
            })
            .overlay(RoundedRectangle(cornerRadius:13).stroke(hovered ? tint(model.bus) : .clear,lineWidth:2).allowsHitTesting(false))
            .popover(isPresented:Binding(get:{!routing && selectedGroup == key},set:{if !$0 { selectedGroup = nil }})) { groupPanel(key) }
            .contextMenu {
                Button(g3Text("Настроить канал…","Channel settings…")) { editingStrip = sourceItem(id) }
                Button(r.muted ? g3Text("Включить звук","Unmute") : g3Text("Выключить звук","Mute")) { model.change(id) { $0.muted.toggle() } }
                Button(g3Text("Убрать из микса","Remove from mix")) { model.removeChannel(key) }
                Divider()
                if id == "mic" { Button("XLR · VST3") { micTab = 0; microphonePanel = true } }
                if id == "soundpad" { Button("SoundPad") { page = 3 } }
                Button("Pro Router") { routing = true }
                if MatrixSettings.channels.contains(key) { Button(g3Text("Источники канала","Channel sources")) { selectedGroup = key } }
                Button(g3Text("В начало","Move to start")) { model.moveChannel(key,to:0) }.disabled(position == 0)
                Button(g3Text("Влево","Move left")) { model.moveChannel(key,to:position-1) }.disabled(position == 0)
                Button(g3Text("Вправо","Move right")) { model.moveChannel(key,to:position+1) }.disabled(position+1 >= channels.count)
                Button(g3Text("В конец","Move to end")) { model.moveChannel(key,to:channels.count-1) }.disabled(position+1 == channels.count)
            }
    }
    private func dsp<T>(_ key: WritableKeyPath<Dynamics,T>) -> Binding<T> {
        Binding(get:{(model.settings.dynamics ?? Dynamics())[keyPath:key]},set:{x in
            var value = model.settings.dynamics ?? Dynamics()
            value[keyPath:key] = x
            model.settings.dynamics = value
            model.commit(deferSave:true)
        })
    }
    private func control(_ name:String,_ key:WritableKeyPath<Dynamics,Float>,_ range:ClosedRange<Float>) -> some View {
        HStack {
            Text(name).frame(width:150,alignment:.leading)
            Slider(value:dsp(key),in:range,step:1)
            Text(String(Int(dsp(key).wrappedValue))).frame(width:38)
        }
    }
    private var equalizer: some View {
        VStack(alignment:.leading) {
            HStack {
                Text("31 Hz – 16 kHz  ·  ±12 dB").font(.caption.monospacedDigit())
                Spacer()
                Button(g3Text("Сбросить EQ","Reset EQ")) { dsp(\.bands).wrappedValue = Array(repeating:0,count:10) }
            }
            BandGraph(bands:dsp(\.bands))
            spectrumView("mic")
            presetButtons("mic")
        }
    }
    private var dynamicsPanel: some View {
        VStack(alignment:.leading,spacing:12) {
            Toggle(g3Text("Шумовой порог","Noise gate"),isOn:Binding(get:{model.settings.gate},set:{ model.settings.gate = $0; model.commit() }))
            HStack(spacing:16) {
                TransferPlot(value:model.settings.dynamics ?? Dynamics(),gate:model.settings.gate)
                VStack(alignment:.leading,spacing:9) {
                    control(g3Text("Порог шума, дБ","Gate threshold, dB"),\.gateDB,-80 ... -15).disabled(!model.settings.gate)
                    Toggle(g3Text("Компрессор","Compressor"),isOn:dsp(\.compressor))
                    control(g3Text("Порог, дБ","Threshold, dB"),\.threshold,-48 ... 0).disabled(!dsp(\.compressor).wrappedValue)
                    control(g3Text("Сжатие, к 1","Ratio"),\.ratio,1 ... 16).disabled(!dsp(\.compressor).wrappedValue)
                    Toggle(g3Text("Лимитер","Limiter"),isOn:dsp(\.limiter))
                    control(g3Text("Потолок, дБ","Ceiling, dB"),\.ceiling,-18 ... 0).disabled(!dsp(\.limiter).wrappedValue)
                }
            }
        }
    }
    @State private var voiceSection = 0
    private var voice: some View {
        VStack(alignment: .leading, spacing: 18) {
            Picker("XLR",selection:$voiceSection) {
                Text(g3Text("Микрофон","Microphone")).tag(0)
                Text(g3Text("Эквалайзер","Equalizer")).tag(1)
                Text(g3Text("Динамика","Dynamics")).tag(2)
            }.labelsHidden().pickerStyle(.segmented)
            if voiceSection == 0 {
                settingsBlock(g3Text("Вход XLR","XLR input"),"mic.fill") {
                    VStack(alignment:.leading,spacing:9) {
                        HStack {
                            PanelChoice(title:"Monitor",selection:Binding(get:{model.hardwareMonitor.map { $0 ? 1 : 0 } ?? -1},set:{model.setControl(0x2058,$0)}),options:[(0,g3Text("Выкл","Off")),(1,g3Text("Вкл","On"))])
                            PanelChoice(title:g3Text("Шумоподавление G3","G3 noise reduction"),selection:Binding(get:{model.hardwareNoise ?? -1},set:{model.setControl(0x205e,$0)}),options:[(0,g3Text("Выкл","Off")),(1,g3Text("Слабое","Low")),(2,g3Text("Сильное","High"))],fallback:model.hardwareNoise == 3 ? "AI" : "—")
                        }.disabled(!model.hostActive || model.busy || model.updatingControl)
                        Text(model.controlMessage.isEmpty ? g3Text("Monitor отправляет в наушники прямой сигнал, в стрим и чат — обработанный XLR.","Direct Monitor replaces software mic monitoring. Stream and Chat keep processed XLR.") : model.controlMessage).font(.caption).foregroundStyle(.secondary)
                    }
                }
                settingsBlock(g3Text("Обработка голоса","Voice processing"),"waveform") {
                    HStack {
                        Toggle(g3Text("Срез ниже 80 Гц","Low cut at 80 Hz"), isOn: $model.settings.highPass)
                        Toggle(g3Text("Шумовой порог","Noise gate"), isOn: $model.settings.gate)
                    }.onChange(of: model.settings.highPass) { model.commit() }
                        .onChange(of: model.settings.gate) { model.commit() }
                    Picker(g3Text("Голос XLR","XLR pitch"), selection: Binding(get: { model.settings.voiceSemitones ?? 0 }, set: { model.settings.voiceSemitones = $0; model.commit() })) {
                        Text(g3Text("Ниже","Lower")).tag(-5)
                        Text(g3Text("Без эффекта","Natural")).tag(0)
                        Text(g3Text("Выше","Higher")).tag(5)
                    }.pickerStyle(.segmented)
                    Toggle("AI DeepFilter · 35 dB / beta 0.05", isOn: Binding(get: { model.settings.ai == true }, set: { model.setAI($0) }))
                        .disabled(!model.aiReady || model.busy)
                    Text(g3Text("AI добавляет задержку мониторинга.","AI adds monitoring latency.")).font(.caption2).foregroundStyle(.secondary)
                }
            } else if voiceSection == 1 {
                settingsBlock(g3Text("Эквалайзер","Equalizer"),"slider.vertical.3") { equalizer }
            } else {
                settingsBlock(g3Text("Динамика","Dynamics"),"waveform.path") { dynamicsPanel }
            }
        }
    }
    @State private var chainMessage = ""
    @State private var pluginFilter = ""
    @State private var managing = false
    private func exchangeChain(importing:Bool) {
        let folder = g3ConfigDir.appendingPathComponent("presets/\(model.settings.profile ?? 0)")
        do {
            if importing {
                let panel = NSOpenPanel()
                panel.message = g3Text("Выбери цепочку G3 (.g3fx) из доверенного источника","Select a trusted G3 effects chain (.g3fx)")
                guard panel.runModal() == .OK, let url = panel.url, !model.running, !model.busy else { return }
                let data = try Data(contentsOf:url,options:.mappedIfSafe)
                scan()
                let backup = folder.appendingPathComponent("backup-" + UUID().uuidString + ".g3fx")
                try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
                try StudioChain(model.settings,folder:folder).data().write(to:backup,options:.atomic)
                let (list,bypass) = try StudioChain.restore(data,installed:plugins,folder:folder)
                model.settings.inserts = list
                model.settings.bypassAll = bypass
                model.commit()
                chainMessage = g3Text("Импортировано эффектов · \(list.count). Предыдущая цепочка сохранена в ","Imported \(list.count) effects. Previous chain saved to ") + backup.path
            } else {
                let panel = NSSavePanel()
                panel.nameFieldStringValue = "G3-XLR.g3fx"
                guard panel.runModal() == .OK, let url = panel.url else { return }
                try StudioChain(model.settings,folder:folder).data().write(to:url,options:.atomic)
                chainMessage = g3Text("Цепочка сохранена","Chain saved")
            }
        } catch { chainMessage = String(describing:error) }
    }
    private var pluginManager: some View {
        VStack(alignment:.leading) {
            HStack {
                Text(g3Text("Менеджер VST3","VST3 manager")).font(.title2.bold())
                Spacer()
                Button(g3Text("Обновить","Refresh")) { scan() }
                Button(g3Text("Готово","Ready")) { managing = false }.keyboardShortcut(.defaultAction)
            }
            TextField(g3Text("Поиск по названию или пути","Search name or path"),text:$pluginFilter)
            if plugins.isEmpty { Text(g3Text("Плагины VST3 не найдены","No VST3 plug-ins found")) }
            ScrollView {
                ForEach(plugins.filter { pluginFilter.isEmpty || $0.localizedCaseInsensitiveContains(pluginFilter) },id:\.self) { path in
                    HStack {
                        VStack(alignment:.leading) {
                            Text((path as NSString).lastPathComponent).bold()
                            Text(path).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath:path)]) }
                        Button(g3Text("Добавить","Add")) { appendPlugin(path); managing = false }.disabled(chainLocked || (model.settings.inserts?.count ?? 0) >= 64 || !FileManager.default.fileExists(atPath:path))
                    }.padding(7)
                }
            }
        }.padding(20).frame(width:650,height:410)
    }
    private func appendPlugin(_ path:String) {
        guard !chainLocked, (model.settings.inserts?.count ?? 0) < 64 else { return }
        model.settings.inserts = (model.settings.inserts ?? []) + [Insert(path:path)]
        model.commit()
    }
    private var effects: some View {
        VStack(alignment:.leading,spacing:15) {
            HStack {
                Text("XLR  →  VST3  →  " + g3Text("Миксы","Mixes")).font(.headline)
                Spacer()
                Toggle(g3Text("Обход всей цепочки","Bypass all"),isOn:Binding(get:{model.settings.bypassAll == true},set:{model.settings.bypassAll = $0;model.commit()})).toggleStyle(PanelSwitch())
            }
            VStack(alignment:.leading,spacing:8) {
                HStack {
                    Button { model.toggleTake() } label: {
                        Label(model.recordingTake ? g3Text("Остановить","Stop") : g3Text("Записать XLR","Record XLR"),systemImage:model.recordingTake ? "stop.fill" : "record.circle")
                    }.disabled(!model.hostActive || model.playingTake)
                    Text(String(format:g3Text("%.1f / 600 с","%.1f / 600 s"),model.takeSeconds)).monospacedDigit()
                    Spacer()
                    Button(model.playingTake ? g3Text("Завершить","Finish") : g3Text("Прослушать","Listen")) { model.togglePreview() }
                        .disabled(!model.hostActive || model.recordingTake || model.takeSeconds == 0)
                    Button("WAV…") { model.saveWAV() }.disabled(model.takeSeconds == 0 || model.recordingTake)
                    Button(g3Text("Удалить","Delete")) { model.discardTake() }.disabled(model.takeSeconds == 0 || model.recordingTake)
                }
                Text(g3Text("Запись до эффектов и Mute. Проба с VST3 звучит только в наушниках.","Recording happens before processing and mute. Listen with saved VST3 settings in headphones while Stream and Chat stay live.")).font(.caption).foregroundStyle(.secondary)
                if !model.takeError.isEmpty { Text(model.takeError).foregroundStyle(.orange) }
            }.padding(12).background(.white.opacity(0.06),in:RoundedRectangle(cornerRadius:10))
            Text(g3Text("Перетащи эффект за номер. Для импорта и экспорта отключи микшер.","Drag an effect by its number. Disconnect to import or export.")).foregroundStyle(.secondary)
            HStack {
                Menu(g3Text("Добавить эффект","Add effect")) {
                    ForEach(plugins,id: \.self) { path in Button((path as NSString).lastPathComponent) { appendPlugin(path) } }
                    Button(g3Text("Выбрать файл…","Choose file…")) { choosePlugin() }
                }.frame(width:210).disabled((model.settings.inserts?.count ?? 0) >= 64)
                Button(g3Text("Менеджер…","Manage…")) { scan(); managing = true }.sheet(isPresented:$managing) { pluginManager }
                Button(g3Text("Импорт…","Import…")) { exchangeChain(importing:true) }.disabled(model.running)
                Button(g3Text("Экспорт…","Export…")) { exchangeChain(importing:false) }.disabled(model.running)
            }.disabled(chainLocked)
            if !chainMessage.isEmpty { Text(chainMessage).font(.caption).textSelection(.enabled) }
            let chain = model.settings.inserts ?? []
            ForEach(chain) { fx in
                EffectSlot(chain:chain,fx:fx,locked:chainLocked,save:{ list in
                    guard !chainLocked else { return }
                    model.settings.inserts = list
                    model.commit()
                }) { insertRow(fx) }
            }
            Text(model.pluginStatus).font(.caption)
        }
    }
    private var chainLocked:Bool { model.busy || model.awaitingDevice || model.playingTake || model.recordingTake }
    private func modify(_ fx:Insert,_ edit:(inout [Insert],Int)->Void) {
        var list = model.settings.inserts ?? []
        guard let i = list.firstIndex(where:{$0.id == fx.id}) else { return }
        edit(&list,i)
        model.settings.inserts = list
        model.commit()
    }
    private func insertRow(_ fx:Insert) -> some View {
        VStack {
            HStack {
                Text((fx.path as NSString).lastPathComponent).bold().lineLimit(1)
                Spacer()
                Button("↑") { modify(fx) { list,i in if i>0 { list.swapAt(i,i-1) } } }.disabled(chainLocked)
                Button("↓") { modify(fx) { list,i in if i+1<list.count { list.swapAt(i,i+1) } } }.disabled(chainLocked)
                Button(g3Text("Редактор","Editor")) { model.editor(fx.id) }.disabled(!model.running)
                Button(g3Text("Удалить","Delete")) { modify(fx) { list,i in list.remove(at:i) } }.disabled(chainLocked)
            }
            HStack {
                Toggle(g3Text("Обход","Bypass"),isOn:Binding(get:{fx.bypass},set:{ x in modify(fx) { $0[$1].bypass = x } }))
                Text(g3Text("Доля эффекта","Wet mix"))
                Slider(value:Binding(get:{fx.wet},set:{x in modify(fx){ $0[$1].wet = x }}),in:0...1)
                Text("\(Int(fx.wet*100))%")
            }
        }.padding().background(.white.opacity(0.06),in:RoundedRectangle(cornerRadius:12))
    }
    private var shortcuts: some View {
        VStack(alignment:.leading,spacing:9) {
            HStack {
                Text(g3Text("Горячие клавиши","Shortcuts")).font(.title2.bold())
                Spacer()
                Toggle(g3Text("Глобальные","Global"),isOn:Binding(get:{model.settings.globalKeys != false},set:{model.toggleGlobal($0)})).toggleStyle(.switch).disabled(model.recordingKey != nil)
            }
            Text(model.recordingKey == nil ? g3Text("Нажми на сочетание для записи. Используй ⌘, ⌥ или ⌃ вместе с клавишей.","Click a shortcut to record it. Use ⌘, ⌥ or ⌃ with another key.") : g3Text("Нажми новое сочетание. Esc отменяет запись.","Press a new shortcut. Esc cancels.")).foregroundStyle(.secondary)
            Picker(g3Text("⌥ + колесо мыши","⌥ + scroll wheel"),selection:Binding(get:{model.settings.wheelBus ?? -1},set:{model.settings.wheelBus = $0; model.commit()})) {
                Text(g3Text("Выкл","Off")).tag(-1)
                ForEach(order,id:\.rawValue) { b in Text(title(b)).tag(b.rawValue) }
            }.frame(width:320)
            if !model.hotkeyError.isEmpty { Text(model.hotkeyError).foregroundStyle(.orange) }
            ForEach(ArenaController.actions.indices,id:\.self) { i in
                if let group = [0:"SoundPad",5:g3Text("Выключение звука","Mute"),8:g3Text("Громкость миксов","Mix levels"),14:g3Text("Общие","General")][i] {
                    Text(group).font(.headline).padding(.top,6)
                }
                HStack {
                    Text(ArenaController.actions[i]).bold()
                    if i < 4 { Text(model.pad(i).name ?? (model.settings.pads[i] as NSString).lastPathComponent).foregroundStyle(.secondary).lineLimit(1) }
                    Spacer()
                    Button { model.recordShortcut(model.recordingKey == i ? nil : i) } label: {
                        Text(model.recordingKey == i ? g3Text("Запись…","Recording…") : model.shortcut(i)?.label ?? g3Text("Назначить","Assign")).frame(width:128)
                    }.tint(model.recordingKey == i ? accent : .secondary)
                    Button { model.assignShortcut(i,nil) } label: { Image(systemName:"xmark.circle") }
                        .buttonStyle(.plain).disabled(model.shortcut(i) == nil)
                }.padding(.horizontal,12).frame(height:34).background(.white.opacity(0.055),in:RoundedRectangle(cornerRadius:7))
            }
        }.onDisappear { if model.recordingKey != nil { model.recordShortcut(nil) } }
    }
    private var pads: some View {
        VStack(alignment:.leading,spacing:10) {
            if !model.padMessage.isEmpty { Text(model.padMessage).foregroundStyle(.orange) }
            LazyVGrid(columns:[GridItem(.flexible()),GridItem(.flexible())],spacing:14) {
                ForEach(0..<4,id:\.self) { i in padCard(i) }
            }
        }.toggleStyle(PanelSwitch()).buttonStyle(PanelButton()).tint(accent).confirmationDialog(g3Text("Убрать звук с пэда?","Remove sound from pad?"),isPresented:Binding(get:{removingPad != nil},set:{if !$0 { removingPad = nil }}),titleVisibility:.visible) {
            if let i = removingPad { Button(g3Text("Убрать с P","Remove from P") + String(i+1),role:.destructive) { model.removeSound(i) } }
            Button(g3Text("Отмена","Cancel"),role:.cancel) {}
        }
    }
    private func padCard(_ i:Int) -> some View {
        let empty = model.settings.pads[i].isEmpty
        let playing = model.running && model.padActivity & (1 << i) != 0
        let pad = model.pad(i)
        let color = model.settings.lights?[String(i+5)] == nil ? accent : lightTint(i+5)
        return VStack(alignment:.leading,spacing:10) {
            HStack {
                Text("P" + String(i+1)).font(.title3.bold()).foregroundStyle(color)
                TextField(g3Text("Название","Name"),text:Binding(get:{pad.name ?? (model.settings.pads[i] as NSString).lastPathComponent},set:{ x in model.setPad(i){$0.name = String(x.prefix(12))} })).textFieldStyle(.plain).disabled(empty)
                Spacer()
                Text(model.shortcut(i)?.label ?? "").font(.caption).foregroundStyle(.secondary)
                Menu {
                    Button(g3Text("Выбрать файл…","Choose file…")) { model.pick(i) }
                    Button(g3Text("Экспорт…","Export…")) { model.exportSound(i) }.disabled(empty)
                    Button(g3Text("Убрать звук","Remove sound"),role:.destructive) { removingPad = i }.disabled(empty)
                } label: { Image(systemName:"ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize()
            }
            Button {
                if empty { model.pick(i) } else { model.play(i) }
            } label: {
                ZStack {
                    Canvas { context,size in
                        let wave = pad.waveform ?? []
                        let step = size.width / CGFloat(max(1,wave.count))
                        for (n,v) in wave.enumerated() {
                            let h = max(2,CGFloat(v)*size.height)
                            let bar = CGRect(x:CGFloat(n)*step,y:(size.height-h)/2,width:step*0.68,height:h)
                            let active = playing && Double(n) < model.padProgress[i]*Double(wave.count)
                            context.fill(Path(bar),with:.color(active ? color : color.opacity(0.32)))
                        }
                    }
                    Image(systemName:empty ? "plus.circle.fill" : playing ? "stop.circle.fill" : "play.circle.fill").font(.title).foregroundStyle(color).background(.black.opacity(0.82),in:Circle()).shadow(radius:3)
                    if playing { Circle().trim(from:0,to:CGFloat(model.padProgress[i])).stroke(color,lineWidth:2).frame(width:37,height:37).rotationEffect(.degrees(-90)) }
                }.frame(height:50).background(.black.opacity(0.24),in:RoundedRectangle(cornerRadius:7))
            }.buttonStyle(.plain)
            .overlay {
                if !empty && model.settings.padMode(i) == "hold" {
                    Color.clear.contentShape(Rectangle()).gesture(DragGesture(minimumDistance:0)
                        .onChanged { _ in
                            if heldPad == nil { heldPad = i; model.play(i) }
                        }.onEnded { _ in
                            if heldPad == i { heldPad = nil; model.releasePad(i) }
                        })
                        .onDisappear { if heldPad == i { heldPad = nil; model.releasePad(i) } }
                }
            }
            HStack {
                Image(systemName:"speaker.wave.2.fill").foregroundStyle(color)
                Slider(value:Binding(get:{pad.volume},set:{x in model.setPad(i){$0.volume=x}}),in:0...1)
                Text("\(Int(pad.volume*100))%").monospacedDigit().frame(width:43)
            }.tint(color)
            HStack {
                PanelChoice(title:"",selection:Binding(get:{model.settings.padMode(i)},set:{ mode in
                    var modes = (0..<4).map { model.settings.padMode($0) }
                    modes[i] = mode
                    model.settings.padModes = modes
                    model.commit()
                }),options:[("once",g3Text("Один раз","Once")),("hold",g3Text("Удержание","Hold")),("loop",g3Text("Повтор","Loop"))])
                Toggle(g3Text("Продолжать","Resume"),isOn:Binding(get:{pad.resume == true},set:{ x in model.setPad(i){$0.resume = x} }))
            }
            HStack {
                ForEach(order,id:\.rawValue) { bus in
                    let enabled = pad.buses[bus.rawValue]
                    Button { model.setPad(i){$0.buses[bus.rawValue].toggle()} } label: {
                        Text(title(bus)).font(.caption.bold()).frame(maxWidth:.infinity).padding(.vertical,5)
                            .foregroundStyle(enabled ? tint(bus) : Color.gray)
                            .background(enabled ? tint(bus).opacity(0.16) : .white.opacity(0.04),in:RoundedRectangle(cornerRadius:6))
                    }.buttonStyle(.plain).accessibilityAddTraits(enabled ? .isSelected : [])
                }
            }
            if model.importing.contains(i) { ProgressView().controlSize(.small) }
        }.padding(12).frame(maxWidth:.infinity).background(.white.opacity(0.06),in:RoundedRectangle(cornerRadius:14))
        .disabled(model.importing.contains(i))
        .dropDestination(for:URL.self) { urls,_ in
            guard let url = urls.first, url.isFileURL else { return false }
            model.importSound(url,i)
            return true
        }
    }
    private func route(_ source: String) -> some View {
        let r = model.settings.route(source, model.bus)
        return HStack {
            Slider(value: Binding(get: { Double(model.settings.route(source, model.bus).level) }, set: { x in model.setLevelFromUI(source, Float(x)) }), in: 0...1).disabled(r.muted)
            Text("\(Int(r.level * 100))").monospacedDigit().frame(width: 28)
            Toggle("Mute", isOn: Binding(get: { model.settings.route(source, model.bus).muted }, set: { x in model.change(source) { $0.muted = x } }))
            if source == "mic" {
                xlrMonitor
            } else {
                GainField(value: Binding(
                    get: { model.settings.route(source, model.bus).gainDB },
                    set: { model.setSourceGainDB(source, $0) }
                )).id(source).frame(width: 46)
                    .help(g3Text("Усиление во всех миксах · −48…+48 дБ","Gain across all mixes · −48…+48 dB"))
                Text("dB").font(.caption)
            }
        }.disabled(source.isEmpty)
    }
}

private struct UpdatePanel: View {
    let checker: ReleaseCheck
    @AppStorage("SUEnableAutomaticChecks") private var automatic = true
    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Text("G3 Mixer " + ReleaseCheck.current).font(.title2.bold())
                Spacer()
                Button(g3Text("Проверить обновления…","Check for updates…")) { checker.check() }
            }
            Toggle(g3Text("Предлагать обновления при запуске","Check for updates on launch"),isOn:$automatic)
                .onChange(of:automatic) { _,on in checker.setAutomatic(on) }
            Text(g3Text("Установка с перезапуском микшера. Драйверы и профили сохраняются.","Updates restart the mixer and retain your drivers and profiles."))
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

extension ArenaView {
    private var palette:[Color] { [.white,.purple,.blue,.cyan,.green,.orange,.pink] }

    private func stereoMeter(_ id:String) -> some View {
        let scale = model.settings.effective(id,model.bus)
        return HStack(spacing:2) {
            Capsule().fill(.black.opacity(0.5)).frame(width:4)
            Capsule().fill(.black.opacity(0.5)).frame(width:4)
        }.frame(height:108).overlay(alignment:.bottomTrailing) {
            LevelMeter(levels:model.peakLevels,kind:.strip,key:id,scale:scale)
                .frame(width:27,height:121)
        }.help("L / R · dBFS")
    }

    private func stripBinding<T>(_ id:String,_ key:WritableKeyPath<StripOptions,T>) -> Binding<T> {
        Binding(get:{ (model.settings.strips?[id] ?? StripOptions())[keyPath:key] },set:{ value in
            var table = model.settings.strips ?? [:]
            table[id,default:StripOptions()][keyPath:key] = value
            model.settings.strips = table
            model.commit()
        })
    }

    private func channelOptions(_ id:String) -> some View {
        let config = model.settings.strips?[id] ?? StripOptions()
        return VStack(alignment:.leading,spacing:14) {
            HStack {
                sourceLabel(sourceItem(id)).font(.title2.bold())
                Spacer()
                Button(g3Text("Готово","Done")) { editingStrip = nil }.keyboardShortcut(.defaultAction)
            }
            TextField(g3Text("Имя канала","Channel name"),text:stripBinding(id,\.name))
            HStack {
                ForEach(palette.indices,id:\.self) { i in
                    Button { stripBinding(id,\.color).wrappedValue = i } label: {
                        Circle().fill(palette[i]).frame(width:24,height:24).overlay {
                            if config.color == i { Image(systemName:"checkmark").foregroundStyle(.black) }
                        }
                    }.buttonStyle(.plain)
                }
            }
            if id != "soundpad" {
                Text(g3Text("Обработка до фейдеров для всех миксов","Pre-fader processing for all mixes")).foregroundStyle(.secondary)
                Stepper(g3Text("Задержка","Delay") + " · \(config.delay) ms",value:stripBinding(id,\.delay),in:0...500)
                if id != "mic" {
                    duckControls(id,config)
                    spectrumView(id)
                    HStack {
                        ForEach(0..<10,id:\.self) { i in
                            VStack {
                                Text("\(Int(MicDSP.hz[i]))").font(.caption)
                                Slider(value:stripBinding(id,\.dynamics.bands[i]),in:-12...12,step:1)
                                    .frame(width:94).rotationEffect(.degrees(-90)).frame(width:42,height:100)
                                Text("\(Int(config.dynamics.bands[i]))").monospacedDigit()
                            }
                        }
                    }
                    Toggle(g3Text("Компрессор","Compressor"),isOn:stripBinding(id,\.dynamics.compressor))
                    HStack {
                        Text("\(Int(config.dynamics.threshold)) dB")
                        Slider(value:stripBinding(id,\.dynamics.threshold),in:-48...0,step:1)
                        Stepper("\(Int(config.dynamics.ratio))∶1",value:stripBinding(id,\.dynamics.ratio),in:1...16)
                    }.disabled(!config.dynamics.compressor)
                    Toggle(g3Text("Лимитер","Limiter") + " · −2 dB",isOn:stripBinding(id,\.dynamics.limiter))
                    if !MatrixSettings.channels.contains(id) { channelChain(id,config) }
                    presetButtons(id)
                } else {
                    Button("XLR · EQ · VST3") { editingStrip = nil; page = 4; settingsPage = 1 }
                }
            } else { Button("SoundPad") { editingStrip = nil; page = 3 } }
        }.padding(24).frame(width:560)
    }

    private var automation:some View {
        VStack(alignment:.leading,spacing:16) {
            settingsBlock(g3Text("Маршрутизация","Routing"),"arrow.triangle.branch") {
                Picker(g3Text("Отправлять на PC-2","Send to PC-2"),selection:Binding(get:{model.settings.pc2OutputSource ?? -2},set:{ value in
                    model.settings.pc2OutputSource = value == -2 ? nil : value; model.commit()
                })) {
                    Text(g3Text("Выкл","Off")).tag(-2)
                    Text("XLR · Chat").tag(-1)
                    Text(g3Text("Наушники","Headphones")).tag(0)
                    Text(g3Text("Стрим","Stream")).tag(1)
                    Text(g3Text("Чат","Chat")).tag(2)
                }
                Text(g3Text("Экспериментально. Вход PC-2 исключён. XLR следует громкости микрофона в чате.","Experimental. Excludes PC-2 input. XLR follows chat mic gain.")).font(.caption)
            }
            settingsBlock(g3Text("Подсветка","Lighting"),"lightbulb") {
                Toggle(g3Text("Яркость G3 по уровню наушников","Follow headphone level with G3 brightness"),isOn:Binding(get:{model.settings.reactive == true},set:{ on in
                    model.settings.reactive = on
                    if on { model.settings.breathing = false; model.settings.brightness = model.settings.brightness ?? 80 }
                    model.commit()
                }))
            }
            settingsBlock(g3Text("Автосмена профиля","Profile switching"),"rectangle.stack") {
                HStack {
                    Text(g3Text("При запуске приложения","On app launch")).bold()
                    Spacer()
                    Button(g3Text("Выбрать приложение…","Choose app…")) {
                        let p = NSOpenPanel(); p.allowedContentTypes = [.applicationBundle]
                        if p.runModal() == .OK, let url = p.url, let id = Bundle(url:url)?.bundleIdentifier { model.rules[id] = model.settings.profile ?? 0 }
                    }
                }
                ForEach(model.rules.keys.sorted(),id:\.self) { id in
                    HStack {
                        Text(g3targetName(id))
                        Spacer()
                        Picker("",selection:Binding(get:{model.rules[id] ?? 0},set:{model.rules[id] = $0})) {
                            Text(g3Text("Обычный","Default")).tag(0)
                            Text(g3Text("Игры","Gaming")).tag(1)
                            Text(g3Text("Стрим","Stream")).tag(2)
                        }.frame(width:170)
                        Button { model.rules[id] = nil } label: { Image(systemName:"minus.circle") }
                    }
                }
            }
            HStack {
                Link(g3Text("Обновление прошивки · инструкция Maono","Firmware upgrade · Maono guide"),destination:URL(string:"https://faq.maono.com/docs/G3-Software-User-Guide")!)
                Spacer()
                Link(g3Text("Сообщить об ошибке","Report issue"),destination:URL(string:"https://github.com/mainpatrul/G3Mixer/issues/new/choose")!)
            }
        }
    }
}

extension ArenaView {
    private func spectrumView(_ id:String) -> some View {
        LevelMeter(levels:model.peakLevels,kind:.spectrum,key:id)
            .frame(height:65).background(.black.opacity(0.25),in:RoundedRectangle(cornerRadius:8))
            .help(g3Text("Спектр после обработки · 31 Гц – 16 кГц","Post-FX spectrum · 31 Hz – 16 kHz"))
            .onAppear { model.focusSpectrum(id) }.onDisappear { model.focusSpectrum(nil) }
    }
    private func duckControls(_ id:String,_ config:StripOptions) -> some View {
        VStack(alignment:.leading,spacing:7) {
            Toggle(g3Text("Ducking · приглушать при голосе XLR","Ducking · lower when XLR is active"),isOn:Binding(get:{config.ducks},set:{ on in
                if on && config.duck == 0 { stripBinding(id,\.duck).wrappedValue = 12 }
                stripBinding(id,\.duckEnabled).wrappedValue = on
            }))
            if config.ducks {
                Stepper(g3Text("Приглушение","Reduction") + " · −\(config.duck) dB",value:stripBinding(id,\.duck),in:1...30)
                timing(id,\.sensitivity,g3Text("Порог","Threshold"),-32,-60 ... -10,"dB")
                timing(id,\.attackMS,g3Text("Атака","Attack"),10,1...250,"ms")
                timing(id,\.releaseMS,g3Text("Восстановление","Release"),180,20...2000,"ms")
            }
        }
    }
    private func timing(_ id:String,_ key:WritableKeyPath<StripOptions,Int?>,_ label:String,_ fallback:Int,_ range:ClosedRange<Int>,_ unit:String) -> some View {
        let field = stripBinding(id,key)
        return HStack {
            Text(label).frame(width:135,alignment:.leading)
            Slider(value:Binding(get:{Double(field.wrappedValue ?? fallback)},set:{field.wrappedValue = Int($0)}),in:Double(range.lowerBound)...Double(range.upperBound),step:1)
            Text("\(field.wrappedValue ?? fallback) \(unit)").monospacedDigit().frame(width:80)
        }
    }
    private func changeFX(_ id:String,_ update:(inout [Insert])->Void) {
        var item = model.settings.strips?[id] ?? StripOptions()
        var list = item.effects
        update(&list)
        item.plugin = nil; item.chain = list
        var table = model.settings.strips ?? [:]
        table[id] = item
        model.settings.strips = table; model.commit()
    }
    private func channelChain(_ id:String,_ config:StripOptions) -> some View {
        VStack(alignment:.leading,spacing:7) {
            HStack {
                Text("VST3").bold()
                Spacer()
                Menu(g3Text("Добавить эффект","Add effect")) {
                    ForEach(plugins,id:\.self) { path in
                        Button(URL(fileURLWithPath:path).lastPathComponent) { changeFX(id) { $0.append(Insert(path:path)) } }
                    }
                }.disabled(chainLocked || config.effects.count >= 64)
            }
            ForEach(config.effects) { fx in
                EffectSlot(chain:config.effects,fx:fx,locked:chainLocked,save:{ reordered in
                    if !chainLocked { changeFX(id) { $0 = reordered } }
                }) {
                    HStack {
                        Button { changeFX(id) { list in if let i = list.firstIndex(where:{$0.id == fx.id}) { list[i].bypass.toggle() } } }
                        label: { Image(systemName:fx.bypass ? "pause.circle" : "power.circle.fill") }
                        Text(URL(fileURLWithPath:fx.path).deletingPathExtension().lastPathComponent).lineLimit(1)
                        Slider(value:Binding(get:{fx.wet},set:{ x in changeFX(id) { list in if let i = list.firstIndex(where:{$0.id == fx.id}) { list[i].wet = x } } }),in:0...1).frame(width:95)
                        Text("\(Int(fx.wet*100))%").monospacedDigit()
                        Button(g3Text("Редактор","Editor")) { model.editor(fx.id) }.disabled(!model.running)
                        Button("↑") { changeFX(id) { list in if let i = list.firstIndex(where:{$0.id == fx.id}), i > 0 { list.swapAt(i,i-1) } } }.disabled(chainLocked)
                        Button("−") { changeFX(id) { $0.removeAll { $0.id == fx.id } } }.disabled(chainLocked)
                    }
                }
            }
            Text(g3Text("Для добавления и удаления плагинов отключи микшер.","Disconnect to add or remove plug-ins.")).font(.caption)
        }
    }
    private func presetButtons(_ id:String) -> some View {
        VStack(alignment:.leading) {
            HStack {
                Button(g3Text("Сохранить обработку…","Save processing…")) { transferPreset(id,false) }
                Button(g3Text("Загрузить обработку…","Load processing…")) { transferPreset(id,true) }
            }.disabled(model.running || model.busy || model.awaitingDevice)
            if !presetNote.isEmpty { Text(presetNote).font(.caption) }
        }
    }
    private func transferPreset(_ id:String,_ importing:Bool) {
        let folder = g3ConfigDir.appendingPathComponent("presets/\(model.settings.profile ?? 0)")
        do {
            if importing {
                let panel = NSOpenPanel()
                guard panel.runModal() == .OK, let url = panel.url, !model.running, !model.busy else { return }
                guard (try url.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? Int.max) <= 68*1024*1024 else { throw MatrixError.message("Preset exceeds 68 MB") }
                scan()
                let p = try PropertyListDecoder().decode(ProcessingPreset.self,from:Data(contentsOf:url))
                model.settings = try p.applying(to:model.settings,id:id,installed:plugins,folder:folder)
                model.commit()
            } else {
                let panel = NSSavePanel(); panel.nameFieldStringValue = "G3.g3fx"
                guard panel.runModal() == .OK, let url = panel.url else { return }
                let preset = try ProcessingPreset(model.settings,id:id,folder:folder)
                try PropertyListEncoder().encode(preset).write(to:url,options:.atomic)
            }
            presetNote = g3Text("Готово","Done")
        } catch { presetNote = String(describing:error) }
    }
}
