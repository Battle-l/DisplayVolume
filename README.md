<p align="center">
  <img src="App/Resources/AppIconPreview.png" width="128" height="128" alt="DisplayVolume Icon" />
</p>

<h1 align="center">DisplayVolume</h1>

<p align="center">
  A lightweight macOS utility that unlocks the <strong>native macOS system volume slider &amp; volume keys</strong> for external displays (HDMI / DisplayPort / USB-C).
</p>

<p align="center">
  <strong>English</strong> | <a href="README.zh-CN.md">简体中文</a>
</p>

---

## Why DisplayVolume?

When outputting audio to an external monitor over HDMI, DisplayPort, or USB-C on macOS, Apple's built-in display audio driver does not expose a CoreAudio volume control — leaving the Control Center volume slider, menu bar slider, System Settings slider, and keyboard volume keys (`F10` / `F11` / `F12`) greyed out.

**DisplayVolume** solves this cleanly at the CoreAudio HAL level without relying on flaky DDC/CI monitor support or third-party overlay HUDs.

## Features

- **True Native Volume Control**: Installs a minimal CoreAudio HAL virtual output driver (`DisplayVolume.driver`) that exposes native master volume (`-60 dB` to `0 dB` perceptual taper) and mute controls — Control Center, System Settings, Touch Bar, AppleScript, and keyboard volume keys all work natively.
- **Zero Microphone Pollution & Zero Privacy Prompts**: Output-only virtual audio device (0 input channels) communicating with the companion app over a read-only lock-free POSIX shared-memory ring buffer. Never shows up as a microphone, never triggers the orange macOS microphone indicator, and requires **no** Microphone, Accessibility, or Screen Recording permissions.
- **Glitch-Free, Low-Latency Audio**: Real-time C audio forwarder (`AUHAL`) with 4-point Hermite cubic interpolation, PI clock-drift compensation (no clicks or pops even over hours of playback), 12 ms smooth gain de-zippering, and automatic 44.1 / 48 / 88.2 / 96 kHz sample-rate matching.
- **0% CPU When Idle**: Automatically wakes when audio starts playing and puts hardware forwarding to sleep 2 seconds after playback stops.
- **Seamless Auto-Takeover**: Automatically proxies external displays lacking native volume control, remembers per-monitor volume levels, and cleanly restores your real output device when switching to AirPods / Built-in Speakers, unplugging the monitor, or quitting the app.

## Project Structure

- `Shared/` — Lock-free POSIX shared-memory ring buffer layout shared between the HAL driver and companion app
- `Driver/` — Pure C CoreAudio `AudioServerPlugIn` virtual audio driver (zero external dependencies)
- `App/` — Lightweight menu bar companion app (Swift + real-time C `AUHAL` forwarding engine + macOS app icon)
- `scripts/` — Build, install, app-only update, universal release packaging, icon generation, and uninstall scripts

## Quick Install (Recommended)

Download `DisplayVolume-v1.0.2-macos-universal.zip` (Apple Silicon & Intel, macOS 13+) from [Releases](https://github.com/Battle-l/DisplayVolume/releases/latest), unzip it, and run:

```bash
cd DisplayVolume-v1.0.2
./install.sh
```

> Note: Since the release is ad-hoc signed rather than Apple-notarized, `install.sh` clears quarantine attributes automatically. One-time administrator (`sudo`) authentication is required to install `DisplayVolume.driver` into `/Library/Audio/Plug-Ins/HAL/` and restart `coreaudiod`.

## Build from Source

Requires macOS 13+ and Xcode / Command Line Tools:

```bash
git clone https://github.com/Battle-l/DisplayVolume.git
cd DisplayVolume
./scripts/build.sh
./scripts/install.sh
```

If you only modified the menu bar app or icon (without changing the HAL driver), you can update the app without restarting `coreaudiod`:

```bash
./scripts/update-app.sh
```

## Uninstall

```bash
./scripts/uninstall.sh
```

This gracefully stops `DisplayVolume.app` (restoring your native audio output), removes the Login Item LaunchAgent, deletes `/Applications/DisplayVolume.app`, removes `/Library/Audio/Plug-Ins/HAL/DisplayVolume.driver`, and restarts `coreaudiod`.
