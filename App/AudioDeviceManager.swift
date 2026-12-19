import Foundation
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

final class AudioProxyController {
    static let virtualDeviceUID = DV_DEVICE_UID
    static let defaultDeviceName = DV_DEFAULT_DEVICE_NAME

    private let logger = Logger(subsystem: "com.ray.DisplayVolume.app", category: "controller")
    private var engine: OpaquePointer?

    private(set) var outputDevices: [AudioDeviceInfo] = []
    private(set) var virtualDeviceID: AudioDeviceID = kAudioObjectUnknown
    private(set) var defaultOutputID: AudioDeviceID = kAudioObjectUnknown
    private(set) var activeTargetUID: String?
    private(set) var activeTargetName: String?
    private var lastNativeDeviceUID: String?
    private var pausedTargetUID: String?
    private var lastKnownSHMSessionID: UInt64 = 0
    private var needsVirtualStateResync = false

    private var idleStopWorkItem: DispatchWorkItem?
    private var isSwitchingDefault = false
    private var listeningVirtualDeviceID: AudioDeviceID = kAudioObjectUnknown
    private var virtualIOListenerBlock: AudioObjectPropertyListenerBlock?
    private var virtualVolumeListenerBlock: AudioObjectPropertyListenerBlock?
    private var virtualMuteListenerBlock: AudioObjectPropertyListenerBlock?
    private var listeningTargetDeviceID: AudioDeviceID = kAudioObjectUnknown
    private var targetRateListenerBlock: AudioObjectPropertyListenerBlock?
    private var systemDevicesListenerBlock: AudioObjectPropertyListenerBlock?
    private var systemDefaultListenerBlock: AudioObjectPropertyListenerBlock?

    var onStateChanged: (() -> Void)?

