// ContentView: the mixer window.

import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject var m: MixerController

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            faders
            Divider()
            actions
            Divider()
            footer
        }
        .padding(18)
        .frame(width: 620)
    }

    // MARK: header

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "slider.horizontal.3")
                Text("G3 Mixer").font(.headline)
                Spacer()
                Circle()
                    .fill(m.status.contains("не подключён") ? Color.orange : Color.green)
                    .frame(width: 8, height: 8)
                Text(m.status).font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Text("Профиль").font(.caption).foregroundStyle(.secondary)
                Picker("", selection: Binding(get: { m.profileIndex },
                                              set: { m.selectProfile($0) })) {
                    ForEach(Array(m.config.profiles.enumerated()), id: \.offset) { idx, p in
                        Text(p.name).tag(idx)
                    }
                }
                .labelsHidden()
                .frame(width: 150)
                TextField("имя профиля", text: Binding(get: { m.profile.name },
                                                       set: { m.setProfileName($0) }))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 180)
                Spacer()
            }
            .font(.caption)
        }
    }

    // MARK: faders

    private var faders: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Фейдеры", systemImage: "dial.medium")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(0..<4, id: \.self) { i in faderRow(i) }
        }
    }

    private func faderRow(_ i: Int) -> some View {
        HStack(spacing: 10) {
            Text("F\(i + 1)")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .frame(width: 22, alignment: .leading)

            Picker("", selection: Binding(get: { m.faderTarget(i) },
                                          set: { m.setFaderTarget(i, $0) })) {
                ForEach(m.apps) { a in Text(a.name).tag(a.id) }
            }
            .labelsHidden()
            .frame(width: 210)

            Slider(value: Binding(get: { m.faderLevel[i] },
                                  set: { m.setFaderLevel(i, $0) }), in: 0...100)
                .frame(minWidth: 180)

            Text(String(format: "%3.0f", m.faderLevel[i]))
                .font(.system(size: 11, design: .monospaced))
                .monospacedDigit()
                .frame(width: 30, alignment: .trailing)

            Circle()
                .fill(m.live.contains(m.faderTarget(i)) ? Color.green : Color.secondary.opacity(0.25))
                .frame(width: 7, height: 7)
                .help("зелёный = приложение найдено и звук захватывается")
        }
    }

    // MARK: actions

    private var actions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("SoundPad", systemImage: "waveform")
                .font(.caption).foregroundStyle(.secondary)

            ForEach(0..<4, id: \.self) { i in
                HStack(spacing: 8) {
                    Text("P\(i + 1)")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .frame(width: 22, alignment: .leading)

                    if m.padFile(i).isEmpty {
                        TextField("звук (📁) или shell-команда", text: Binding(
                            get: { m.padCommand(i) },
                            set: { m.setPadCommand(i, $0) }))
                            .textFieldStyle(.roundedBorder)
                        Button {
                            pickSound(i)
                        } label: { Image(systemName: "folder") }
                            .buttonStyle(.borderless)
                            .help("выбрать звуковой файл — он будет играть по кнопке SoundPad")
                    } else {
                        Text((m.padFile(i) as NSString).lastPathComponent)
                            .font(.caption)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button {
                            m.setPadFile(i, "")
                        } label: { Image(systemName: "xmark.circle") }
                            .buttonStyle(.borderless)
                            .help("убрать звук и вернуться к команде")
                    }

                    Button("▶") {
                        if !m.playSound(m.padFile(i)) {
                            m.runCommand(m.padCommand(i), label: "Pad \(i + 1)")
                        }
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
    }

    private func pickSound(_ slot: Int) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [UTType.audio, UTType.mp3, UTType.wav, UTType.aiff]
        if panel.runModal() == .OK, let url = panel.url {
            m.setPadFile(slot, url.path)
        }
    }

    // MARK: footer

    private var footer: some View {
        HStack {
            Toggle("Управлять звуком", isOn: Binding(get: { m.enabled }, set: { m.setEnabled($0) }))
                .font(.caption)
            Spacer()
            Text(g3ConfigURL.path)
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
        }
    }
}
