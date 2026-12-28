import Foundation
import AppKit
import CoreAudio
import AudioToolbox
import os.log

struct AudioDeviceInfo: Equatable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let transportType: UInt32
    let hasNativeVolumeControl: Bool
    let sampleRate: Double
    let isVirtualProxy: Bool

    var isExternalDisplay: Bool {
        if isVirtualProxy { return false }
        switch transportType {
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort:
            return true
        case kAudioDeviceTransportTypeThunderbolt:
            return !hasNativeVolumeControl
        default:
            return false
        }
    }

    var needsVolumeProxy: Bool {
        return !isVirtualProxy && !hasNativeVolumeControl
    }

    var transportLabel: String {
        switch transportType {
        case kAudioDeviceTransportTypeHDMI:        return "HDMI"
        case kAudioDeviceTransportTypeDisplayPort: return "DisplayPort"
        case kAudioDeviceTransportTypeThunderbolt: return "Thunderbolt"
        case kAudioDeviceTransportTypeUSB:         return "USB"
        case kAudioDeviceTransportTypeBuiltIn:     return "内置"
        case kAudioDeviceTransportTypeBluetooth,
             kAudioDeviceTransportTypeBluetoothLE: return "蓝牙"
        case kAudioDeviceTransportTypeAirPlay:     return "AirPlay"
        case kAudioDeviceTransportTypeVirtual:     return "虚拟"
        default:                                   return "其他"
        }
    }
}

protocol AudioHALBackend: AnyObject {
    func enumerateOutputDevices() -> [AudioDeviceInfo]
    func translateUIDToDevice(_ uid: String) -> AudioDeviceID
    func getDefaultOutputDevice() -> AudioDeviceID
    func getDefaultSystemOutputDevice() -> AudioDeviceID
    @discardableResult func setDefaultOutputDevice(_ id: AudioDeviceID) -> Bool
    @discardableResult func setDefaultSystemOutputDevice(_ id: AudioDeviceID) -> Bool
    func isDeviceRunningSomewhere(_ deviceID: AudioDeviceID) -> Bool
    func getNominalSampleRate(_ deviceID: AudioDeviceID) -> Double
    @discardableResult func setNominalSampleRate(_ deviceID: AudioDeviceID, rate: Double) -> Bool
    func getDeviceVolume(_ deviceID: AudioDeviceID) -> Float?
    func setDeviceVolume(_ deviceID: AudioDeviceID, scalar: Float)
    func getDeviceMuted(_ deviceID: AudioDeviceID) -> Bool?
    func setDeviceMuted(_ deviceID: AudioDeviceID, muted: Bool)
    func setVirtualDeviceName(_ deviceID: AudioDeviceID, name: String)
    func setVirtualDeviceHidden(_ deviceID: AudioDeviceID, hidden: Bool)
}

protocol AudioForwardingEngine: AnyObject {
    @discardableResult func openSHM() -> Bool
    func shmSessionID() -> UInt64
    @discardableResult func start(targetDeviceID: AudioDeviceID) -> Bool
    func stop()
    func isRunning() -> Bool
    func targetDevice() -> AudioDeviceID
    func getStats() -> DVEngineStats
}

final class CoreAudioHALBackend: AudioHALBackend {
    func enumerateOutputDevices() -> [AudioDeviceInfo] { CoreAudioHelper.enumerateOutputDevices() }
    func translateUIDToDevice(_ uid: String) -> AudioDeviceID { CoreAudioHelper.translateUIDToDevice(uid) }
    func getDefaultOutputDevice() -> AudioDeviceID { CoreAudioHelper.getDefaultOutputDevice() }
    func getDefaultSystemOutputDevice() -> AudioDeviceID { CoreAudioHelper.getDefaultSystemOutputDevice() }
    @discardableResult func setDefaultOutputDevice(_ id: AudioDeviceID) -> Bool { CoreAudioHelper.setDefaultOutputDevice(id) }
    @discardableResult func setDefaultSystemOutputDevice(_ id: AudioDeviceID) -> Bool { CoreAudioHelper.setDefaultSystemOutputDevice(id) }
    func isDeviceRunningSomewhere(_ deviceID: AudioDeviceID) -> Bool { CoreAudioHelper.isDeviceRunningSomewhere(deviceID) }
    func getNominalSampleRate(_ deviceID: AudioDeviceID) -> Double { CoreAudioHelper.getNominalSampleRate(deviceID) }
    @discardableResult func setNominalSampleRate(_ deviceID: AudioDeviceID, rate: Double) -> Bool { CoreAudioHelper.setNominalSampleRate(deviceID, rate: rate) }
    func getDeviceVolume(_ deviceID: AudioDeviceID) -> Float? { CoreAudioHelper.getDeviceVolume(deviceID) }
    func setDeviceVolume(_ deviceID: AudioDeviceID, scalar: Float) { CoreAudioHelper.setDeviceVolume(deviceID, scalar: scalar) }
    func getDeviceMuted(_ deviceID: AudioDeviceID) -> Bool? { CoreAudioHelper.getDeviceMuted(deviceID) }
    func setDeviceMuted(_ deviceID: AudioDeviceID, muted: Bool) { CoreAudioHelper.setDeviceMuted(deviceID, muted: muted) }
    func setVirtualDeviceName(_ deviceID: AudioDeviceID, name: String) { CoreAudioHelper.setVirtualDeviceName(deviceID, name: name) }
    func setVirtualDeviceHidden(_ deviceID: AudioDeviceID, hidden: Bool) { CoreAudioHelper.setVirtualDeviceHidden(deviceID, hidden: hidden) }
}

