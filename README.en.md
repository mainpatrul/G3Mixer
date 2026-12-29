# G3 Mixer for Apple Silicon

[Русский](README.md) · [Download the latest public installer](https://github.com/mainpatrul/G3Mixer/releases/latest/download/G3Mixer.pkg)

Independent macOS mixer for Maono G3, requiring macOS 14.4 or newer.

![Mixer with three independent buses](assets/screenshots/mixer.png)

## First launch

Install the package, restart macOS and connect the G3 through PC-1. Open G3 Mixer in Applications and click Connect. The experimental installer includes HAL drivers and is not notarized by Apple. Quit the old copy before upgrading. Use one instance at a time.

Each bus has its own channel order and levels. The first four channels follow F1–F4 and their mute buttons. Drag a channel by its title. Select G3 Stream in OBS and G3 Chat as the voice input when using the chat mix. Keep the conference output out of its own input mix.

## Version 0.3.1

- Lower the headphone volume before connecting. Detection sets the main G3 input and output to 0 dB. The physical G3 is preferred when exiting from Router.
- Idle sessions leave active channels alone. If route assignment fails with 2003329396 at startup, the mixer can restart Router and retry.
- Edit VST3 chains while connected. Disconnect before importing or exporting chains. Select a lighting zone or ring in Settings.

## Features

- Open the channel controls for color, name and processing. App launch rules and the experimental PC-2 send live in Settings → Automation. Sending is off by default. Check the remote device before relying on it.
- WAV records all input lanes, including muted microphones, after processing and before faders. Stop recording before changing routing. Only record with permission.
- Ducking is off by default. Per-channel presets include effect settings. Install the matching VST3 plug-ins locally. Import only trusted files. PC-2 output resets to off on profile import.
- Sparkle checks for signed app updates at launch. HAL driver changes require the installer.

## Build

Use an arm64 Mac with Xcode tools, macOS 26 SDK or newer, Git, CMake, Ninja, Python 3 and Rust. Run `zsh tools/build-release.sh` to build `build/release/G3Mixer.pkg`. Run `zsh tools/test-matrix.sh` and `zsh tools/test-controls.sh` for offline checks. See [licensing](THIRD_PARTY_NOTICES.md) and [security](SECURITY.md).
