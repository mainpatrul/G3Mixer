import SwiftUI
import AppKit

@main
struct G3MixerApp: App {
    @NSApplicationDelegateAdaptor(G3AppDelegate.self) private var delegate
    @StateObject private var model = ArenaController()
    var body: some Scene {
        Window("G3 Mixer", id: "matrix") { ArenaView(model:model) }
            .windowResizability(.contentSize)
        MenuBarExtra("G3 Mixer",systemImage:"slider.vertical.3") {
            MixerMenu(model:model)
        }.menuBarExtraStyle(.window)
    }
}

final class G3AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !UserDefaults.standard.bool(forKey:"g3.background")
    }
}

struct MixerMenu: View {
    @ObservedObject var model: ArenaController
    @AppStorage("g3.language") private var language = "ru"
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        VStack(alignment:.leading,spacing:9) {
        Text(model.connected ? (model.running ? g3Text("G3 · Микшер работает","G3 · Mixer running") : g3Text("G3 обнаружена","G3 detected")) : g3Text("G3 · Нет USB","G3 · No USB"))
        Button(g3Text("Открыть G3 Mixer","Open G3 Mixer")) {
            openWindow(id:"matrix")
            NSApp.unhide(nil)
            NSApp.activate(ignoringOtherApps:true)
        }
        Button(model.running ? g3Text("Отключить","Disconnect") : model.awaitingDevice ? g3Text("Отменить ожидание","Stop waiting") : g3Text("Подключить","Connect")) {
            if model.running { model.stop() }
            else if model.awaitingDevice { model.cancelRecovery() }
            else { model.start() }
        }.disabled(model.busy || (!model.connected && !model.awaitingDevice))
        if model.recordingTake { Button(g3Text("Остановить запись XLR","Stop XLR recording")) { model.toggleTake() } }
        if model.playingTake { Button(g3Text("Завершить прослушивание","Stop playback")) { model.togglePreview() } }
        Divider()
        Picker(g3Text("Профиль","Profile"),selection:Binding(get:{model.settings.profile ?? 0},set:model.switchProfile)) {
            Text(g3Text("Обычный","Default")).tag(0)
            Text(g3Text("Игры","Gaming")).tag(1)
            Text(g3Text("Стрим","Stream")).tag(2)
        }.disabled(model.busy || model.awaitingDevice || !model.importing.isEmpty)
        Picker(g3Text("Активный микс","Active mix"),selection:Binding(get:{model.bus},set:model.select)) {
            Text(g3Text("Наушники","Headphones")).tag(MixBus.headphone)
            Text(g3Text("Стрим","Stream")).tag(MixBus.stream)
            Text(g3Text("Чат","Chat")).tag(MixBus.chat)
        }.disabled(model.busy)
        Text(g3Text("Громкость","Volume") + " · " + String(Int((model.settings.master(model.bus).level*100).rounded())) + "%")
        ForEach(model.slots.filter { !$0.isEmpty },id:\.self) { key in
            let id = model.settings.source(for:key)
            let name = model.settings.strips?[id]?.name ?? ""
            let muted = model.settings.route(id,model.bus).muted
            HStack {
                Text(name.isEmpty ? g3targetName(id) : name).lineLimit(1).frame(width:110,alignment:.leading)
                Slider(value:Binding(get:{model.settings.route(id,model.bus).level},set:{model.setLevelFromUI(id,$0)}),in:0...1)
                Button { model.change(id) { $0.muted.toggle() } } label: { Image(systemName:muted ? "speaker.slash.fill" : "speaker.wave.2") }
            }.disabled(model.busy)
        }
        HStack {
        ForEach([-5,5],id:\.self) { change in
            Button(change < 0 ? "−5%" : "+5%") {
                model.master(model.bus) { $0.level = min(1,max(0,$0.level+Float(change)/100)) }
            }.disabled(model.busy)
        }
        }
        Toggle(g3Text("Без звука · активный микс","Mute active mix"),isOn:Binding(get:{model.settings.master(model.bus).muted},set:{ on in model.master(model.bus){$0.muted = on} })).disabled(model.busy)
        Divider()
        Button(g3Text("Проверить обновления…","Check for updates…")) { model.updates.check() }
        Button(g3Text("Завершить G3 Mixer","Quit G3 Mixer")) { NSApp.terminate(nil) }.keyboardShortcut("q")
        }.padding().frame(width:340)
    }
}