final class NativeAudioForwardingEngine: AudioForwardingEngine {
    private var engine: OpaquePointer?

    init() {
        engine = dv_engine_create()
    }

    deinit {
        if let eng = engine {
            dv_engine_destroy(eng)
            engine = nil
        }
    }

    @discardableResult func openSHM() -> Bool {
        guard let eng = engine else { return false }
        return dv_engine_open_shm(eng)
    }

    func shmSessionID() -> UInt64 {
        guard let eng = engine else { return 0 }
        return dv_engine_shm_session_id(eng)
    }

    @discardableResult func start(targetDeviceID: AudioDeviceID) -> Bool {
        guard let eng = engine else { return false }
        return dv_engine_start(eng, targetDeviceID)
    }

    func stop() {
        if let eng = engine {
            dv_engine_stop(eng)
        }
    }

    func isRunning() -> Bool {
        guard let eng = engine else { return false }
        return dv_engine_is_running(eng)
    }

    func targetDevice() -> AudioDeviceID {
        guard let eng = engine else { return kAudioObjectUnknown }
        return dv_engine_target_device(eng)
    }

    func getStats() -> DVEngineStats {
        var s = DVEngineStats()
        if let eng = engine {
            dv_engine_get_stats(eng, &s)
        }
        return s
    }
}

final class AudioProxyController {
    static let virtualDeviceUID = DV_DEVICE_UID
    static let defaultDeviceName = DV_DEFAULT_DEVICE_NAME

    private let logger = Logger(subsystem: "com.ray.DisplayVolume.app", category: "controller")
    private let hal: AudioHALBackend
    private let engine: AudioForwardingEngine
    private let registerSystemHooks: Bool

    var switchSettleDelay: TimeInterval = 0.35
    var idleStopDelay: TimeInterval = 2.0
    var disconnectFallbackDelay: TimeInterval = 1.0
    var startRetryDelays: [TimeInterval] = [0.35, 0.7, 1.5, 3.0]

    private(set) var outputDevices: [AudioDeviceInfo] = []
    private(set) var virtualDeviceID: AudioDeviceID = kAudioObjectUnknown
    private(set) var defaultOutputID: AudioDeviceID = kAudioObjectUnknown
    private(set) var activeTargetUID: String?
    private(set) var activeTargetName: String?
    private var lastNativeDeviceUID: String?
    private var pausedTargetUID: String?
    private var autoFallbackTargetUID: String?
    private var autoFallbackDeviceUID: String?
    private var lastKnownSHMSessionID: UInt64 = 0
    private var needsVirtualStateResync = false

    private var idleStopWorkItem: DispatchWorkItem?
    private var disconnectFallbackWorkItem: DispatchWorkItem?
    private var startRetryWorkItem: DispatchWorkItem?
    private var startRetryAttempt = 0
    private var wakeRecheckWorkItems: [DispatchWorkItem] = []
    private var isSwitchingDefault = false
    private var listeningVirtualDeviceID: AudioDeviceID = kAudioObjectUnknown
    private var virtualIOListenerBlock: AudioObjectPropertyListenerBlock?
    private var virtualVolumeListenerBlock: AudioObjectPropertyListenerBlock?
    private var virtualMuteListenerBlock: AudioObjectPropertyListenerBlock?
    private var listeningTargetDeviceID: AudioDeviceID = kAudioObjectUnknown
    private var targetRateListenerBlock: AudioObjectPropertyListenerBlock?
    private var systemDevicesListenerBlock: AudioObjectPropertyListenerBlock?
    private var systemDefaultListenerBlock: AudioObjectPropertyListenerBlock?
    private var workspaceObservers: [NSObjectProtocol] = []

    var onStateChanged: (() -> Void)?

    private let defaults: UserDefaults
    private let keyAutoTakeover = "autoTakeoverExternalDisplay"
    private let keyHideWhenNoDisplay = "hideVirtualWhenNoDisplay"
    private let keySavedVolumePrefix = "savedVolume_"
    private let keySavedMutePrefix = "savedMute_"