    private let defaults = UserDefaults.standard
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
        var s = DVEngineStats()
        if let eng = engine {
            dv_engine_get_stats(eng, &s)
        }
        return s
    }

    init() {
        engine = dv_engine_create()
    }

    deinit {
        shutdownAndRestore()
        if let eng = engine {
            dv_engine_destroy(eng)
            engine = nil
        }
    }

    func start() {
        installSystemListeners()
        refreshDevices()
        evaluateRouting(allowAutoTakeover: autoTakeoverEnabled)
        notifyChanged()
    }

    /// Cleanly restore macOS default output to real hardware before exiting.
    func shutdownAndRestore() {
        idleStopWorkItem?.cancel()
        idleStopWorkItem = nil

        if let eng = engine {
            dv_engine_stop(eng)
        }

        // If system default is currently our virtual proxy, switch back to real hardware so user never loses audio
        let currentDefault = CoreAudioHelper.getDefaultOutputDevice()
        let currentSysDefault = CoreAudioHelper.getDefaultSystemOutputDevice()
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
                    _ = CoreAudioHelper.setDefaultOutputDevice(restoreDev.id)
                }
                if currentSysDefault == virtualDeviceID {
                    _ = CoreAudioHelper.setDefaultSystemOutputDevice(restoreDev.id)
                }
            }
            CoreAudioHelper.setVirtualDeviceName(virtualDeviceID, name: Self.defaultDeviceName)
            CoreAudioHelper.setVirtualDeviceHidden(virtualDeviceID, hidden: false)
        }

        removeVirtualDeviceListeners()
        removeTargetDeviceListeners()
        removeSystemListeners()
    }

    // MARK: - User Actions

    func proxyDevice(uid: String) {
        guard virtualDeviceID != kAudioObjectUnknown else { return }
        guard let target = outputDevices.first(where: { $0.uid == uid && !$0.isVirtualProxy }) else { return }
        pausedTargetUID = nil
        activateProxy(for: target)
    }

    func switchBackToDirectOutput() {
        idleStopWorkItem?.cancel()
        idleStopWorkItem = nil
        if let eng = engine {
            dv_engine_stop(eng)
        }

        let targetToRestore = activeTargetUID.flatMap { uid in
            outputDevices.first(where: { $0.uid == uid })
        }

        pausedTargetUID = activeTargetUID
        activeTargetUID = nil
        activeTargetName = nil
        removeTargetDeviceListeners()

        if virtualDeviceID != kAudioObjectUnknown {
            CoreAudioHelper.setVirtualDeviceName(virtualDeviceID, name: Self.defaultDeviceName)
        }

        if let target = targetToRestore {
            isSwitchingDefault = true
            restoreDefaultAndSystemOutput(to: target.id)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.isSwitchingDefault = false
                self?.refreshDevices()
                self?.notifyChanged()
            }
        }
        notifyChanged()
    }

    func reconnectDriver() {
        if let eng = engine {
            _ = dv_engine_open_shm(eng)
        }
        refreshDevices()
        evaluateRouting(allowAutoTakeover: autoTakeoverEnabled)
        notifyChanged()
    }

    // MARK: - Routing Logic

    private func refreshDevices() {
        let all = CoreAudioHelper.enumerateOutputDevices()
        outputDevices = all
        defaultOutputID = CoreAudioHelper.getDefaultOutputDevice()

        let foundVirtual = all.first(where: { $0.isVirtualProxy })?.id ??
                           CoreAudioHelper.translateUIDToDevice(Self.virtualDeviceUID)
        virtualDeviceID = foundVirtual

        if let paused = pausedTargetUID,
           !all.contains(where: { $0.uid == paused }) {
            pausedTargetUID = nil
        }

        if virtualDeviceID != kAudioObjectUnknown {
            var shmSessionChanged = false
            if let eng = engine {
                _ = dv_engine_open_shm(eng)
                let sid = dv_engine_shm_session_id(eng)
                if sid != 0 && sid != lastKnownSHMSessionID {
                    if lastKnownSHMSessionID != 0 {
                        shmSessionChanged = true
                    }
                    lastKnownSHMSessionID = sid
                }
            }
            if shmSessionChanged {
                needsVirtualStateResync = true
                removeVirtualDeviceListeners()
                removeTargetDeviceListeners()
            }
            attachVirtualDeviceListenersIfNeeded(virtualDeviceID)
        } else {
            removeVirtualDeviceListeners()
        }

        updateVirtualDeviceVisibility()
    }

    private func evaluateRouting(allowAutoTakeover: Bool) {
        guard virtualDeviceID != kAudioObjectUnknown else {
            if let eng = engine { dv_engine_stop(eng) }
            activeTargetUID = nil
            activeTargetName = nil
            return
        }

        let currentDefault = CoreAudioHelper.getDefaultOutputDevice()
        defaultOutputID = currentDefault

        // Case 1: System default is currently our virtual proxy device
        if currentDefault == virtualDeviceID {
            // Verify our forwarding target still exists
            if let targetUID = activeTargetUID,
               let target = outputDevices.first(where: { $0.uid == targetUID }) {
                activeTargetName = target.name
                if needsVirtualStateResync {
                    needsVirtualStateResync = false
                    applyVirtualDeviceState(for: target)
                }
                attachTargetRateListener(target.id)
                syncForwardingRunningState(for: target)
                return
            }

            // Target was unplugged or not chosen yet -> try picking a connected external display
            if let ext = outputDevices.first(where: { $0.isExternalDisplay && $0.needsVolumeProxy && $0.uid != pausedTargetUID }) {
                activateProxy(for: ext)
                return
            }

            // No external display left -> restore native output (e.g. MacBook Speakers)
            logger.info("Target external display disconnected; restoring native output")
            if let eng = engine { dv_engine_stop(eng) }
            activeTargetUID = nil
            activeTargetName = nil
            removeTargetDeviceListeners()
            CoreAudioHelper.setVirtualDeviceName(virtualDeviceID, name: Self.defaultDeviceName)

            if let fallback = pickFallbackNativeDevice() {
                isSwitchingDefault = true
                restoreDefaultAndSystemOutput(to: fallback.id)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    self?.isSwitchingDefault = false
                    self?.refreshDevices()
                    self?.notifyChanged()
                }
            }
            updateVirtualDeviceVisibility()
            return
        }

        // Case 2: System default is a real device
        guard let currentDev = outputDevices.first(where: { $0.id == currentDefault }) else {
            if let eng = engine { dv_engine_stop(eng) }
            return
        }

        if currentDev.uid != pausedTargetUID {
            pausedTargetUID = nil
        }

        if currentDev.isExternalDisplay && currentDev.needsVolumeProxy && allowAutoTakeover && currentDev.uid != pausedTargetUID {
            logger.info("Auto-taking over external display: \(currentDev.name, privacy: .public)")
            activateProxy(for: currentDev)
            return
        }

        // User switched to a native-volume device (Speakers, AirPods, etc.) or direct output
        if currentDev.hasNativeVolumeControl {
            lastNativeDeviceUID = currentDev.uid
        }
        idleStopWorkItem?.cancel()
        idleStopWorkItem = nil
        if let eng = engine {
            dv_engine_stop(eng)
        }
        removeTargetDeviceListeners()
        if activeTargetUID != nil {
            activeTargetUID = nil
            activeTargetName = nil
            CoreAudioHelper.setVirtualDeviceName(virtualDeviceID, name: Self.defaultDeviceName)
        }
    }

    private func activateProxy(for target: AudioDeviceInfo) {
        guard virtualDeviceID != kAudioObjectUnknown else { return }

        activeTargetUID = target.uid
        activeTargetName = target.name
        needsVirtualStateResync = false

        applyVirtualDeviceState(for: target)

        attachTargetRateListener(target.id)

        // Switch macOS default output device (and system alert device if it was on the monitor)
        let currentSys = CoreAudioHelper.getDefaultSystemOutputDevice()
        isSwitchingDefault = true
        _ = CoreAudioHelper.setDefaultOutputDevice(virtualDeviceID)
        if currentSys == target.id {
            _ = CoreAudioHelper.setDefaultSystemOutputDevice(virtualDeviceID)
        }
        defaultOutputID = virtualDeviceID

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.isSwitchingDefault = false
        }

        // Start forwarding immediately if audio is playing (or pre-warm briefly)
        syncForwardingRunningState(for: target, forceStartIfRunning: true)
        notifyChanged()
    }

    private func syncForwardingRunningState(for target: AudioDeviceInfo, forceStartIfRunning: Bool = false) {
        guard let eng = engine, virtualDeviceID != kAudioObjectUnknown else { return }
        let virtualRunning = CoreAudioHelper.isDeviceRunningSomewhere(virtualDeviceID)

        if virtualRunning {
            idleStopWorkItem?.cancel()
            idleStopWorkItem = nil
            if !dv_engine_is_running(eng) || dv_engine_target_device(eng) != target.id {
                _ = dv_engine_start(eng, target.id)
            }
        } else if forceStartIfRunning {
            // Keep engine stopped when truly idle (0% CPU); listener will start it instantly on IO
            if dv_engine_is_running(eng) && dv_engine_target_device(eng) != target.id {
                dv_engine_stop(eng)
            }
        } else {
            // Debounce stop by 2.0s so short system UI sounds don't thrash hardware open/close
            if dv_engine_is_running(eng) && idleStopWorkItem == nil {
                let item = DispatchWorkItem { [weak self] in
                    guard let self = self, let eng = self.engine else { return }
                    self.idleStopWorkItem = nil
                    if self.virtualDeviceID != kAudioObjectUnknown &&
                       !CoreAudioHelper.isDeviceRunningSomewhere(self.virtualDeviceID) {
                        dv_engine_stop(eng)
                        self.notifyChanged()
                    }
                }
                idleStopWorkItem = item
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: item)
            }
        }
    }

    private func syncVirtualSampleRate(to targetRate: Double) {
        guard virtualDeviceID != kAudioObjectUnknown else { return }
        let supported: [Double] = [44100, 48000, 88200, 96000]
        if let match = supported.first(where: { abs($0 - targetRate) < 1.0 }) {
            let current = CoreAudioHelper.getNominalSampleRate(virtualDeviceID)
            if abs(current - match) >= 1.0 {
                _ = CoreAudioHelper.setNominalSampleRate(virtualDeviceID, rate: match)
            }
        }
    }

    private func updateVirtualDeviceVisibility() {
        guard virtualDeviceID != kAudioObjectUnknown else { return }
        let hasExternalDisplay = outputDevices.contains(where: { $0.isExternalDisplay })
        let currentlySelected = (defaultOutputID == virtualDeviceID)
        let shouldHide = hideWhenNoDisplay && !hasExternalDisplay && !currentlySelected
        CoreAudioHelper.setVirtualDeviceHidden(virtualDeviceID, hidden: shouldHide)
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
        CoreAudioHelper.setVirtualDeviceHidden(virtualDeviceID, hidden: false)
        let proxyDisplayName = "\(target.name) (系统音量)"
        CoreAudioHelper.setVirtualDeviceName(virtualDeviceID, name: proxyDisplayName)
        syncVirtualSampleRate(to: target.sampleRate)
        let savedVol = loadSavedVolume(for: target.uid)
        CoreAudioHelper.setDeviceVolume(virtualDeviceID, scalar: savedVol)
        let savedMute = loadSavedMute(for: target.uid)
        CoreAudioHelper.setDeviceMuted(virtualDeviceID, muted: savedMute)
    }

    private func restoreDefaultAndSystemOutput(to targetID: AudioDeviceID) {
        _ = CoreAudioHelper.setDefaultOutputDevice(targetID)
        if virtualDeviceID != kAudioObjectUnknown &&
           CoreAudioHelper.getDefaultSystemOutputDevice() == virtualDeviceID {
            _ = CoreAudioHelper.setDefaultSystemOutputDevice(targetID)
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
        if let vol = CoreAudioHelper.getDeviceVolume(virtualDeviceID) {
            defaults.set(vol, forKey: keySavedVolumePrefix + uid)
        }
    }

    private func loadSavedMute(for uid: String) -> Bool {
        return defaults.bool(forKey: keySavedMutePrefix + uid)
    }

    private func saveCurrentMuteForActiveTarget() {
        guard let uid = activeTargetUID, virtualDeviceID != kAudioObjectUnknown else { return }
        if let muted = CoreAudioHelper.getDeviceMuted(virtualDeviceID) {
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
            guard let self = self else { return }
            self.refreshDevices()
            self.evaluateRouting(allowAutoTakeover: self.autoTakeoverEnabled)
            self.notifyChanged()
        }
        systemDevicesListenerBlock = devBlock
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &devAddr, DispatchQueue.main, devBlock)

        var defAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let defBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self = self else { return }
            if self.isSwitchingDefault { return }
            self.refreshDevices()
            self.evaluateRouting(allowAutoTakeover: self.autoTakeoverEnabled)
            self.notifyChanged()
        }
        systemDefaultListenerBlock = defBlock
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defAddr, DispatchQueue.main, defBlock)
    }

    private func removeSystemListeners() {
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
            guard let self = self else { return }
            if let targetUID = self.activeTargetUID,
               let target = self.outputDevices.first(where: { $0.uid == targetUID }),
               self.defaultOutputID == self.virtualDeviceID {
                self.syncForwardingRunningState(for: target)
                self.notifyChanged()
            }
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
            let newRate = CoreAudioHelper.getNominalSampleRate(deviceID)
            self.syncVirtualSampleRate(to: newRate)
            if let eng = self.engine, dv_engine_is_running(eng) {
                dv_engine_stop(eng)
                _ = dv_engine_start(eng, deviceID)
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
