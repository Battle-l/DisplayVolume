import AppKit
import CoreAudio

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let controller = AudioProxyController()
    private let menu = NSMenu()
    private let launchAgentLabel = "com.ray.DisplayVolume"
    private var appNapActivity: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        ProcessInfo.processInfo.disableAutomaticTermination("DisplayVolume monitors CoreAudio routing in the background")
        ProcessInfo.processInfo.disableSuddenTermination()
        appNapActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "Keep CoreAudio device listeners responsive while allowing system sleep"
        )

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.delegate = self
        statusItem.menu = menu

        controller.onStateChanged = { [weak self] in
            self?.updateStatusBarIcon()
        }

        controller.start()
        updateStatusBarIcon()
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let activity = appNapActivity {
            ProcessInfo.processInfo.endActivity(activity)
            appNapActivity = nil
        }
        controller.shutdownAndRestore()
    }

    func handleTerminationSignal() {
        controller.shutdownAndRestore()
    }

    // MARK: - Status Bar Icon

    private func updateStatusBarIcon() {
        guard let button = statusItem.button else { return }
        let s = controller.stats

        let symbolName: String
        let tooltip: String

        if !controller.isDriverInstalled {
            symbolName = "exclamationmark.triangle"
            tooltip = "DisplayVolume：未检测到音频驱动"
        } else if controller.isProxying {
            if s.muted || s.volume_scalar <= 0.001 {
                symbolName = "speaker.slash.fill"
            } else if s.volume_scalar < 0.35 {
                symbolName = "speaker.wave.1.fill"
            } else if s.volume_scalar < 0.70 {
                symbolName = "speaker.wave.2.fill"
            } else {
                symbolName = "speaker.wave.3.fill"
            }
            let pct = Int(round(s.volume_scalar * 100))
            let target = controller.activeTargetName ?? "外接显示器"
            tooltip = "DisplayVolume：正在代理 \(target)（\(s.muted ? "静音" : "\(pct)%")）"
        } else {
            symbolName = "display"
            tooltip = "DisplayVolume：待机中"
        }

        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "DisplayVolume") {
            img.isTemplate = true
            button.image = img
        } else {
            button.title = "DV"
        }
        button.toolTip = tooltip
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildMenu()
    }

    private func rebuildMenu() {
        menu.removeAllItems()
        let s = controller.stats

        // 1. Header / Status
        if !controller.isDriverInstalled {
            let warn = NSMenuItem(title: "⚠️ 未检测到虚拟音频驱动", action: nil, keyEquivalent: "")
            warn.isEnabled = false
            menu.addItem(warn)

            let hint = NSMenuItem(title: "请先运行 scripts/install.sh 安装驱动", action: nil, keyEquivalent: "")
            hint.isEnabled = false
            menu.addItem(hint)

            let retry = NSMenuItem(title: "重新检测驱动", action: #selector(reconnectDriver), keyEquivalent: "r")
            retry.target = self
            menu.addItem(retry)
        } else if controller.isProxying {
            let target = controller.activeTargetName ?? "外接显示器"
            let pct = Int(round(s.volume_scalar * 100))
            let volText = s.muted ? "已静音" : "音量 \(pct)%"
            let statusTitle = "● 正在代理：\(target)（\(volText)）"
            let statusItem = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
            statusItem.isEnabled = false
            menu.addItem(statusItem)

            let detailText: String
            if s.running && s.source_io_running {
                detailText = String(format: "  音频转发中 · %uHz → %uHz · 缓冲 %.1fms", s.source_sample_rate, s.target_sample_rate, s.buffer_latency_ms)
            } else {
                detailText = "  空闲节能中（播放音频时自动唤醒 · 0% CPU）"
            }
            let detail = NSMenuItem(title: detailText, action: nil, keyEquivalent: "")
            detail.isEnabled = false
            menu.addItem(detail)

            let pause = NSMenuItem(title: "暂停代理并切回显示器直出", action: #selector(switchBackToDirect), keyEquivalent: "")
            pause.target = self
            menu.addItem(pause)
        } else {
            let idle = NSMenuItem(title: "○ 待机中（当前使用系统原生输出）", action: nil, keyEquivalent: "")
            idle.isEnabled = false
            menu.addItem(idle)
        }

        menu.addItem(.separator())

        // 2. Output devices list for manual proxy selection
        let header = NSMenuItem(title: "选择要使用系统音量控制的设备：", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let physicalDevices = controller.outputDevices.filter { !$0.isVirtualProxy }
        if physicalDevices.isEmpty {
            let empty = NSMenuItem(title: "  （未发现输出设备）", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        } else {
            // Sort: external displays needing proxy first, then other no-volume devices, then rest
            let sorted = physicalDevices.sorted { a, b in
                if a.isExternalDisplay != b.isExternalDisplay { return a.isExternalDisplay }
                if a.needsVolumeProxy != b.needsVolumeProxy { return a.needsVolumeProxy }
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }

            for dev in sorted {
                let badge: String
                if dev.isExternalDisplay && dev.needsVolumeProxy {
                    badge = " [\(dev.transportLabel) · 推荐]"
                } else if dev.needsVolumeProxy {
                    badge = " [\(dev.transportLabel) · 无原生音量]"
                } else {
                    badge = " [\(dev.transportLabel)]"
                }

                let item = NSMenuItem(title: "  \(dev.name)\(badge)", action: #selector(selectTargetDevice(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = dev.uid
                item.isEnabled = controller.isDriverInstalled
                if controller.isProxying && controller.activeTargetUID == dev.uid {
                    item.state = .on
                }
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())

        // 3. Settings
        let autoItem = NSMenuItem(title: "自动接管外接显示器音频", action: #selector(toggleAutoTakeover), keyEquivalent: "")
        autoItem.target = self
        autoItem.state = controller.autoTakeoverEnabled ? .on : .off
        menu.addItem(autoItem)

        let hideItem = NSMenuItem(title: "无外接显示器时隐藏虚拟设备", action: #selector(toggleHideWhenNoDisplay), keyEquivalent: "")
        hideItem.target = self
        hideItem.state = controller.hideWhenNoDisplay ? .on : .off
        menu.addItem(hideItem)

        let loginItem = NSMenuItem(title: "开机自动启动", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        loginItem.target = self
        loginItem.state = isLaunchAgentInstalled() ? .on : .off
        menu.addItem(loginItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 DisplayVolume", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    // MARK: - Actions

    @objc private func selectTargetDevice(_ sender: NSMenuItem) {
        guard let uid = sender.representedObject as? String else { return }
        controller.proxyDevice(uid: uid)
    }

    @objc private func switchBackToDirect() {
        controller.switchBackToDirectOutput()
    }

    @objc private func reconnectDriver() {
        controller.reconnectDriver()
    }

    @objc private func toggleAutoTakeover() {
        controller.autoTakeoverEnabled.toggle()
    }

    @objc private func toggleHideWhenNoDisplay() {
        controller.hideWhenNoDisplay.toggle()
    }

    @objc private func toggleLaunchAtLogin() {
        if isLaunchAgentInstalled() {
            uninstallLaunchAgent()
        } else {
            installLaunchAgent()
        }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    // MARK: - LaunchAgent Management

    private var launchAgentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(launchAgentLabel).plist")
    }

    private func isLaunchAgentInstalled() -> Bool {
        FileManager.default.fileExists(atPath: launchAgentURL.path)
    }

    private func installLaunchAgent() {
        guard let execPath = Bundle.main.executablePath else { return }
        let plist: [String: Any] = [
            "Label": launchAgentLabel,
            "ProgramArguments": [execPath],
            "RunAtLoad": true,
            "KeepAlive": false,
            "ProcessType": "Interactive"
        ]
        do {
            let dir = launchAgentURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: launchAgentURL)
        } catch {
            NSSound.beep()
        }
    }

    private func uninstallLaunchAgent() {
        try? FileManager.default.removeItem(at: launchAgentURL)
    }
}