    var autoTakeoverEnabled: Bool {
        get { defaults.object(forKey: keyAutoTakeover) as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: keyAutoTakeover)
            if newValue {
                pausedTargetUID = nil
                evaluateRouting(allowAutoTakeover: true)
            }
            notifyChanged()
        }
    }

    var hideWhenNoDisplay: Bool {
        get { defaults.object(forKey: keyHideWhenNoDisplay) as? Bool ?? false }
        set {
            defaults.set(newValue, forKey: keyHideWhenNoDisplay)
            updateVirtualDeviceVisibility()
            notifyChanged()
        }
    }

    var isDriverInstalled: Bool {
        virtualDeviceID != kAudioObjectUnknown
    }

    var isProxying: Bool {
        activeTargetUID != nil && defaultOutputID == virtualDeviceID && virtualDeviceID != kAudioObjectUnknown
    }

    var stats: DVEngineStats {
        engine.getStats()
    }

    init(hal: AudioHALBackend = CoreAudioHALBackend(),
         engine: AudioForwardingEngine = NativeAudioForwardingEngine(),
         defaults: UserDefaults = .standard,
         registerSystemHooks: Bool = true) {
        self.hal = hal
        self.engine = engine
        self.defaults = defaults
        self.registerSystemHooks = registerSystemHooks
    }

    deinit {
        shutdownAndRestore()
    }

    func start() {
        if registerSystemHooks {
            installSystemListeners()
        }
        refreshDevices()
        evaluateRouting(allowAutoTakeover: autoTakeoverEnabled)
        notifyChanged()
    }

    /// Cleanly restore macOS default output to real hardware before exiting.
    func shutdownAndRestore() {
        idleStopWorkItem?.cancel()
        idleStopWorkItem = nil
        cancelDisconnectFallback()
        cancelStartRetry()
        cancelWakeRechecks()

        engine.stop()

        // If system default is currently our virtual proxy, switch back to real hardware so user never loses audio
        let currentDefault = hal.getDefaultOutputDevice()
        let currentSysDefault = hal.getDefaultSystemOutputDevice()
        if virtualDeviceID != kAudioObjectUnknown &&
           (currentDefault == virtualDeviceID || currentSysDefault == virtualDeviceID) {
            let restoreTarget: AudioDeviceInfo? = {
                if let targetUID = activeTargetUID,
                   let targetDev = outputDevices.first(where: { $0.uid == targetUID }) {
                    return targetDev
                }
                return pickFallbackNativeDevice()
            }()
            if let restoreDev = restoreTarget {
                if currentDefault == virtualDeviceID {
                    _ = hal.setDefaultOutputDevice(restoreDev.id)
                }
                if currentSysDefault == virtualDeviceID {
                    _ = hal.setDefaultSystemOutputDevice(restoreDev.id)
                }
            }
            hal.setVirtualDeviceName(virtualDeviceID, name: Self.defaultDeviceName)
            hal.setVirtualDeviceHidden(virtualDeviceID, hidden: false)
        }

        if registerSystemHooks {
            removeVirtualDeviceListeners()
            removeTargetDeviceListeners()
            removeSystemListeners()
        }
    }

    // MARK: - Event Entry Points (used by CoreAudio listeners and tests)

    func handleDevicesChanged() {
        refreshDevices()
        evaluateRouting(allowAutoTakeover: autoTakeoverEnabled)
        notifyChanged()
    }

    func handleDefaultOutputChanged() {
        if isSwitchingDefault { return }
        refreshDevices()
        evaluateRouting(allowAutoTakeover: autoTakeoverEnabled)
        notifyChanged()
    }

    func handleVirtualIOChanged() {
        refreshDevices()
        if activeTargetUID == nil && defaultOutputID == virtualDeviceID {
            evaluateRouting(allowAutoTakeover: autoTakeoverEnabled)
        }
        if let targetUID = activeTargetUID,
           let target = outputDevices.first(where: { $0.uid == targetUID }),
           defaultOutputID == virtualDeviceID {
            syncForwardingRunningState(for: target)
        }
        notifyChanged()
    }

    func handleSystemOrScreenWake() {
        cancelWakeRechecks()
        handleDevicesChanged()
        for delay in [0.8, 2.5] {
            let item = DispatchWorkItem { [weak self] in
                self?.handleDevicesChanged()
            }
            wakeRecheckWorkItems.append(item)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    // MARK: - User Actions

    func proxyDevice(uid: String) {
        guard virtualDeviceID != kAudioObjectUnknown else { return }
        guard let target = outputDevices.first(where: { $0.uid == uid && !$0.isVirtualProxy }) else { return }
        pausedTargetUID = nil
        autoFallbackTargetUID = nil
        autoFallbackDeviceUID = nil
        cancelDisconnectFallback()
        activateProxy(for: target)
    }

    func switchBackToDirectOutput() {
        idleStopWorkItem?.cancel()
        idleStopWorkItem = nil
        cancelDisconnectFallback()
        cancelStartRetry()
        engine.stop()

        let targetToRestore = activeTargetUID.flatMap { uid in
            outputDevices.first(where: { $0.uid == uid })
        }

        pausedTargetUID = activeTargetUID
        autoFallbackTargetUID = nil
        autoFallbackDeviceUID = nil
        activeTargetUID = nil
        activeTargetName = nil
        if registerSystemHooks { removeTargetDeviceListeners() }

        if virtualDeviceID != kAudioObjectUnknown {
            hal.setVirtualDeviceName(virtualDeviceID, name: Self.defaultDeviceName)
        }

        if let target = targetToRestore {
            isSwitchingDefault = true
            restoreDefaultAndSystemOutput(to: target.id)
            DispatchQueue.main.asyncAfter(deadline: .now() + switchSettleDelay) { [weak self] in
                guard let self = self else { return }
                self.isSwitchingDefault = false
                self.refreshDevices()
                self.evaluateRouting(allowAutoTakeover: self.autoTakeoverEnabled)
                self.notifyChanged()
            }
        }
        notifyChanged()
    }

    func reconnectDriver() {
        _ = engine.openSHM()
        refreshDevices()
        evaluateRouting(allowAutoTakeover: autoTakeoverEnabled)
        notifyChanged()
    }

    // MARK: - Routing Logic

    private func refreshDevices() {
        let all = hal.enumerateOutputDevices()
        outputDevices = all
        defaultOutputID = hal.getDefaultOutputDevice()

        let foundVirtual = all.first(where: { $0.isVirtualProxy })?.id ??
                           hal.translateUIDToDevice(Self.virtualDeviceUID)
        virtualDeviceID = foundVirtual

        if let paused = pausedTargetUID,
           !all.contains(where: { $0.uid == paused }) {
            pausedTargetUID = nil
        }

        if virtualDeviceID != kAudioObjectUnknown {
            var shmSessionChanged = false
            _ = engine.openSHM()
            let sid = engine.shmSessionID()
            if sid != 0 && sid != lastKnownSHMSessionID {
                if lastKnownSHMSessionID != 0 {
                    shmSessionChanged = true
                }
                lastKnownSHMSessionID = sid
            }
            if shmSessionChanged {
                needsVirtualStateResync = true
                if registerSystemHooks {
                    removeVirtualDeviceListeners()
                    removeTargetDeviceListeners()
                }
            }
            if registerSystemHooks {
                attachVirtualDeviceListenersIfNeeded(virtualDeviceID)
            }
        } else if registerSystemHooks {
            removeVirtualDeviceListeners()
        }

        updateVirtualDeviceVisibility()
    }

    private func evaluateRouting(allowAutoTakeover: Bool) {
        guard virtualDeviceID != kAudioObjectUnknown else {
            engine.stop()
            activeTargetUID = nil
            activeTargetName = nil
            return
        }

        let currentDefault = hal.getDefaultOutputDevice()
        defaultOutputID = currentDefault

        // Case 1: System default is currently our virtual proxy device
        if currentDefault == virtualDeviceID {
            // Verify our forwarding target still exists
            if let targetUID = activeTargetUID,
               let target = outputDevices.first(where: { $0.uid == targetUID }) {
                cancelDisconnectFallback()
                autoFallbackTargetUID = nil
                autoFallbackDeviceUID = nil
                activeTargetName = target.name
                if needsVirtualStateResync {
                    needsVirtualStateResync = false
                    applyVirtualDeviceState(for: target)
                }
                if registerSystemHooks { attachTargetRateListener(target.id) }
                syncForwardingRunningState(for: target)
                return
            }

            // Target was unplugged or not chosen yet -> try picking a connected external display
            if let ext = outputDevices.first(where: { $0.isExternalDisplay && $0.needsVolumeProxy && $0.uid != pausedTargetUID }) {
                cancelDisconnectFallback()
                autoFallbackTargetUID = nil
                autoFallbackDeviceUID = nil
                activateProxy(for: ext)
                return
            }

            // No external display currently present:
            // Stop audio immediately, then debounce fallback briefly so transient DisplayPort HPD blips
            // during display wake/reconfigure don't drop the proxy unnecessarily.
            engine.stop()
            cancelStartRetry()
            if registerSystemHooks { removeTargetDeviceListeners() }

            if activeTargetUID != nil && disconnectFallbackDelay > 0 {
                if disconnectFallbackWorkItem == nil {
                    let lostUID = activeTargetUID
                    let item = DispatchWorkItem { [weak self] in
                        guard let self = self else { return }
                        self.disconnectFallbackWorkItem = nil
                        self.completeDisconnectFallback(lostTargetUID: lostUID)
                    }
                    disconnectFallbackWorkItem = item
                    DispatchQueue.main.asyncAfter(deadline: .now() + disconnectFallbackDelay, execute: item)
                }
            } else {
                completeDisconnectFallback(lostTargetUID: activeTargetUID)
            }
            return
        }

        // Case 2: System default is a real device
        cancelDisconnectFallback()
        guard let currentDev = outputDevices.first(where: { $0.id == currentDefault }) else {
            engine.stop()
            cancelStartRetry()
            return
        }

        if currentDev.uid != pausedTargetUID {
            pausedTargetUID = nil
        }

        // If we previously fell back automatically because our external display went to sleep / disconnected,
        // and the user is still on that automatic fallback device when the display returns, reclaim it!
        if let pendingTargetUID = autoFallbackTargetUID {
            if currentDev.uid == autoFallbackDeviceUID {
                if allowAutoTakeover,
                   pendingTargetUID != pausedTargetUID,
                   let restoredTarget = outputDevices.first(where: { $0.uid == pendingTargetUID && !$0.isVirtualProxy }) {
                    logger.info("External display returned after sleep/disconnect; restoring proxy: \(restoredTarget.name, privacy: .public)")
                    autoFallbackTargetUID = nil
                    autoFallbackDeviceUID = nil
                    activateProxy(for: restoredTarget)
                    return
                }
            } else if let fbUID = autoFallbackDeviceUID,
                      !outputDevices.contains(where: { $0.uid == fbUID }),
                      currentDev.transportType == kAudioDeviceTransportTypeBuiltIn {
                autoFallbackDeviceUID = currentDev.uid
            } else if !currentDev.isExternalDisplay {
                // User explicitly switched to another device (e.g. AirPods) while monitor was away
                autoFallbackTargetUID = nil
                autoFallbackDeviceUID = nil
            }
        }

        if currentDev.isExternalDisplay && currentDev.needsVolumeProxy && allowAutoTakeover && currentDev.uid != pausedTargetUID {
            logger.info("Auto-taking over external display: \(currentDev.name, privacy: .public)")
            autoFallbackTargetUID = nil
            autoFallbackDeviceUID = nil
            activateProxy(for: currentDev)
            return
        }

        // User switched to a native-volume device (Speakers, AirPods, etc.) or direct output
        if currentDev.hasNativeVolumeControl {
            lastNativeDeviceUID = currentDev.uid
        }
        idleStopWorkItem?.cancel()
        idleStopWorkItem = nil
        cancelStartRetry()
        engine.stop()
        if registerSystemHooks { removeTargetDeviceListeners() }
        if let prevTargetUID = activeTargetUID {
            // If our proxied external display vanished and macOS itself fell back to built-in audio
            // (e.g. during sleep/wake or before disconnectFallbackDelay elapsed), remember it so we
            // automatically reclaim the display when it wakes back up.
            if autoFallbackTargetUID == nil &&
               currentDev.transportType == kAudioDeviceTransportTypeBuiltIn &&
               !outputDevices.contains(where: { $0.uid == prevTargetUID }) {
                autoFallbackTargetUID = prevTargetUID
                autoFallbackDeviceUID = currentDev.uid
            }
            activeTargetUID = nil
            activeTargetName = nil
            hal.setVirtualDeviceName(virtualDeviceID, name: Self.defaultDeviceName)
        }
    }

    private func completeDisconnectFallback(lostTargetUID: String?) {
        refreshDevices()
        guard virtualDeviceID != kAudioObjectUnknown else { return }
        guard hal.getDefaultOutputDevice() == virtualDeviceID else { return }

        // If the display returned during the debounce window, keep proxying it seamlessly
        if let lostUID = lostTargetUID,
           let returned = outputDevices.first(where: { $0.uid == lostUID }) {
            activeTargetUID = returned.uid
            activeTargetName = returned.name
            if registerSystemHooks { attachTargetRateListener(returned.id) }
            syncForwardingRunningState(for: returned)
            notifyChanged()
            return
        }
        if let ext = outputDevices.first(where: { $0.isExternalDisplay && $0.needsVolumeProxy && $0.uid != pausedTargetUID }) {
            activateProxy(for: ext)
            return
        }

        logger.info("Target external display disconnected; restoring native output")
        engine.stop()
        cancelStartRetry()
        activeTargetUID = nil
        activeTargetName = nil
        if registerSystemHooks { removeTargetDeviceListeners() }
        hal.setVirtualDeviceName(virtualDeviceID, name: Self.defaultDeviceName)

        if let fallback = pickFallbackNativeDevice() {
            if let lostUID = lostTargetUID {
                autoFallbackTargetUID = lostUID
                autoFallbackDeviceUID = fallback.uid
            }
            isSwitchingDefault = true
            restoreDefaultAndSystemOutput(to: fallback.id)
            defaultOutputID = fallback.id
            DispatchQueue.main.asyncAfter(deadline: .now() + switchSettleDelay) { [weak self] in
                guard let self = self else { return }
                self.isSwitchingDefault = false
                self.refreshDevices()
                self.evaluateRouting(allowAutoTakeover: self.autoTakeoverEnabled)
                self.notifyChanged()
            }
        }
        updateVirtualDeviceVisibility()
        notifyChanged()
    }

    private func activateProxy(for target: AudioDeviceInfo) {
        guard virtualDeviceID != kAudioObjectUnknown else { return }

        cancelDisconnectFallback()
        cancelStartRetry()
        activeTargetUID = target.uid
        activeTargetName = target.name
        needsVirtualStateResync = false

        applyVirtualDeviceState(for: target)

        if registerSystemHooks { attachTargetRateListener(target.id) }

        // Switch macOS default output device (and system alert device if it was on the monitor)
        let currentSys = hal.getDefaultSystemOutputDevice()
        isSwitchingDefault = true
        _ = hal.setDefaultOutputDevice(virtualDeviceID)
        if currentSys == target.id {
            _ = hal.setDefaultSystemOutputDevice(virtualDeviceID)
        }
        defaultOutputID = virtualDeviceID

        DispatchQueue.main.asyncAfter(deadline: .now() + switchSettleDelay) { [weak self] in
            guard let self = self else { return }
            self.isSwitchingDefault = false
            self.refreshDevices()
            self.evaluateRouting(allowAutoTakeover: self.autoTakeoverEnabled)
            self.notifyChanged()
        }

        // Start forwarding immediately if audio is playing (or pre-warm briefly)
        syncForwardingRunningState(for: target, forceStartIfRunning: true)
        notifyChanged()
    }

    private func syncForwardingRunningState(for target: AudioDeviceInfo, forceStartIfRunning: Bool = false) {
        guard virtualDeviceID != kAudioObjectUnknown else { return }
        let virtualRunning = hal.isDeviceRunningSomewhere(virtualDeviceID)

        if virtualRunning {
            idleStopWorkItem?.cancel()
            idleStopWorkItem = nil
            if !engine.isRunning() || engine.targetDevice() != target.id {
                if engine.start(targetDeviceID: target.id) {
                    cancelStartRetry()
                } else {
                    scheduleStartRetry()
                }
            } else {
                cancelStartRetry()
            }
        } else if forceStartIfRunning {
            cancelStartRetry()
            // Keep engine stopped when truly idle (0% CPU); listener will start it instantly on IO
            if engine.isRunning() && engine.targetDevice() != target.id {
                engine.stop()
            }
        } else {
            cancelStartRetry()
            // Debounce stop by 2.0s so short system UI sounds don't thrash hardware open/close
            if engine.isRunning() && idleStopWorkItem == nil {
                let item = DispatchWorkItem { [weak self] in
                    guard let self = self else { return }
                    self.idleStopWorkItem = nil
                    if self.virtualDeviceID != kAudioObjectUnknown &&
                       !self.hal.isDeviceRunningSomewhere(self.virtualDeviceID) {
                        self.engine.stop()
                        self.notifyChanged()
                    }
                }
                idleStopWorkItem = item
                DispatchQueue.main.asyncAfter(deadline: .now() + idleStopDelay, execute: item)
            }
        }
    }

    private func scheduleStartRetry() {
        guard startRetryWorkItem == nil else { return }
        guard startRetryAttempt < startRetryDelays.count else { return }
        let delay = startRetryDelays[startRetryAttempt]
        startRetryAttempt += 1
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.startRetryWorkItem = nil
            self.refreshDevices()
            self.evaluateRouting(allowAutoTakeover: self.autoTakeoverEnabled)
            self.notifyChanged()
        }
        startRetryWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func cancelStartRetry() {
        startRetryWorkItem?.cancel()
        startRetryWorkItem = nil
        startRetryAttempt = 0
    }

    private func cancelDisconnectFallback() {
        disconnectFallbackWorkItem?.cancel()
        disconnectFallbackWorkItem = nil
    }

    private func cancelWakeRechecks() {
        for item in wakeRecheckWorkItems {
            item.cancel()
        }
        wakeRecheckWorkItems.removeAll()
    }

    private func syncVirtualSampleRate(to targetRate: Double) {
        guard virtualDeviceID != kAudioObjectUnknown else { return }
        let supported: [Double] = [44100, 48000, 88200, 96000]
        if let match = supported.first(where: { abs($0 - targetRate) < 1.0 }) {
            let current = hal.getNominalSampleRate(virtualDeviceID)
            if abs(current - match) >= 1.0 {
                _ = hal.setNominalSampleRate(virtualDeviceID, rate: match)
            }
        }
    }

    private func updateVirtualDeviceVisibility() {
        guard virtualDeviceID != kAudioObjectUnknown else { return }
        let hasExternalDisplay = outputDevices.contains(where: { $0.isExternalDisplay })
        let currentlySelected = (defaultOutputID == virtualDeviceID)
        let shouldHide = hideWhenNoDisplay && !hasExternalDisplay && !currentlySelected
        hal.setVirtualDeviceHidden(virtualDeviceID, hidden: shouldHide)
    }

    private func pickFallbackNativeDevice() -> AudioDeviceInfo? {
        if let lastUID = lastNativeDeviceUID,
           let dev = outputDevices.first(where: { $0.uid == lastUID && !$0.isVirtualProxy }) {
            return dev
        }
        if let builtIn = outputDevices.first(where: { $0.transportType == kAudioDeviceTransportTypeBuiltIn }) {
            return builtIn
        }
        return outputDevices.first(where: { !$0.isVirtualProxy && $0.hasNativeVolumeControl })
    }

    private func applyVirtualDeviceState(for target: AudioDeviceInfo) {
        guard virtualDeviceID != kAudioObjectUnknown else { return }
        hal.setVirtualDeviceHidden(virtualDeviceID, hidden: false)
        let proxyDisplayName = "\(target.name) (系统音量)"
        hal.setVirtualDeviceName(virtualDeviceID, name: proxyDisplayName)
        syncVirtualSampleRate(to: target.sampleRate)
        let savedVol = loadSavedVolume(for: target.uid)
        hal.setDeviceVolume(virtualDeviceID, scalar: savedVol)
        let savedMute = loadSavedMute(for: target.uid)
        hal.setDeviceMuted(virtualDeviceID, muted: savedMute)
    }

    private func restoreDefaultAndSystemOutput(to targetID: AudioDeviceID) {
        _ = hal.setDefaultOutputDevice(targetID)
        if virtualDeviceID != kAudioObjectUnknown &&
           hal.getDefaultSystemOutputDevice() == virtualDeviceID {
            _ = hal.setDefaultSystemOutputDevice(targetID)
        }
    }

    private func loadSavedVolume(for uid: String) -> Float {
        let key = keySavedVolumePrefix + uid
        if let val = defaults.object(forKey: key) as? Float {
            return min(max(val, 0.0), 1.0)
        }
        return 0.5
    }

    private func saveCurrentVolumeForActiveTarget() {
        guard let uid = activeTargetUID, virtualDeviceID != kAudioObjectUnknown else { return }
        if let vol = hal.getDeviceVolume(virtualDeviceID) {
            defaults.set(vol, forKey: keySavedVolumePrefix + uid)
        }
    }

    private func loadSavedMute(for uid: String) -> Bool {
        return defaults.bool(forKey: keySavedMutePrefix + uid)
    }

    private func saveCurrentMuteForActiveTarget() {
        guard let uid = activeTargetUID, virtualDeviceID != kAudioObjectUnknown else { return }
        if let muted = hal.getDeviceMuted(virtualDeviceID) {
            defaults.set(muted, forKey: keySavedMutePrefix + uid)
        }
    }

    // MARK: - CoreAudio Listeners

    private func installSystemListeners() {
        var devAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let devBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleDevicesChanged()
        }
        systemDevicesListenerBlock = devBlock
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &devAddr, DispatchQueue.main, devBlock)

        var defAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let defBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleDefaultOutputChanged()
        }
        systemDefaultListenerBlock = defBlock
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defAddr, DispatchQueue.main, defBlock)

        let nc = NSWorkspace.shared.notificationCenter
        let wakeNames: [Notification.Name] = [
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidWakeNotification
        ]
        workspaceObservers = wakeNames.map { name in
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.handleSystemOrScreenWake()
            }
        }
    }

    private func removeSystemListeners() {
        let nc = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers {
            nc.removeObserver(obs)
        }
        workspaceObservers.removeAll()
        if let block = systemDevicesListenerBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDevices,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, DispatchQueue.main, block)
            systemDevicesListenerBlock = nil
        }
        if let block = systemDefaultListenerBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, DispatchQueue.main, block)
            systemDefaultListenerBlock = nil
        }
    }

    private func attachVirtualDeviceListenersIfNeeded(_ deviceID: AudioDeviceID) {
        if listeningVirtualDeviceID == deviceID { return }
        removeVirtualDeviceListeners()

        var runAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let ioBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleVirtualIOChanged()
        }
        virtualIOListenerBlock = ioBlock
        AudioObjectAddPropertyListenerBlock(deviceID, &runAddr, DispatchQueue.main, ioBlock)

        var volAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        let volBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self = self else { return }
            self.saveCurrentVolumeForActiveTarget()
            self.notifyChanged()
        }
        virtualVolumeListenerBlock = volBlock
        AudioObjectAddPropertyListenerBlock(deviceID, &volAddr, DispatchQueue.main, volBlock)

        var muteAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        let muteBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self = self else { return }
            self.saveCurrentMuteForActiveTarget()
            self.notifyChanged()
        }
        virtualMuteListenerBlock = muteBlock
        AudioObjectAddPropertyListenerBlock(deviceID, &muteAddr, DispatchQueue.main, muteBlock)

        listeningVirtualDeviceID = deviceID
    }

    private func removeVirtualDeviceListeners() {
        guard listeningVirtualDeviceID != kAudioObjectUnknown else { return }
        let dev = listeningVirtualDeviceID
        if let block = virtualIOListenerBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(dev, &addr, DispatchQueue.main, block)
            virtualIOListenerBlock = nil
        }
        if let block = virtualVolumeListenerBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(dev, &addr, DispatchQueue.main, block)
            virtualVolumeListenerBlock = nil
        }
        if let block = virtualMuteListenerBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(dev, &addr, DispatchQueue.main, block)
            virtualMuteListenerBlock = nil
        }
        listeningVirtualDeviceID = kAudioObjectUnknown
    }

    private func attachTargetRateListener(_ deviceID: AudioDeviceID) {
        if listeningTargetDeviceID == deviceID { return }
        removeTargetDeviceListeners()

        var rateAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self = self else { return }
            let newRate = self.hal.getNominalSampleRate(deviceID)
            self.syncVirtualSampleRate(to: newRate)
            if self.engine.isRunning() {
                self.engine.stop()
                _ = self.engine.start(targetDeviceID: deviceID)
            }
            self.notifyChanged()
        }
        targetRateListenerBlock = block
        AudioObjectAddPropertyListenerBlock(deviceID, &rateAddr, DispatchQueue.main, block)
        listeningTargetDeviceID = deviceID
    }

    private func removeTargetDeviceListeners() {
        guard listeningTargetDeviceID != kAudioObjectUnknown else { return }
        if let block = targetRateListenerBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyNominalSampleRate,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(listeningTargetDeviceID, &addr, DispatchQueue.main, block)
            targetRateListenerBlock = nil
        }
        listeningTargetDeviceID = kAudioObjectUnknown
    }

    private func notifyChanged() {
        DispatchQueue.main.async { [weak self] in
            self?.onStateChanged?()
        }
    }
}

