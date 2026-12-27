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
        let special: [UInt16:String] = [36:"↩",49:"Пробел",48:"⇥",51:"⌫",123:"←",124:"→",125:"↓",126:"↑"]
        let name = special[event.keyCode] ?? event.charactersIgnoringModifiers?.uppercased() ?? ""
        guard !name.isEmpty else { return nil }
        self.init(code:UInt32(event.keyCode),flags:flags,label:label+name)
    }
}

final class ArenaController: ObservableObject {
    @Published var settings = MatrixSettings.load()
    var bus: MixBus { settings.monitorBus }
    @Published var running = false
    @Published var status = "Микшер остановлен"
    @Published var peaks: [String: Float] = [:]
    var slots: [String] { settings.layout(bus) }
    private(set) var icons: [String:NSImage] = [:]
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
    private let hid = G3HID()
    private var positionTimer: Timer?
    private var saveTimer: Timer?
    private var timer: Timer?
    private var displayTimer: DispatchSourceTimer?
    private var desiredDisplay: [(UInt16, UInt16)] = []
    @Published var pluginStatus = ""
    @Published var displayWarning = ""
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
            hotkeyError = "Сочетание уже назначено другому пэду"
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
    static let actions = ["P1","P2","P3","P4","Остановить все звуки","Mute · Стрим","Mute · Чат","Mute · Наушники","Стрим −5%","Стрим +5%","Чат −5%","Чат +5%","Наушники −5%","Наушники +5%","Показать или скрыть окно","Обход VST3"]
    func shortcut(_ i: Int) -> MixerShortcut? {
        if let keys = settings.shortcuts { return keys[i] }
        let digits = [18,19,20,21,23,22,26,28,25]
        guard i < 4, (1...9).contains(pad(i).key) else { return nil }
        return MixerShortcut(code:UInt32(digits[pad(i).key-1]),flags:UInt32(cmdKey|optionKey),label:"⌘⌥" + String(pad(i).key))
    }
    func assignShortcut(_ i:Int, _ key:MixerShortcut?) {
        var map = Dictionary(uniqueKeysWithValues:Self.actions.indices.compactMap { n in shortcut(n).map { (n,$0) } })
        if let key, map.contains(where:{ $0.key != i && $0.value.matches(key) }) {
            hotkeyError = "Сочетание уже занято в микшере"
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
            guard let key = MixerShortcut(event) else { hotkeyError = "Нажми ⌘, ⌥ или ⌃ вместе с клавишей"; return nil }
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
            else { hotkeyError = "macOS не зарегистрировала " + key.label }
        }
    }
    func switchProfile(_ index: Int) {
        guard importing.isEmpty, !busy, !awaitingDevice, index != (settings.profile ?? 0) else { return }
        let existed = FileManager.default.fileExists(atPath: MatrixSettings.profileURL(index).path)
        settings.save()
        var next = existed ? MatrixSettings.load(index) : settings
        next.profile = index
        let restart = running
        running = false
        recordingKey = nil
        discardTake()
        settings = next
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
    @Published var hardwareMonitor: Bool?
    @Published var hardwareNoise: Int?
    @Published var updatingControl = false
    @Published var controlMessage = ""
    private var pendingControl: (UInt16,Int)?
    private var controlCycle = 0
    func setControl(_ address:UInt16,_ value:Int) {
        guard connected, hostActive, running, !updatingControl, !busy,
              (address == 0x2058 && (0...1).contains(value)) || (address == 0x205e && (0...2).contains(value)) else { return }
        updatingControl = true
        controlMessage = "Ожидаю ответ G3…"
        controlCycle += 1
        let token = controlCycle
        queue.async {
            do {
                guard let host = self.host else { throw MatrixError.message("G3 отключена") }
                try host.control(address,UInt16(value))
                DispatchQueue.main.async {
                    guard self.controlCycle == token else { return }
                    self.pendingControl = (address,value)
                    self.hid.refreshControl(address)
                    DispatchQueue.main.asyncAfter(deadline:.now()+0.55) {
                        guard self.controlCycle == token, self.pendingControl != nil else { return }
                        self.pendingControl = nil
                        self.updatingControl = false
                        self.controlMessage = "Команда принята, но G3 не вернула состояние."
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
    private func readHardware() {
        physical = Array(repeating:nil,count:4)
        firmware = ""
        deviceLights.removeAll()
        hardwareMonitor = nil
        hardwareNoise = nil
        controlCycle += 1; pendingControl = nil; updatingControl = false; controlMessage = ""
        let detected = !connected && hid.isConnected
        connected = hid.isConnected
        if !connected {
            offerConnection = false
        } else if detected && !asleep && !running && !wantsMixer && !awaitingDevice {
            offerConnection = true
        }
        if connected && !asleep { hid.requestVersion(); hid.requestState() }
    }
    private func suspendMixer() {
        recoveryID += 1
        readHardware()
        guard wantsMixer else { return }
        awaitingDevice = true
        running = false
        busy = true
        queue.async {
            let warning = self.stopConfigured()
            DispatchQueue.main.async {
                self.running = false; self.busy = false; self.hostActive = false
                self.status = warning ?? "Ожидаю подключения G3…"
            }
        }
    }
    private func wakeNow() {
        guard !asleep else { return }
        readHardware()
        guard wantsMixer, awaitingDevice else { return }
        recoveryID += 1
        let cycle = recoveryID
        retries = 0
        func retry() {
            guard self.recoveryID == cycle, !self.asleep, self.wantsMixer, !self.running else { return }
            self.retries += 1
            let names = Set(matrixDevices().compactMap(g3deviceName))
            if self.awaitingDevice && !self.busy && self.settings.canResume(connected:self.hid.isConnected,devices:names) {
                self.start(recovering:true)
            }
            if self.retries < 30 {
                DispatchQueue.main.asyncAfter(deadline:.now()+1) { retry() }
            } else if !self.busy {
                self.status = "G3 не готова. Ожидаю повторного подключения."
            }
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+0.85) { retry() }
    }
    func cancelRecovery() {
        recoveryID += 1
        wantsMixer = false
        awaitingDevice = false
        status = "Автозапуск отменён"
    }
    private func refreshDisplay() {
        let state = settings.displayState(bus)
        let brightness = settings.brightness, breathing = settings.breathing == true
        let pads = settings.padLights(playing:0)
        queue.async { self.padDisplay = pads; self.desiredDisplay = state; self.brightness = brightness; self.breathing = breathing }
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
            guard let name = g3deviceName(device), ["G3 Chat","G3 Stream"].contains(name) else { return nil }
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
            if breathing, let brightness { try? host.syncNext([(0x2023,UInt16(clamping:brightness))]) }
            do { try host.restore() } catch { warning = "Возврат direct path не подтверждён: \(error)" }
        }
        host = nil; backendHostEnabled = false
        engine.stop()
        DispatchQueue.main.async { self.recordingTake = false; self.playingTake = false }
        return warning
    }
    private func startConfigured(_ value: MatrixSettings) throws {
        if let warning = stopConfigured() { throw MatrixError.message(warning) }
        do {
            try engine.start(value, monitor: true)
            if value.ai == true { try engine.configureAI(true, library: aiLibrary, model: aiModel) }
            let deadline = ProcessInfo.processInfo.systemUptime + 3
            var healthy = false
            while ProcessInfo.processInfo.systemUptime < deadline {
                let stats = engine.stats()
                if stats.0 >= 3 && stats.1 == 0 { healthy = true; break }
                Thread.sleep(forTimeInterval: 0.02)
            }
            guard healthy else { throw MatrixError.message("Нет стабильных PCM callbacks; direct path не переключён") }
            let client = try G3HostClient()
            host = client
            try client.enter()
            if value.useRouter == true && value.automaticOutput == true { try client.routeDefault() }
            engine.allowMonitorOutput(true)
            backendHostEnabled = true
            heartbeatCallbacks = 0
        } catch { _ = stopConfigured(); throw error }
    }

    func setup() {
        guard !started else { return }; started = true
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
                    self.controlMessage = value == wanted ? "" : "G3 вернула другое значение. Показано состояние устройства."
                }
            }
        }
        hid.onConnect = { [weak self] in self?.wakeNow() }
        hid.onDisconnect = { [weak self] in self?.suspendMixer() }
        hid.start()
        let poll = Timer(timeInterval:0.04, repeats:true) { [weak self] _ in
            guard let self, !self.asleep, self.connected else { return }
            self.hid.pollPosition()
        }
        positionTimer = poll
        RunLoop.main.add(poll, forMode:.common)
        bindKeys()
        let meter = Timer(timeInterval: 0.065, repeats: true) { [weak self] _ in
            guard let self, self.running else { return }
            self.queue.async {
                let peaks = self.engine.stats().2
                let active = self.engine.playingPads()
                let progress = self.engine.padProgress()
                let take = self.engine.takeStatus()
                DispatchQueue.main.async {
                    self.peaks = peaks
                    if self.recordingTake != take.recording { self.recordingTake = take.recording }
                    if self.playingTake != take.playing {
                        self.playingTake = take.playing
                        if !take.playing { self.queue.async { if !self.engine.takeStatus().playing { self.engine.endAudition() } } }
                    }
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
                DispatchQueue.main.async { self.running = false; self.hostActive = false; self.status = warning ?? String(describing: error) }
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
                let scale = self.breathing ? 0.62 + 0.38 * sin(t*1.57) : 1
                state.append((0x2023, UInt16(Double(min(100,max(0,level)))*scale)))
            }
            do { try self.host?.syncNext(state) }
            catch { DispatchQueue.main.async { self.displayWarning = String(describing: error) } }
        }
        display.resume(); displayTimer = display
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.refresh()
            if self.awaitingDevice && self.retries >= 30 && !self.busy && !self.asleep &&
                self.settings.canResume(connected:self.hid.isConnected, devices:Set(matrixDevices().compactMap(g3deviceName))) {
                self.status = "Устройства готовы. Отмени ожидание и нажми «Подключить» для повтора."
            }
            let shouldRun = self.running && !self.asleep
            let current = self.settings
            self.queue.async {
                if shouldRun {
                    let signature = self.audioFingerprint(current)
                    if signature != self.fingerprint || !self.engine.refreshTapClients() {
                        do { try self.startConfigured(current); self.fingerprint = signature; self.lastCallbacks = 0; self.stalls = 0 }
                        catch { _ = self.stopConfigured(); DispatchQueue.main.async { self.running = false; self.hostActive = false; self.busy = false; self.status = String(describing: error) }; return }
                    }
                }
                let stats = self.engine.renderHealth()
                let plugin = self.engine.vstStatus
                DispatchQueue.main.async { self.pluginStatus = plugin }
                if shouldRun {
                    self.stalls = stats.0 == self.lastCallbacks ? self.stalls + 1 : 0
                    self.lastCallbacks = stats.0
                    if self.stalls >= 2 || !self.engine.isAlive || stats.1 > 0 {
                        let warning = self.stopConfigured()
                        DispatchQueue.main.async { self.running = false; self.hostActive = false; self.status = warning ?? "Аудиопоток остановлен. Проверь подключение G3 и нажми «Подключить»." }
                        return
                    }
                }
                DispatchQueue.main.async {
                    if !self.running { self.peaks = [:] }
                    if self.running {
                        self.status = "Кнопка Mode меняет активный микс."
                    }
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
        let ready = FileManager.default.fileExists(atPath: aiLibrary)
        if aiReady != ready { aiReady = ready }
        let names = matrixDevices().compactMap(g3deviceName)
        if routerInstalled != names.contains("G3 Router") { routerInstalled = names.contains("G3 Router") }
        let endpoints = ["G3 Stream", "G3 Chat"].map { "\($0): \(names.contains($0) ? "есть" : "не установлен")" }.joined(separator: " · ")
        if self.endpoints != endpoints { self.endpoints = endpoints }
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
        if self.available != available { self.available = available }
    }
    func start(recovering: Bool = false) {
        guard !running, !busy, !asleep else { return }
        dismissConnection()
        if !recovering { recoveryID += 1; awaitingDevice = false; wantsMixer = true }
        if settings.useRouter == true && !routerInstalled && !recovering {
            cancelRecovery()
            status = "Установи G3 Router или отключи его в «Приложениях»"
            return
        }
        if !recovering && !settings.canResume(connected:hid.isConnected,devices:Set(matrixDevices().compactMap(g3deviceName))) {
            wantsMixer = true
            awaitingDevice = true
            status = "Ожидаю подключения G3 и аудиоустройств…"
            wakeNow()
            return
        }
        let cycle = recoveryID
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            awaitingDevice = false
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self, self.recoveryID == cycle else { return }
                    if granted { self.start(recovering:recovering) }
                    else { self.cancelRecovery(); self.status = "Нужен доступ к микрофону для G3/PC-2" }
                }
            }
            return
        }
        if settings.useRouter == true && !settings.routerFits {
            cancelRecovery()
            status = "Нет свободной стереопары G3 Router. Объедини приложения в группу."
            return
        }
        let value = settings
        wantsMixer = true
        awaitingDevice = false
        busy = true
        status = recovering ? "Восстанавливаю микшер…" : "Запускаю микшер…"
        refreshDisplay()
        queue.async {
            do {
                self.lastCallbacks = 0; self.stalls = 0
                self.fingerprint = self.audioFingerprint(value)
                try self.startConfigured(value)
                DispatchQueue.main.async {
                    guard cycle == self.recoveryID else { return }
                    self.running = true; self.busy = false; self.hostActive = true
                    self.awaitingDevice = false; self.displayWarning = ""
                    self.status = "G3 подключена"
                }
            } catch {
                _ = self.stopConfigured()
                DispatchQueue.main.async {
                    guard cycle == self.recoveryID else { return }
                    self.busy = false; self.status = String(describing:error)
                    self.running = false; self.hostActive = false
                    self.awaitingDevice = recovering
                    self.wantsMixer = recovering
                }
            }
        }
    }
    func stop() {
        guard !busy else { return }
        cancelRecovery()
        running = false; busy = true
        queue.async {
            let warning = self.stopConfigured()
            DispatchQueue.main.async { self.busy = false; self.hostActive = false; self.status = warning ?? "Микшер отключён" }
        }
    }
    func shutdown() {
        observers.forEach { NotificationCenter.default.removeObserver($0); NSWorkspace.shared.notificationCenter.removeObserver($0) }
        for monitor in [keyMonitor,wheelMonitor,outsideWheel].compactMap({$0}) { NSEvent.removeMonitor(monitor) }
        positionTimer?.invalidate()
        if saveTimer != nil { saveTimer?.invalidate(); settings.save() }
        meters?.invalidate()
        hotkeys.forEach { UnregisterEventHotKey($0) }
        if let eventHandler { RemoveEventHandler(eventHandler) }
        timer?.invalidate(); displayTimer?.cancel(); heartbeatTimer?.cancel(); queue.sync { _ = stopConfigured() } }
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
        guard next.useRouter != true || next.routerFits else { displayWarning = "Все пары G3 Router заняты. Объедини приложения в группу."; return }
        settings = next
        if displayWarning.hasPrefix("Все пары") { displayWarning = "" }
        commit()
    }
    func removeChannel(_ id: String) {
        guard !busy else { return }
        if displayWarning.hasPrefix("Все пары") { displayWarning = "" }
        settings.removeChannel(id,on:bus)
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
    private func commit(deferSave: Bool, inputsChanged: Bool = false) {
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
        guard next.useRouter != true || next.routerFits else { displayWarning = "Все пары G3 Router заняты."; return }
        settings = next
        if displayWarning.hasPrefix("Все пары") { displayWarning = "" }
        if old != settings.source(for:id) {
            for b in MixBus.allCases where !settings.includes(old,b) { settings.solos?[b.rawValue]?.remove(old) }
        }
        commit()
    }
    func releasePad(_ i:Int) { queue.async { self.engine.releasePad(i) } }
    func stopPads() { queue.async { self.engine.stopPads() } }
    func play(_ i: Int) {
        let path = settings.pads[i]
        guard running else { status = "Сначала нажми «Подключить»"; return }
        guard !path.isEmpty else { return }
        guard MixBus.allCases.contains(where:{settings.includes(settings.source(for:"soundpad"),$0)}) else {
            padMessage = "Добавь SoundPad в микс или назначь ему канал в «Приложениях»."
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
                case let .failure(error): self.padMessage = "Ошибка импорта · " + String(describing:error)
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
    private func handle(_ event: G3Event) {
        guard !asleep, !awaitingDevice else { return }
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
            case .noise: hid.refreshControl(0x205e)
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

struct ArenaView: View {
    @ObservedObject var model: ArenaController
    init(model: ArenaController = ArenaController()) { self.model = model }
    @AppStorage("g3.background") private var background = false
    @State private var launchStatus = SMAppService.mainApp.status
    @State private var launchError = ""
    @Environment(\.openWindow) private var openWindow
    @State private var filterText = ""
    @State private var selectedGroup: String?
    @State private var settingsPage = 0
    @State private var page = 0
    @State private var choosing = false
    @State private var heldPad: Int?
    @State private var removingPad: Int?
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
    private let ringNames = ["Динамика 1","Динамика 2","Динамика 3",
        "Постоянный · оранжевый","Постоянный · зелёный","Постоянный · фиолетовый","Постоянный · красный",
        "Дыхание · оранжевый","Дыхание · зелёный","Дыхание · фиолетовый","Дыхание · красный"]
    private var softwareSettings: some View {
        VStack(alignment:.leading,spacing:16) {
            Text("G3 Mixer").font(.title2.bold())
            Toggle("Оставлять микшер в строке меню после закрытия окна",isOn:$background)
            Text("Миксы, кнопки и фейдеры продолжат работать. Чтобы полностью выйти, выбери «Завершить G3 Mixer» в строке меню.").foregroundStyle(.secondary)
            Divider()
            Toggle("Открывать при входе в macOS",isOn:Binding(get:{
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
                Button("Разрешить в настройках macOS") { SMAppService.openSystemSettingsLoginItems() }
            }
            if !launchError.isEmpty { Text(launchError).foregroundStyle(.orange) }
        }.onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) { _ in
            launchStatus = SMAppService.mainApp.status
        }
    }
    private var hardwareLights: some View {
        VStack(alignment:.leading,spacing:9) {
            Picker("Световое кольцо",selection:Binding(get:{model.settings.ringEffect ?? -2},set:{ value in
                model.settings.ringEffect = value == -2 ? nil : value
                if value >= -1 { model.settings.breathing = false }
                model.commit()
            })) {
                Text("Не менять").tag(-2)
                Text("Выключить").tag(-1)
                ForEach(ringNames.indices,id: \.self) { i in Text(ringNames[i]).tag(i) }
            }.frame(width:415)
            Picker("Monitor и NR в выключенном состоянии",selection:Binding(get:{model.settings.inactiveKeyColor ?? -1},set:{ value in
                model.settings.inactiveKeyColor = value < 0 ? nil : value
                model.commit()
            })) {
                Text("Не менять").tag(-1)
                Text("Погасить").tag(0)
                Text("Белый").tag(1)
            }.frame(width:505)
            Toggle("Показывать состояние SoundPad на кнопках G3",isOn:Binding(get:{model.settings.syncPadLights == true},set:{ value in
                model.settings.syncPadLights = value
                model.commit()
            }))
        }
    }
    private var lights: some View {
        VStack(alignment: .leading, spacing: 7) {
            if model.connected {
                HStack {
                    Text(model.firmware.isEmpty ? "Версии G3 не получены" : model.firmware).font(.callout.monospacedDigit()).textSelection(.enabled)
                    Spacer()
                    Button("Взять цвета G3") {
                        model.settings.importLighting(model.deviceLights)
                        model.commit()
                    }.disabled(model.deviceLights.isEmpty || model.busy)
                    .help("Скопировать доступные значения подсветки при подключении в профиль")
                }
            }
            HStack {
                Text("Яркость")
                Slider(value: Binding(get: { Double(model.settings.brightness ?? 80) }, set: { model.settings.brightness = Int($0); model.commit() }), in: 0...100).frame(width: 210)
                Text(model.settings.brightness.map { "\($0)%" } ?? "Как на G3")
                Toggle("Пульсация яркости с Mac", isOn: Binding(get: { model.settings.breathing == true }, set: {
                    model.settings.breathing = $0
                    if model.settings.brightness == nil { model.settings.brightness = 80 }
                    model.commit()
                }))
            }
            hardwareLights
            Text("Палитра G3").font(.title2.bold())
            Text("Цвет отправляется при работающем микшере. Прочерк оставляет текущий цвет устройства.").font(.callout).foregroundStyle(.secondary)
            ForEach(0..<9, id: \.self) { i in
                HStack(spacing: 17) {
                    Text(i < 5 ? ["Стрим","Наушники","Чат","Mute","Звук включён"][i] : "Пэд \(i-4)").frame(width: 110, alignment: .leading)
                    ForEach(MatrixSettings.palette(i), id: \.self) { n in
                        swatch(i, n)
                    }
                    Button("—") {
                        model.settings.lights?.removeValue(forKey: String(i))
                        model.commit()
                    }.help("Больше не менять эту зону")
                }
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
        }.buttonStyle(.plain).accessibilityLabel("Цвет \(n+1)")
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
            Picker("Канал",selection:Binding(get:{model.settings.assignments?[id] ?? ""},set:{model.setGroup(id,$0)})) {
                Text("Без группы").tag("")
                ForEach(MatrixSettings.channels,id:\.self) { Text(String($0.dropFirst(4))).tag($0) }
            }.labelsHidden().frame(width:140)
            Slider(value:Binding(get:{model.settings.inputLevel(id)},set:{model.setInput(id,$0)}),in:0...1,step:0.01)
                .frame(width:136).disabled(!active).accessibilityLabel("Вход " + item.name)
            Text(active ? "\(Int((model.settings.inputLevel(id)*100).rounded()))%" : "—")
                .monospacedDigit().frame(width:45,alignment:.trailing)
        }.padding(.horizontal,10).frame(height:38)
            .background(.white.opacity(group.isEmpty ? 0.025 : 0.075),in:RoundedRectangle(cornerRadius:7))
            .disabled(model.busy)
    }
    private var groups: some View {
        VStack(alignment:.leading,spacing:10) {
            Text("Маршрутизация приложений").font(.title2.bold())
            Toggle("Использовать устройство G3 Router",isOn:Binding(get:{model.settings.useRouter == true},set:{model.settings.useRouter = $0;model.commit()}))
                .disabled(model.running || model.busy || model.awaitingDevice || (!model.routerInstalled && model.settings.useRouter != true))
            if !model.routerInstalled { Text("Драйвер G3 Router не установлен").font(.caption).foregroundStyle(.secondary) }
            if model.settings.useRouter == true {
                Toggle("При подключении временно выбрать G3 Router выходом macOS",isOn:Binding(get:{model.settings.automaticOutput == true},set:{ on in
                    model.settings.automaticOutput = on
                    if on { model.addChannel("mix.System",on:.headphone) }
                    model.commit()
                })).disabled(model.running || model.busy)
            }
            Text(model.settings.useRouter == true ? "System принимает остальные приложения. Для отдельных приложений и групп доступны ещё пять стереопар." : "Громкость входа действует во всех миксах до фейдера канала.")
                .font(.callout).foregroundStyle(.secondary)
            TextField("Найти приложение или источник",text:$filterText).textFieldStyle(.roundedBorder)
            HStack {
                Text("Источник"); Spacer()
                Text("Канал").frame(width:140,alignment:.leading)
                Text("Громкость входа").frame(width:195,alignment:.trailing)
            }.font(.caption.bold()).foregroundStyle(.secondary).padding(.horizontal,10)
            LazyVStack(spacing:4) {
                ForEach(applications.filter { filterText.isEmpty || $0.name.localizedCaseInsensitiveContains(filterText) }) { item in inputRow(item) }
            }
        }
    }
    private func groupPanel(_ id: String) -> some View {
        VStack(alignment:.leading) {
            Text("Источники · " + String(id.dropFirst(4))).font(.headline)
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
                if model.recordingTake { Label("Запись XLR",systemImage:"record.circle").foregroundStyle(.red) }
                Text("G3 MIXER").font(.headline.bold())
                Picker("Профиль", selection: Binding(get: { model.settings.profile ?? 0 }, set: model.switchProfile)) {
                    Text("Обычный").tag(0)
                    Text("Игры").tag(1)
                    Text("Стрим").tag(2)
                }.frame(width: 200).disabled(model.busy || model.awaitingDevice || !model.importing.isEmpty)
                Spacer()
                Circle().fill(model.running ? accent : .gray).frame(width: 8, height: 8)
                Text(model.running ? "G3 подключена" : model.connected ? "G3 обнаружена" : "Нет USB").font(.callout)
                Button(model.running ? "Отключить" : model.awaitingDevice ? "Отменить ожидание" : "Подключить") {
                    if model.running { model.stop() }
                    else if model.awaitingDevice { model.cancelRecovery() }
                    else { model.start() }
                }
                    .buttonStyle(.borderedProminent).disabled(model.busy)
            }
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 8) {
                    nav(0,"Микшер","slider.vertical.3")
                    nav(1,"Приложения","square.grid.2x2")
                    nav(3,"SoundPad","square.grid.3x3")
                    nav(6,"Горячие клавиши","keyboard")
                    nav(4,"Настройки","gearshape")
                    Spacer()
                    if page == 0 { quickPads }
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
                            Button("Остановить все") { model.stopPads() }.disabled(!model.running)
                        }
                        pads
                    case 4:
                        Picker("Настройки",selection:$settingsPage) {
                            Text("Устройство").tag(0)
                            Text("Приложение").tag(3)
                            Text("Микрофон").tag(1)
                            Text("VST3").tag(2)
                        }.labelsHidden().pickerStyle(.segmented)
                        if settingsPage == 0 { lights }
                        else if settingsPage == 3 { softwareSettings }
                        else if settingsPage == 1 { voice }
                        else { effects }
                    default: mixer
                    }
                }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 485).background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 18))
            }.frame(height:485)
            HStack(spacing: 22) {
                meter("XLR", "mic")
                meter("PC-2", "pc2")
                meter("Stream", "return:Stream")
                meter("Chat", "return:Chat")
            }
            Text(model.displayWarning.isEmpty ? model.status : model.displayWarning).font(.callout).textSelection(.enabled)
            HStack {
                Text(model.endpoints)
                Spacer()
                if model.connected {
                    Text("G3  " + model.physical.enumerated().map { "F" + String($0.offset+1) + " " + ($0.element.map(String.init) ?? "—") }.joined(separator:"   "))
                    Text("Monitor " + (model.hardwareMonitor.map { $0 ? "вкл" : "выкл" } ?? "—"))
                } else { Text("G3 · нет USB") }
            }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }.padding(20).frame(width: 1000)
            .background(Color(red: 0.065, green: 0.075, blue: 0.105))
            .disabled(model.offerConnection && !routing && !choosing)
            .overlay {
                if model.offerConnection && !routing && !choosing { connectionPrompt }
            }
            .preferredColorScheme(.dark).tint(accent)
            .sheet(isPresented:$microphonePanel) {
                VStack {
                    HStack {
                        Picker("XLR",selection:$micTab) { Text("Микрофон").tag(0); Text("VST3").tag(1) }.pickerStyle(.segmented)
                        Button("Готово") { microphonePanel = false }.keyboardShortcut(.defaultAction)
                    }
                    ScrollView { if micTab == 0 { voice } else { effects } }
                }.padding(20).frame(width:770,height:560)
            }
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
                            Text("Обнаружена по USB").foregroundStyle(.secondary)
                        }
                    }
                }
                Text("Подключить G3 к микшеру?").font(.headline)
                Text("В наушниках зазвучит микс «" + title(model.bus) + "».")
                    .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                HStack(spacing:12) {
                    Spacer()
                    Button("Позже") { model.dismissConnection() }.keyboardShortcut(.cancelAction)
                    Button("Подключить") { model.acceptConnection() }
                        .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(model.busy)
                }.controlSize(.large)
            }.padding(24).frame(width:390)
                .background(Color(red:0.15,green:0.16,blue:0.20),in:RoundedRectangle(cornerRadius:18))
                .overlay(RoundedRectangle(cornerRadius:18).stroke(.white.opacity(0.10)))
                .shadow(color:.black.opacity(0.35),radius:24,y:12)
        }
    }
    private func meter(_ name: String, _ key: String) -> some View {
        let level = max(0, min(1, model.peaks[key] ?? 0))
        return VStack(alignment: .leading) {
            Text(name).font(.caption.bold())
            ProgressView(value: Double(level.squareRoot())).tint(accent)
        }
    }
    private func title(_ bus: MixBus) -> String {
        ["Наушники","Стрим","Чат"][bus.rawValue]
    }
    private func nav(_ index: Int, _ name: String, _ symbol: String) -> some View {
        Button { page = index } label: {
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
                    }.buttonStyle(.plain).help("Связать общие каналы со стримом")
                }
                Text("\(Int((r.level*100).rounded()))%").monospacedDigit()
                Button { model.master(b) { $0.muted.toggle() } } label: {
                    Image(systemName:r.muted ? "speaker.slash.fill" : "speaker.wave.2.fill").foregroundStyle(r.muted ? Color.red : Color.secondary)
                }.buttonStyle(.plain).help("Mute · " + title(b))
            }
            Slider(value:Binding(get:{r.level},set:{ x in model.master(b){ $0.level=x } }),in:0...1).controlSize(.small).tint(color)
            VStack(spacing:2) {
                ForEach(["L","R"],id:\.self) { side in
                    let level = model.peaks[b.title.lowercased()+side] ?? 0
                    let db = 20 * log10(max(0.000001,Double(level)))
                    GeometryReader { geo in
                        Capsule().fill(.white.opacity(0.1))
                        Capsule().fill(db >= 0 ? Color.red : db >= -6 ? .yellow : color)
                            .frame(width:geo.size.width*min(1,max(0,(db+60)/60)))
                    }.frame(height:4).help(side + String(format:" %.1f dBFS",db))
                }
            }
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
                Button { model.stopPads() } label: { Image(systemName:"stop.fill") }.buttonStyle(.plain).help("Остановить все")
            }
            ForEach(0..<4,id:\.self) { i in
                let empty = model.settings.pads[i].isEmpty
                let name = model.pad(i).name ?? (model.settings.pads[i] as NSString).lastPathComponent
                Button { if empty { model.pick(i) } else { model.play(i) } } label: {
                    HStack {
                        Text("P\(i+1)").bold().foregroundStyle(accent)
                        Text(empty ? "Добавить" : name).lineLimit(1).truncationMode(.middle)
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
            }
        }.font(.caption)
    }
    @State private var microphonePanel = false
    @State private var micTab = 0
    private var tableSources: [String] {
        var ids = ["mic","pc2","soundpad"].filter { model.settings.source(for:$0) == $0 } + MatrixSettings.channels
        for slot in model.settings.allSlots where !slot.isEmpty {
            let id = model.settings.source(for:slot)
            if !ids.contains(id) { ids.append(id) }
        }
        return ids
    }
    @ViewBuilder private func tableCell(_ id: String, _ b: MixBus) -> some View {
        let r = model.settings.route(id,b)
        if !model.settings.includes(id,b) {
            Button("+ Добавить") { model.addChannel(id,on:b) }.frame(width:190).disabled(model.busy)
        } else {
        HStack {
            Button { model.edit(id,b) { $0.muted.toggle() } } label: {
                Image(systemName:r.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
            }.buttonStyle(.plain)
            Slider(value:Binding(get:{r.level},set:{x in model.edit(id,b){$0.level=x}}),in:0...1).disabled(r.muted)
            Text("\(Int(r.level*100))").frame(width:30)
        }.tint(tint(b)).frame(width:190)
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
            routingMessage = "Сохранено в " + url.lastPathComponent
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
                    throw MatrixError.message("Слишком большой файл маршрутов")
                }
                data = try Data(contentsOf:url)
            }
            guard !model.running, !model.busy, !model.awaitingDevice else { return }
            let next = try model.settings.applyingRouting(data)
            let dialog = NSAlert()
            dialog.messageText = reset ? "Сбросить маршруты профиля?" : "Заменить маршруты профиля?"
            dialog.informativeText = "Изменятся каналы, уровни и назначения приложений. Эффекты, звуки и сочетания останутся прежними. Текущие маршруты сохранятся в резервной копии."
            dialog.addButton(withTitle:"Отмена")
            dialog.addButton(withTitle:reset ? "Сбросить" : "Импортировать")
            guard dialog.runModal() == .alertSecondButtonReturn, !model.running, !model.busy, !model.awaitingDevice else { return }
            let folder = g3ConfigDir.appendingPathComponent("RoutingBackups")
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
            let backup = folder.appendingPathComponent("routes-" + UUID().uuidString + ".json")
            try MixerRouting(model.settings).data().write(to:backup,options:.atomic)
            model.settings = next
            model.commit()
            routingMessage = "Маршруты обновлены. Копия в ~/.config/g3d/RoutingBackups"
        } catch { routingMessage = String(describing:error) }
    }
    private var routerTable: some View {
        VStack(alignment:.leading,spacing:14) {
            HStack {
                Text("Pro Router").font(.title2.bold())
                Button("Экспорт…") { exportRoutes() }
                Button("Импорт…") { changeRoutes(reset:false) }.disabled(model.running || model.busy || model.awaitingDevice)
                Button("Сбросить…") { changeRoutes(reset:true) }.disabled(model.running || model.busy || model.awaitingDevice)
                Button { NSWorkspace.shared.open(g3ConfigDir.appendingPathComponent("RoutingBackups")) } label: { Image(systemName:"folder") }.help("Резервные копии")
                Spacer()
                Button("Готово") { routing = false }.keyboardShortcut(.defaultAction)
            }
            if !routingMessage.isEmpty { Text(routingMessage).font(.caption).textSelection(.enabled) }
            if model.running { Text("Для импорта и сброса отключи микшер.").font(.caption) }
            Text("При связи громкость и Mute общих каналов копируются из стрима и следуют за ним.").foregroundStyle(.secondary)
            HStack {
                Text("Источник").frame(width:154,alignment:.leading)
                ForEach(order,id: \.rawValue) { b in
                    HStack {
                        Text(title(b)).foregroundStyle(tint(b)).bold()
                        if b != .stream {
                            Toggle("Связать",isOn:Binding(get:{model.settings.links?[b.rawValue] == true},set:{on in
                                model.settings.setLink(b,enabled:on)
                                model.commit()
                            })).controlSize(.small)
                        }
                    }.frame(width:190)
                }
            }
            ScrollView { VStack(spacing:10) { ForEach(tableSources,id: \.self) { id in
                HStack {
                    VStack(alignment:.leading,spacing:4) {
                        if MatrixSettings.channels.contains(id) {
                            Button { selectedGroup = id } label: { HStack { sourceLabel(sourceItem(id)); Image(systemName:"chevron.down") } }
                                .buttonStyle(.plain)
                                .popover(isPresented:Binding(get:{selectedGroup == id},set:{if !$0 { selectedGroup = nil }})) { groupPanel(id) }
                        } else { sourceLabel(sourceItem(id)) }
                        ProgressView(value:Double(min(1,model.peaks[id] ?? 0))).tint(accent).controlSize(.mini)
                    }.frame(width:154,alignment:.leading)
                    ForEach(order,id: \.rawValue) { b in
                        tableCell(id,b).padding(.vertical,8).background(tint(b).opacity(model.settings.includes(id,b) ? 0.12 : 0.025),in:RoundedRectangle(cornerRadius:6))
                    }
                }
            }
            } }.frame(height:350)
        }.padding(22).frame(width:830)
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
                    Button { routing = true } label: { Label("Pro Router",systemImage:"tablecells") }
                    Text("Первые 4 канала → F1–F4").font(.caption).foregroundStyle(.secondary)
                    if channels.count > 5 {
                        Button { withAnimation { proxy.scrollTo(channels.first ?? "",anchor:.leading) } } label: { Image(systemName:"chevron.left") }.help("К первому каналу")
                        Button { withAnimation { proxy.scrollTo(channels.last ?? "",anchor:.trailing) } } label: { Image(systemName:"chevron.right") }.help("К последнему каналу")
                    }
                    Spacer()
                    if model.settings.solos?[model.bus.rawValue]?.isEmpty == false {
                        Button("Снять соло") { model.settings.solos?[model.bus.rawValue] = []; model.commit() }
                    }
                    Button { choosing = true } label: { Label("Добавить канал",systemImage:"plus") }
                        .disabled(model.busy).popover(isPresented:$choosing) { sourceMenu(proxy) }
                }
                if channels.isEmpty {
                    Button { choosing = true } label: {
                        Label("Добавить первый канал",systemImage:"plus.circle").font(.headline)
                            .frame(maxWidth:.infinity).frame(height:245).contentShape(Rectangle())
                            .overlay(RoundedRectangle(cornerRadius:10).stroke(.secondary,style:StrokeStyle(lineWidth:1,dash:[5,5])))
                    }.buttonStyle(.plain)
                } else {
                    ScrollView(.horizontal) {
                        HStack(spacing:10) {
                            ForEach(channels,id: \.self) { key in strip(key).frame(width:141).id(key) }
                        }.padding(.bottom,12)
                    }.id(model.bus.rawValue).frame(height:289)
                }
            }
        }
        .coordinateSpace(name:"mixPanel")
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
        model.available.first { $0.id == id } ?? PickerApp(id:id,name:g3targetName(id))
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
                Text("Добавить в " + title(model.bus)).bold().foregroundStyle(tint(model.bus))
                Divider()
                if choices.isEmpty { Text("Все доступные каналы добавлены") }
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
    private func strip(_ key: String) -> some View {
        let id = model.settings.source(for:key)
        let position = channels.firstIndex(of:key) ?? 0
        let hovered = moving.map { $0.id != key && target(at:$0.point) == position } ?? false
        let r = model.settings.route(id,model.bus)
        let solo = model.settings.isSolo(id,model.bus)
        let level = id.isEmpty ? 0 : Double(r.level)
        let peak = Double(max(0,min(1,(model.peaks[id] ?? 0)*model.settings.effective(id,model.bus)))).squareRoot()
        return VStack(spacing:8) {
            HStack(spacing:5) {
                Text(position < 4 ? "F\(position+1)" : "№\(position+1)")
                    .bold().foregroundStyle(position < 4 ? tint(model.bus) : Color.secondary)
                    .help(position < 4 ? "Физический фейдер G3" : "Только в приложении")
                Spacer(minLength:0)
                Text("\(Int(round(level*100)))%").monospacedDigit().bold()
                Button { model.removeChannel(key) } label: {
                    Image(systemName:"xmark.circle.fill").foregroundStyle(.secondary)
                }.buttonStyle(.plain).disabled(model.busy).help("Удалить канал из микса")
            }
            HStack(spacing:3) {
                Image(systemName:"line.3.horizontal").foregroundStyle(.secondary).font(.caption2)
                sourceLabel(sourceItem(key)).font(.system(size:11,weight:.medium)).minimumScaleFactor(0.82)
            }.frame(maxWidth:.infinity,alignment:.leading).frame(height:29).contentShape(Rectangle())
                .background(.white.opacity(0.065),in:RoundedRectangle(cornerRadius:5))
                .overlay(dragHandle(key))
                .help(sourceItem(key).name + " · Перетащи, чтобы изменить порядок")
            HStack(spacing:15) {
                VStack { Text("100"); Spacer(); Text("75"); Spacer(); Text("50"); Spacer(); Text("25"); Spacer(); Text("0") }.font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                ZStack {
                    Capsule().fill(.black.opacity(0.7)).frame(width:8)
                    Capsule().fill(accent.opacity(0.65)).frame(width:6,height:108*level).offset(y:54*(1-level))
                    RoundedRectangle(cornerRadius:5).fill(.linearGradient(colors:[.white,.gray],startPoint:.top,endPoint:.bottom))
                        .frame(width:42,height:22).overlay(Rectangle().fill(.black).frame(height:2)).shadow(radius:4).offset(y:54-108*level)
                }.frame(width:60,height:108).contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance:0).onChanged { e in
                        model.setLevelFromUI(id, Float(max(0,min(1,1-e.location.y/108))))
                    }).disabled(id.isEmpty || r.muted)
                ZStack(alignment:.bottom) {
                    Capsule().fill(.black.opacity(0.5))
                    Capsule().fill(.green).frame(height:108*peak)
                }.frame(width:7,height:108)
            }.frame(height:108).padding(.vertical,10).opacity(id.isEmpty ? 0.3 : 1)
            HStack {
                Text("Gain").foregroundStyle(.secondary)
                TextField("dB",value:Binding(get:{r.gainDB},set:{model.setSourceGainDB(id,$0)}),format:.number).frame(width:44)
                Text("dB")
            }.font(.caption).disabled(id.isEmpty)
            HStack(spacing:5) {
                Button {
                    model.settings.solo(id,model.bus)
                    model.commit()
                } label: {
                    Text("S").bold().frame(width:30,height:29).background(solo ? accent : Color.white.opacity(0.09),in:RoundedRectangle(cornerRadius:7)).foregroundStyle(solo ? Color.black : Color.white)
                }.buttonStyle(.plain).help("Solo · только этот канал в выбранном миксе")
                Button { model.change(id) { $0.muted.toggle() } } label: {
                Text("M").bold()
                    .frame(maxWidth:.infinity).padding(7).background(r.muted ? Color.red : Color.white.opacity(0.09),in:RoundedRectangle(cornerRadius:7))
                }.buttonStyle(.plain).help("Mute · отключить канал")
                Button { if id == "mic" { micTab = 0; microphonePanel = true } else if id == "soundpad" { page = 3 } else if MatrixSettings.channels.contains(id) { selectedGroup = id } else { routing = true } } label: {
                    Image(systemName:"slider.horizontal.3").frame(width:31,height:29).background(.white.opacity(0.09),in:RoundedRectangle(cornerRadius:7))
                }.buttonStyle(.plain).help("Настроить канал")
            }
        }.padding(9).frame(maxWidth:.infinity)
            .background(RoundedRectangle(cornerRadius:13).fill(.white.opacity(0.055)).overlay(dragHandle(key)))
            .background(GeometryReader { geo in
                Color.clear.preference(key:SlotBounds.self,value:[position:geo.frame(in:.named("mixPanel"))])
            })
            .overlay(RoundedRectangle(cornerRadius:13).stroke(hovered ? tint(model.bus) : .clear,lineWidth:2).allowsHitTesting(false))
            .popover(isPresented:Binding(get:{!routing && selectedGroup == key},set:{if !$0 { selectedGroup = nil }})) { groupPanel(key) }
            .contextMenu {
                if MatrixSettings.channels.contains(key) { Button("Источники канала") { selectedGroup = key } }
                Button("В начало") { model.moveChannel(key,to:0) }.disabled(position == 0)
                Button("Влево") { model.moveChannel(key,to:position-1) }.disabled(position == 0)
                Button("Вправо") { model.moveChannel(key,to:position+1) }.disabled(position+1 >= channels.count)
                Button("В конец") { model.moveChannel(key,to:channels.count-1) }.disabled(position+1 == channels.count)
            }
    }
    private func dsp<T>(_ key: WritableKeyPath<Dynamics,T>) -> Binding<T> {
        Binding(get:{(model.settings.dynamics ?? Dynamics())[keyPath:key]},set:{x in
            var value = model.settings.dynamics ?? Dynamics()
            value[keyPath:key] = x
            model.settings.dynamics = value
            model.commit()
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
                Text("Эквалайзер · дБ").font(.headline)
                Spacer()
                Button("Сбросить EQ") { dsp(\.bands).wrappedValue = Array(repeating:0,count:10) }
            }
            HStack {
                ForEach(0..<10,id: \.self) { i in
                    VStack {
                        Text(String(Int(dsp(\.bands).wrappedValue[i]))).monospacedDigit()
                        Slider(value:dsp(\.bands)[i],in:-12...12,step:1).frame(width:110).rotationEffect(.degrees(-90)).frame(width:50,height:116)
                        Text(String(Int(MicDSP.hz[i])))
                    }.font(.caption).frame(maxWidth:.infinity)
                }
            }
            control("Порог шума, дБ",\.gateDB,-80 ... -15).disabled(!model.settings.gate)
            Toggle("Компрессор",isOn:dsp(\.compressor))
            control("Порог, дБ",\.threshold,-48 ... 0).disabled(!dsp(\.compressor).wrappedValue)
            control("Сжатие, к 1",\.ratio,1 ... 16).disabled(!dsp(\.compressor).wrappedValue)
            Toggle("Лимитер",isOn:dsp(\.limiter))
            control("Потолок, дБ",\.ceiling,-18 ... 0).disabled(!dsp(\.limiter).wrappedValue)
        }
    }
    private var voice: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Микрофон XLR").font(.title2.bold())
            VStack(alignment:.leading,spacing:9) {
                HStack {
                    Picker("Monitor",selection:Binding(get:{model.hardwareMonitor.map { $0 ? 1 : 0 } ?? -1},set:{model.setControl(0x2058,$0)})) {
                        Text("—").tag(-1).disabled(true)
                        Text("Выкл").tag(0)
                        Text("Вкл").tag(1)
                    }
                    Picker("Шумоподавление G3",selection:Binding(get:{model.hardwareNoise ?? -1},set:{model.setControl(0x205e,$0)})) {
                        Text("—").tag(-1).disabled(true)
                        Text("Выкл").tag(0)
                        Text("Слабое").tag(1)
                        Text("Сильное").tag(2)
                        Text("AI").tag(3).disabled(true)
                    }
                }.disabled(!model.hostActive || model.busy || model.updatingControl)
                Text(model.controlMessage.isEmpty ? "Аппаратный Monitor идёт напрямую в наушники. При одновременном прослушивании XLR через микшер голос может дублироваться." : model.controlMessage).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Toggle("Срез ниже 80 Гц", isOn: $model.settings.highPass)
                Toggle("Шумовой порог", isOn: $model.settings.gate)
            }.onChange(of: model.settings.highPass) { model.commit() }
                .onChange(of: model.settings.gate) { model.commit() }
            Picker("Голос XLR", selection: Binding(get: { model.settings.voiceSemitones ?? 0 }, set: { model.settings.voiceSemitones = $0; model.commit() })) {
                Text("Ниже").tag(-5)
                Text("Без эффекта").tag(0)
                Text("Выше").tag(5)
            }.pickerStyle(.segmented)
            Toggle("AI DeepFilter · 35 dB / beta 0.05", isOn: Binding(get: { model.settings.ai == true }, set: { model.setAI($0) }))
                .disabled(!model.aiReady || model.busy)
            Text("AI работает в отдельном потоке с дополнительным буфером; качество речи и сквозная задержка ещё требуют проверки.").font(.caption2).foregroundStyle(.secondary)
            Divider()
            equalizer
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
                panel.message = "Выбери цепочку G3 (.g3fx) из доверенного источника"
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
                chainMessage = "Импортировано эффектов · \(list.count). Предыдущая цепочка сохранена в " + backup.path
            } else {
                let panel = NSSavePanel()
                panel.nameFieldStringValue = "G3-XLR.g3fx"
                guard panel.runModal() == .OK, let url = panel.url else { return }
                try StudioChain(model.settings,folder:folder).data().write(to:url,options:.atomic)
                chainMessage = "Цепочка сохранена"
            }
        } catch { chainMessage = String(describing:error) }
    }
    private var pluginManager: some View {
        VStack(alignment:.leading) {
            HStack {
                Text("Менеджер VST3").font(.title2.bold())
                Spacer()
                Button("Обновить") { scan() }
                Button("Готово") { managing = false }.keyboardShortcut(.defaultAction)
            }
            TextField("Поиск по названию или пути",text:$pluginFilter)
            if plugins.isEmpty { Text("Плагины VST3 не найдены") }
            ScrollView {
                ForEach(plugins.filter { pluginFilter.isEmpty || $0.localizedCaseInsensitiveContains(pluginFilter) },id:\.self) { path in
                    HStack {
                        VStack(alignment:.leading) {
                            Text((path as NSString).lastPathComponent).bold()
                            Text(path).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath:path)]) }
                        Button("Добавить") { appendPlugin(path); managing = false }.disabled(model.running || model.busy || !FileManager.default.fileExists(atPath:path))
                    }.padding(7)
                }
            }
        }.padding(20).frame(width:650,height:410)
    }
    private func appendPlugin(_ path:String) {
        model.settings.inserts = (model.settings.inserts ?? []) + [Insert(path:path)]
        model.commit()
    }
    private var effects: some View {
        VStack(alignment:.leading,spacing:15) {
            HStack {
                Text("Цепочка XLR · VST3").font(.title2.bold())
                Spacer()
                Toggle("Обход всей цепочки",isOn:Binding(get:{model.settings.bypassAll == true},set:{model.settings.bypassAll = $0;model.commit()})).toggleStyle(.switch)
            }
            VStack(alignment:.leading,spacing:8) {
                HStack {
                    Button { model.toggleTake() } label: {
                        Label(model.recordingTake ? "Остановить" : "Записать XLR",systemImage:model.recordingTake ? "stop.fill" : "record.circle")
                    }.disabled(!model.hostActive || model.playingTake)
                    Text(String(format:"%.1f / 600 с",model.takeSeconds)).monospacedDigit()
                    Spacer()
                    Button(model.playingTake ? "Завершить" : "Прослушать") { model.togglePreview() }
                        .disabled(!model.hostActive || model.recordingTake || model.takeSeconds == 0)
                    Button("WAV…") { model.saveWAV() }.disabled(model.takeSeconds == 0 || model.recordingTake)
                    Button("Удалить") { model.discardTake() }.disabled(model.takeSeconds == 0 || model.recordingTake)
                }
                Text("Запись до обработки и Mute. При прослушивании в наушниках звучит проба с сохранёнными настройками VST3. Стрим и чат продолжают получать живой микс.").font(.caption).foregroundStyle(.secondary)
                if !model.takeError.isEmpty { Text(model.takeError).foregroundStyle(.orange) }
            }.padding(12).background(.white.opacity(0.06),in:RoundedRectangle(cornerRadius:10))
            Text("Добавляй и перемещай эффекты при остановленном микшере. После запуска открой редактор. Настройки сохраняются в профиле.").foregroundStyle(.secondary)
            HStack {
                Menu("Добавить эффект") {
                    ForEach(plugins,id: \.self) { path in Button((path as NSString).lastPathComponent) { appendPlugin(path) } }
                    Button("Выбрать файл…") { choosePlugin() }
                }.frame(width:210)
                Button("Менеджер…") { scan(); managing = true }.sheet(isPresented:$managing) { pluginManager }
                Button("Импорт…") { exchangeChain(importing:true) }
                Button("Экспорт…") { exchangeChain(importing:false) }
            }.disabled(model.running || model.busy || model.awaitingDevice)
            if !chainMessage.isEmpty { Text(chainMessage).font(.caption).textSelection(.enabled) }
            ForEach(model.settings.inserts ?? []) { fx in insertRow(fx) }
            Text(model.pluginStatus).font(.caption)
        }
    }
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
                Text((fx.path as NSString).lastPathComponent).bold()
                Spacer()
                Button("↑") { modify(fx) { list,i in if i>0 { list.swapAt(i,i-1) } } }.disabled(model.running || model.busy)
                Button("↓") { modify(fx) { list,i in if i+1<list.count { list.swapAt(i,i+1) } } }.disabled(model.running || model.busy)
                Button("Редактор") { model.editor(fx.id) }.disabled(!model.running)
                Button("Удалить") { modify(fx) { list,i in list.remove(at:i) } }.disabled(model.running || model.busy)
            }
            HStack {
                Toggle("Обход",isOn:Binding(get:{fx.bypass},set:{ x in modify(fx) { $0[$1].bypass = x } }))
                Text("Доля эффекта")
                Slider(value:Binding(get:{fx.wet},set:{x in modify(fx){ $0[$1].wet = x }}),in:0...1)
                Text("\(Int(fx.wet*100))%")
            }
        }.padding().background(.white.opacity(0.06),in:RoundedRectangle(cornerRadius:12))
    }
    private var shortcuts: some View {
        VStack(alignment:.leading,spacing:9) {
            HStack {
                Text("Горячие клавиши").font(.title2.bold())
                Spacer()
                Toggle("Глобальные",isOn:Binding(get:{model.settings.globalKeys != false},set:{model.toggleGlobal($0)})).toggleStyle(.switch).disabled(model.recordingKey != nil)
            }
            Text(model.recordingKey == nil ? "Нажми на сочетание для записи. Используй ⌘, ⌥ или ⌃ вместе с клавишей." : "Нажми новое сочетание. Esc отменяет запись.").foregroundStyle(.secondary)
            Picker("⌥ + колесо мыши",selection:Binding(get:{model.settings.wheelBus ?? -1},set:{model.settings.wheelBus = $0; model.commit()})) {
                Text("Выкл").tag(-1)
                ForEach(order,id:\.rawValue) { b in Text(title(b)).tag(b.rawValue) }
            }.frame(width:320)
            if !model.hotkeyError.isEmpty { Text(model.hotkeyError).foregroundStyle(.orange) }
            ForEach(ArenaController.actions.indices,id:\.self) { i in
                if let group = [0:"SoundPad",5:"Выключение звука",8:"Громкость миксов",14:"Общие"][i] {
                    Text(group).font(.headline).padding(.top,6)
                }
                HStack {
                    Text(ArenaController.actions[i]).bold()
                    if i < 4 { Text(model.pad(i).name ?? (model.settings.pads[i] as NSString).lastPathComponent).foregroundStyle(.secondary).lineLimit(1) }
                    Spacer()
                    Button { model.recordShortcut(model.recordingKey == i ? nil : i) } label: {
                        Text(model.recordingKey == i ? "Запись…" : model.shortcut(i)?.label ?? "Назначить").frame(width:128)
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
            HStack(alignment:.top,spacing:10) {
                ForEach(0..<4,id:\.self) { i in padCard(i) }
            }
        }.confirmationDialog("Убрать звук с пэда?",isPresented:Binding(get:{removingPad != nil},set:{if !$0 { removingPad = nil }}),titleVisibility:.visible) {
            if let i = removingPad { Button("Убрать с P" + String(i+1),role:.destructive) { model.removeSound(i) } }
            Button("Отмена",role:.cancel) {}
        }
    }
    private func padCard(_ i:Int) -> some View {
        let empty = model.settings.pads[i].isEmpty
        let playing = model.running && model.padActivity & (1 << i) != 0
        let pad = model.pad(i)
        return VStack(alignment:.leading,spacing:10) {
            HStack {
                Text("P" + String(i+1)).bold().foregroundStyle(accent)
                Spacer()
                Text(model.shortcut(i)?.label ?? "").font(.caption).foregroundStyle(.secondary)
                Menu {
                    Button("Выбрать файл…") { model.pick(i) }
                    Button("Экспорт…") { model.exportSound(i) }.disabled(empty)
                    Button("Убрать звук",role:.destructive) { removingPad = i }.disabled(empty)
                } label: { Image(systemName:"ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize()
            }
            TextField("Название",text:Binding(get:{pad.name ?? (model.settings.pads[i] as NSString).lastPathComponent},set:{ x in model.setPad(i){$0.name = String(x.prefix(12))} })).disabled(empty)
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
                            context.fill(Path(bar),with:.color(active ? accent : .white.opacity(0.25)))
                        }
                    }
                    Image(systemName:empty ? "plus.circle.fill" : playing ? "stop.circle.fill" : "play.circle.fill").font(.title).foregroundStyle(accent).shadow(radius:3)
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
            Slider(value:Binding(get:{pad.volume},set:{x in model.setPad(i){$0.volume=x}}),in:0...1)
            Picker("Режим",selection:Binding(get:{model.settings.padMode(i)},set:{ mode in
                var modes = (0..<4).map { model.settings.padMode($0) }
                modes[i] = mode
                model.settings.padModes = modes
                model.commit()
            })) {
                Text("Один раз").tag("once")
                Text("Удержание").tag("hold")
                Text("Повтор").tag("loop")
            }.labelsHidden()
            Toggle("Продолжать",isOn:Binding(get:{pad.resume == true},set:{ x in model.setPad(i){$0.resume = x} }))
            Divider()
            ForEach(MixBus.allCases,id:\.rawValue) { bus in
                Toggle(title(bus),isOn:Binding(get:{model.pad(i).buses[bus.rawValue]},set:{x in model.setPad(i){$0.buses[bus.rawValue]=x}}))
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
            TextField("dB", value: Binding(get: { model.settings.route(source, model.bus).gainDB }, set: { model.setSourceGainDB(source, $0) }), format: .number).frame(width: 46)
                .help("Усиление только на выбранной вкладке")
            Text("dB").font(.caption)
        }.disabled(source.isEmpty)
    }
}
