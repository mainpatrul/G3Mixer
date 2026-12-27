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
        }
    }
}

final class G3AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !UserDefaults.standard.bool(forKey:"g3.background")
    }
}

struct MixerMenu: View {
    @ObservedObject var model: ArenaController
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Text(model.connected ? (model.running ? "G3 · Микшер работает" : "G3 обнаружена") : "G3 · Нет USB")
        Button("Открыть G3 Mixer") {
            openWindow(id:"matrix")
            NSApp.unhide(nil)
            NSApp.activate(ignoringOtherApps:true)
        }
        Button(model.running ? "Отключить" : model.awaitingDevice ? "Отменить ожидание" : "Подключить") {
            if model.running { model.stop() }
            else if model.awaitingDevice { model.cancelRecovery() }
            else { model.start() }
        }.disabled(model.busy || (!model.connected && !model.awaitingDevice))
        if model.recordingTake { Button("Остановить запись XLR") { model.toggleTake() } }
        if model.playingTake { Button("Завершить прослушивание") { model.togglePreview() } }
        Divider()
        Picker("Профиль",selection:Binding(get:{model.settings.profile ?? 0},set:model.switchProfile)) {
            Text("Обычный").tag(0)
            Text("Игры").tag(1)
            Text("Стрим").tag(2)
        }.disabled(model.busy || model.awaitingDevice || !model.importing.isEmpty)
        Picker("Активный микс",selection:Binding(get:{model.bus},set:model.select)) {
            Text("Наушники").tag(MixBus.headphone)
            Text("Стрим").tag(MixBus.stream)
            Text("Чат").tag(MixBus.chat)
        }.disabled(model.busy)
        Toggle("Без звука · активный микс",isOn:Binding(get:{model.settings.master(model.bus).muted},set:{ on in model.master(model.bus){$0.muted = on} }))
        Divider()
        Button("Завершить G3 Mixer") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}