// MARK: - Low-Level CoreAudio Helpers

enum CoreAudioHelper {
    static func enumerateOutputDevices() -> [AudioDeviceInfo] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else {
            return []
        }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
            return []
        }

        var result: [AudioDeviceInfo] = []
        for id in ids {
            guard hasOutputStreams(id) else { continue }
            let uid = getStringProperty(id, selector: kAudioDevicePropertyDeviceUID) ?? ""
            let name = getStringProperty(id, selector: kAudioObjectPropertyName) ?? "Unknown Audio Device"
            let transport = getUInt32Property(id, selector: kAudioDevicePropertyTransportType) ?? kAudioDeviceTransportTypeUnknown
            let isVirtual = (uid == AudioProxyController.virtualDeviceUID)
            let hasVol = hasSettableVolumeControl(id)
            let rate = getNominalSampleRate(id)
            result.append(AudioDeviceInfo(
                id: id,
                uid: uid,
                name: name,
                transportType: transport,
                hasNativeVolumeControl: hasVol,
                sampleRate: rate,
                isVirtualProxy: isVirtual
            ))
        }
        return result
    }

    static func translateUIDToDevice(_ uid: String) -> AudioDeviceID {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let cfUID = uid as CFString
        return withExtendedLifetime(cfUID) {
            var ref: Unmanaged<CFString> = Unmanaged.passUnretained(cfUID)
            var deviceID: AudioDeviceID = kAudioObjectUnknown
            var size = UInt32(MemoryLayout<AudioDeviceID>.size)
            let err = withUnsafePointer(to: &ref) { ptr in
                AudioObjectGetPropertyData(
                    AudioObjectID(kAudioObjectSystemObject),
                    &addr,
                    UInt32(MemoryLayout<Unmanaged<CFString>>.size),
                    ptr,
                    &size,
                    &deviceID
                )
            }
            return (err == noErr) ? deviceID : kAudioObjectUnknown
        }
    }

    static func getDefaultOutputDevice() -> AudioDeviceID {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var id: AudioDeviceID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr else {
            return kAudioObjectUnknown
        }
        return id
    }

    static func getDefaultSystemOutputDevice() -> AudioDeviceID {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var id: AudioDeviceID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr else {
            return kAudioObjectUnknown
        }
        return id
    }

    static func setDefaultOutputDevice(_ id: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dev = id
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &dev) == noErr
    }

    static func setDefaultSystemOutputDevice(_ id: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dev = id
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &dev) == noErr
    }

    static func hasOutputStreams(_ deviceID: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr, size > 0 else {
            return false
        }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, raw) == noErr else {
            return false
        }
        let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return abl.contains(where: { $0.mNumberChannels > 0 })
    }

    static func hasSettableVolumeControl(_ deviceID: AudioDeviceID) -> Bool {
        var virtualAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(deviceID, &virtualAddr) {
            var settable: DarwinBoolean = false
            if AudioObjectIsPropertySettable(deviceID, &virtualAddr, &settable) == noErr && settable.boolValue {
                return true
            }
        }

        for element: AudioObjectPropertyElement in [kAudioObjectPropertyElementMain, 1] {
            var volAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: element
            )
            if AudioObjectHasProperty(deviceID, &volAddr) {
                var settable: DarwinBoolean = false
                if AudioObjectIsPropertySettable(deviceID, &volAddr, &settable) == noErr && settable.boolValue {
                    return true
                }
            }
        }
        return false
    }

    static func isDeviceRunningSomewhere(_ deviceID: AudioDeviceID) -> Bool {
        return (getUInt32Property(deviceID, selector: kAudioDevicePropertyDeviceIsRunningSomewhere) ?? 0) != 0
    }

    static func getNominalSampleRate(_ deviceID: AudioDeviceID) -> Double {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Float64 = 48000.0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &rate) == noErr else {
            return 48000.0
        }
        return rate
    }

    static func setNominalSampleRate(_ deviceID: AudioDeviceID, rate: Double) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var val: Float64 = rate
        return AudioObjectSetPropertyData(deviceID, &addr, 0, nil, UInt32(MemoryLayout<Float64>.size), &val) == noErr
    }

    static func getDeviceVolume(_ deviceID: AudioDeviceID) -> Float? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var vol: Float32 = 0.0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &vol) == noErr else {
            return nil
        }
        return vol
    }

    static func setDeviceVolume(_ deviceID: AudioDeviceID, scalar: Float) {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var vol: Float32 = min(max(scalar, 0.0), 1.0)
        _ = AudioObjectSetPropertyData(deviceID, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &vol)
    }

    static func getDeviceMuted(_ deviceID: AudioDeviceID) -> Bool? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var val: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &val) == noErr else {
            return nil
        }
        return val != 0
    }

    static func setDeviceMuted(_ deviceID: AudioDeviceID, muted: Bool) {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var val: UInt32 = muted ? 1 : 0
        _ = AudioObjectSetPropertyData(deviceID, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &val)
    }

    static func setVirtualDeviceName(_ deviceID: AudioDeviceID, name: String) {
        var addr = AudioObjectPropertyAddress(
            mSelector: AudioObjectPropertySelector(kDVPropertyDeviceNameOverride),
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let cfName = name as CFString
        withExtendedLifetime(cfName) {
            var ref: Unmanaged<CFString> = Unmanaged.passUnretained(cfName)
            withUnsafePointer(to: &ref) { ptr in
                _ = AudioObjectSetPropertyData(deviceID, &addr, 0, nil, UInt32(MemoryLayout<Unmanaged<CFString>>.size), ptr)
            }
        }
    }

    static func setVirtualDeviceHidden(_ deviceID: AudioDeviceID, hidden: Bool) {
        var addr = AudioObjectPropertyAddress(
            mSelector: AudioObjectPropertySelector(kDVPropertyDeviceHidden),
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let cfBool: CFBoolean = hidden ? kCFBooleanTrue : kCFBooleanFalse
        withExtendedLifetime(cfBool) {
            var ref: Unmanaged<CFBoolean> = Unmanaged.passUnretained(cfBool)
            withUnsafePointer(to: &ref) { ptr in
                _ = AudioObjectSetPropertyData(deviceID, &addr, 0, nil, UInt32(MemoryLayout<Unmanaged<CFBoolean>>.size), ptr)
            }
        }
    }

    private static func getStringProperty(_ deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &cfStr) == noErr,
              let str = cfStr?.takeRetainedValue() else {
            return nil
        }
        return str as String
    }

    private static func getUInt32Property(_ deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> UInt32? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var val: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &val) == noErr else {
            return nil
        }
        return val
    }
}
