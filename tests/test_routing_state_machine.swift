import Foundation
import CoreAudio

// MARK: - Deterministic Mock HAL & Engine for AudioProxyController Regression Tests

final class MockHALBackend: AudioHALBackend {
    var devices: [AudioDeviceInfo] = []
    var defaultOutputID: AudioDeviceID = kAudioObjectUnknown
    var defaultSystemOutputID: AudioDeviceID = kAudioObjectUnknown
    var runningDevices: Set<AudioDeviceID> = []
    var sampleRates: [AudioDeviceID: Double] = [:]
    var volumes: [AudioDeviceID: Float] = [:]
    var mutes: [AudioDeviceID: Bool] = [:]
    var virtualDeviceName: String = AudioProxyController.defaultDeviceName
    var virtualDeviceHidden: Bool = false

    func enumerateOutputDevices() -> [AudioDeviceInfo] { devices }
    func translateUIDToDevice(_ uid: String) -> AudioDeviceID {
        devices.first(where: { $0.uid == uid })?.id ?? kAudioObjectUnknown
    }
    func getDefaultOutputDevice() -> AudioDeviceID { defaultOutputID }
    func getDefaultSystemOutputDevice() -> AudioDeviceID { defaultSystemOutputID }
    @discardableResult func setDefaultOutputDevice(_ id: AudioDeviceID) -> Bool {
        defaultOutputID = id
        return true
    }
    @discardableResult func setDefaultSystemOutputDevice(_ id: AudioDeviceID) -> Bool {
        defaultSystemOutputID = id
        return true
    }
    func isDeviceRunningSomewhere(_ deviceID: AudioDeviceID) -> Bool {
        runningDevices.contains(deviceID)
    }
    func getNominalSampleRate(_ deviceID: AudioDeviceID) -> Double {
        sampleRates[deviceID] ?? devices.first(where: { $0.id == deviceID })?.sampleRate ?? 48000.0
    }
    @discardableResult func setNominalSampleRate(_ deviceID: AudioDeviceID, rate: Double) -> Bool {
        sampleRates[deviceID] = rate
        return true
    }
    func getDeviceVolume(_ deviceID: AudioDeviceID) -> Float? { volumes[deviceID] }
    func setDeviceVolume(_ deviceID: AudioDeviceID, scalar: Float) { volumes[deviceID] = scalar }
    func getDeviceMuted(_ deviceID: AudioDeviceID) -> Bool? { mutes[deviceID] }
    func setDeviceMuted(_ deviceID: AudioDeviceID, muted: Bool) { mutes[deviceID] = muted }
    func setVirtualDeviceName(_ deviceID: AudioDeviceID, name: String) { virtualDeviceName = name }
    func setVirtualDeviceHidden(_ deviceID: AudioDeviceID, hidden: Bool) { virtualDeviceHidden = hidden }
}

final class MockForwardingEngine: AudioForwardingEngine {
    var shmSession: UInt64 = 100
    var running = false
    var currentTarget: AudioDeviceID = kAudioObjectUnknown
    var startFailuresRemaining = 0
    var startAttempts = 0

    @discardableResult func openSHM() -> Bool { true }
    func shmSessionID() -> UInt64 { shmSession }
    @discardableResult func start(targetDeviceID: AudioDeviceID) -> Bool {
        startAttempts += 1
        if startFailuresRemaining > 0 {
            startFailuresRemaining -= 1
            return false
        }
        running = true
        currentTarget = targetDeviceID
        return true
    }
    func stop() {
        running = false
        currentTarget = kAudioObjectUnknown
    }
    func isRunning() -> Bool { running }
    func targetDevice() -> AudioDeviceID { currentTarget }
    func getStats() -> DVEngineStats {
        var s = DVEngineStats()
        s.shm_connected = true
        s.running = running
        return s
    }
}

func pumpMainRunLoop(seconds: TimeInterval) {
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
}

let virtualDev = AudioDeviceInfo(
    id: 117,
    uid: AudioProxyController.virtualDeviceUID,
    name: AudioProxyController.defaultDeviceName,
    transportType: kAudioDeviceTransportTypeVirtual,
    hasNativeVolumeControl: true,
    sampleRate: 48000,
    isVirtualProxy: true
)
let monitorDev = AudioDeviceInfo(
    id: 49,
    uid: "506C0227-0000-0000-1622-0104B53C2278",
    name: "R27U81",
    transportType: kAudioDeviceTransportTypeDisplayPort,
    hasNativeVolumeControl: false,
    sampleRate: 48000,
    isVirtualProxy: false
)
let monitorDevReattached = AudioDeviceInfo(
    id: 205, // macOS often assigns a fresh AudioDeviceID after DP deep sleep/wake!
    uid: "506C0227-0000-0000-1622-0104B53C2278",
    name: "R27U81",
    transportType: kAudioDeviceTransportTypeDisplayPort,
    hasNativeVolumeControl: false,
    sampleRate: 48000,
    isVirtualProxy: false
)
let builtInHeadphone = AudioDeviceInfo(
    id: 128,
    uid: "BuiltInHeadphoneOutputDevice",
    name: "外置耳机",
    transportType: kAudioDeviceTransportTypeBuiltIn,
    hasNativeVolumeControl: true,
    sampleRate: 48000,
    isVirtualProxy: false
)
let airPodsDev = AudioDeviceInfo(
    id: 300,
    uid: "AA-BB-CC-DD-EE-FF:output",
    name: "AirPods Pro",
    transportType: kAudioDeviceTransportTypeBluetooth,
    hasNativeVolumeControl: true,
    sampleRate: 48000,
    isVirtualProxy: false
)

var failures = 0

func expect(_ cond: Bool, _ testName: String, _ detail: String = "") {
    if cond {
        print("PASS: \(testName)")
    } else {
        print("FAIL: \(testName) \(detail)")
        failures += 1
    }
}

func makeController(_ hal: MockHALBackend, _ eng: MockForwardingEngine) -> AudioProxyController {
    let suite = "com.ray.DisplayVolume.test.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    let ctrl = AudioProxyController(hal: hal, engine: eng, defaults: defaults, registerSystemHooks: false)
    ctrl.switchSettleDelay = 0.05
    ctrl.idleStopDelay = 0.05
    ctrl.disconnectFallbackDelay = 0.05
    ctrl.startRetryDelays = [0.05, 0.1]
    return ctrl
}

@main
enum RoutingTestRunner {
static func main() {
// -----------------------------------------------------------------------------
// Test 1 (Exact user bug): Long display sleep drops R27U81 -> auto fallback to
// BuiltInHeadphoneOutputDevice (icon becomes `display`) -> monitor wakes up &
// reappears with a new AudioDeviceID -> MUST auto-reclaim R27U81 and play audio!
// -----------------------------------------------------------------------------
do {
    let hal = MockHALBackend()
    let eng = MockForwardingEngine()
    hal.devices = [monitorDev, builtInHeadphone, virtualDev]
    hal.defaultOutputID = monitorDev.id
    hal.defaultSystemOutputID = builtInHeadphone.id

    let ctrl = makeController(hal, eng)
    ctrl.start()
    pumpMainRunLoop(seconds: 0.08)
    expect(ctrl.isProxying && ctrl.activeTargetUID == monitorDev.uid, "T1.setup: initial auto-takeover of R27U81")

    // Long idle -> monitor enters DisplayPort deep sleep and disappears from CoreAudio
    hal.devices = [builtInHeadphone, virtualDev]
    ctrl.handleDevicesChanged()
    pumpMainRunLoop(seconds: 0.25) // Wait past any disconnect debounce + switch settle

    expect(!ctrl.isProxying && hal.defaultOutputID == builtInHeadphone.id,
           "T1.sleep: fell back cleanly to built-in output while monitor asleep",
           "(isProxying=\(ctrl.isProxying), default=\(hal.defaultOutputID))")

    // User returns -> monitor wakes up and reappears in CoreAudio (macOS keeps default on fallback!)
    hal.devices = [monitorDevReattached, builtInHeadphone, virtualDev]
    ctrl.handleDevicesChanged()
    pumpMainRunLoop(seconds: 0.08)

    expect(ctrl.isProxying && ctrl.activeTargetUID == monitorDev.uid && hal.defaultOutputID == virtualDev.id,
           "T1.wake: auto-reclaimed R27U81 after display sleep without manual menu click",
           "(isProxying=\(ctrl.isProxying), activeTarget=\(ctrl.activeTargetUID ?? "nil"), default=\(hal.defaultOutputID))")

    // User plays audio -> forwarding engine must wake immediately on new device ID 205
    hal.runningDevices.insert(virtualDev.id)
    ctrl.handleVirtualIOChanged()
    expect(eng.isRunning() && eng.targetDevice() == monitorDevReattached.id,
           "T1.play: audio forwarding wakes immediately to reattached R27U81 (ID 205)",
           "(running=\(eng.isRunning()), target=\(eng.targetDevice()))")
}

// -----------------------------------------------------------------------------
// Test 2 (HPD Blip during switchSettleDelay): Monitor briefly drops and comes
// back while isSwitchingDefault is active -> MUST NOT get stuck on `display`!
// -----------------------------------------------------------------------------
do {
    let hal = MockHALBackend()
    let eng = MockForwardingEngine()
    hal.devices = [monitorDev, builtInHeadphone, virtualDev]
    hal.defaultOutputID = monitorDev.id

    let ctrl = makeController(hal, eng)
    ctrl.switchSettleDelay = 0.15
    ctrl.start()
    pumpMainRunLoop(seconds: 0.18)

    // Brief DisplayPort HPD drop & quick recovery
    hal.devices = [builtInHeadphone, virtualDev]
    ctrl.handleDevicesChanged()
    pumpMainRunLoop(seconds: 0.02)

    // Monitor comes back right away (macOS switches default to monitorDevReattached during settle window)
    hal.devices = [monitorDevReattached, builtInHeadphone, virtualDev]
    hal.defaultOutputID = monitorDevReattached.id
    ctrl.handleDefaultOutputChanged()
    pumpMainRunLoop(seconds: 0.25)

    expect(ctrl.isProxying && ctrl.activeTargetUID == monitorDev.uid && hal.defaultOutputID == virtualDev.id,
           "T2.hpd_blip: stays proxying across brief DP HPD drop during settle window",
           "(isProxying=\(ctrl.isProxying), activeTarget=\(ctrl.activeTargetUID ?? "nil"), default=\(hal.defaultOutputID))")
}

// -----------------------------------------------------------------------------
// Test 3 (Control: Manual AirPods switch): User manually switches to AirPods
// while monitor is connected -> MUST NOT hijack audio back to R27U81!
// -----------------------------------------------------------------------------
do {
    let hal = MockHALBackend()
    let eng = MockForwardingEngine()
    hal.devices = [monitorDev, builtInHeadphone, airPodsDev, virtualDev]
    hal.defaultOutputID = monitorDev.id

    let ctrl = makeController(hal, eng)
    ctrl.start()
    pumpMainRunLoop(seconds: 0.08)

    // User manually selects AirPods in Control Center
    hal.defaultOutputID = airPodsDev.id
    ctrl.handleDefaultOutputChanged()
    pumpMainRunLoop(seconds: 0.05)

    // Unrelated device event fires later
    ctrl.handleDevicesChanged()
    pumpMainRunLoop(seconds: 0.05)

    expect(!ctrl.isProxying && hal.defaultOutputID == airPodsDev.id,
           "T3.airpods: respects manual switch to AirPods (no auto-hijack)",
           "(isProxying=\(ctrl.isProxying), default=\(hal.defaultOutputID))")
}

// -----------------------------------------------------------------------------
// Test 4 (Control: User switches to AirPods while monitor is asleep -> waking
// monitor must NOT steal audio from AirPods!)
// -----------------------------------------------------------------------------
do {
    let hal = MockHALBackend()
    let eng = MockForwardingEngine()
    hal.devices = [monitorDev, builtInHeadphone, airPodsDev, virtualDev]
    hal.defaultOutputID = monitorDev.id

    let ctrl = makeController(hal, eng)
    ctrl.start()
    pumpMainRunLoop(seconds: 0.08)

    // Monitor goes to sleep -> automatic fallback to builtInHeadphone
    hal.devices = [builtInHeadphone, airPodsDev, virtualDev]
    ctrl.handleDevicesChanged()
    pumpMainRunLoop(seconds: 0.25)

    // While monitor is asleep, user intentionally switches to AirPods
    hal.defaultOutputID = airPodsDev.id
    ctrl.handleDefaultOutputChanged()

    // Monitor wakes up -> must NOT rip audio away from AirPods!
    hal.devices = [monitorDevReattached, builtInHeadphone, airPodsDev, virtualDev]
    ctrl.handleDevicesChanged()
    pumpMainRunLoop(seconds: 0.08)

    expect(!ctrl.isProxying && hal.defaultOutputID == airPodsDev.id,
           "T4.airpods_during_sleep: does not steal audio from AirPods on monitor wake",
           "(isProxying=\(ctrl.isProxying), default=\(hal.defaultOutputID))")
}

// -----------------------------------------------------------------------------
// Test 5 (Transient AUHAL start failure on display wake): First dv_engine_start
// fails during DP handshake while audio keeps playing -> MUST auto-retry!
// -----------------------------------------------------------------------------
do {
    let hal = MockHALBackend()
    let eng = MockForwardingEngine()
    hal.devices = [monitorDev, builtInHeadphone, virtualDev]
    hal.defaultOutputID = monitorDev.id

    let ctrl = makeController(hal, eng)
    ctrl.start()
    pumpMainRunLoop(seconds: 0.08)

    // First start fails transiently (monitor DP sink still handshaking), second succeeds
    eng.startFailuresRemaining = 1
    hal.runningDevices.insert(virtualDev.id)
    ctrl.handleVirtualIOChanged()
    pumpMainRunLoop(seconds: 0.6)

    expect(eng.isRunning() && eng.targetDevice() == monitorDev.id && eng.startAttempts >= 2,
           "T5.start_retry: retries dv_engine_start automatically after transient wake error",
           "(running=\(eng.isRunning()), attempts=\(eng.startAttempts))")
}

// -----------------------------------------------------------------------------
// Test 6 (Audio starts while default is virtual device & activeTargetUID was lost):
// Must auto-bind external display and start forwarding instead of dropping audio!
// -----------------------------------------------------------------------------
do {
    let hal = MockHALBackend()
    let eng = MockForwardingEngine()
    hal.devices = [builtInHeadphone, virtualDev]
    hal.defaultOutputID = virtualDev.id

    let ctrl = makeController(hal, eng)
    // Start with virtual device selected but no monitor yet -> fallback
    ctrl.start()
    pumpMainRunLoop(seconds: 0.25)

    // Suppose macOS left default on virtualDev somehow while monitor returned
    hal.devices = [monitorDev, builtInHeadphone, virtualDev]
    hal.defaultOutputID = virtualDev.id
    hal.runningDevices.insert(virtualDev.id)
    ctrl.handleVirtualIOChanged()
    pumpMainRunLoop(seconds: 0.08)

    expect(ctrl.isProxying && eng.isRunning() && eng.targetDevice() == monitorDev.id,
           "T6.io_recover: IO start recovers proxy if activeTargetUID was nil",
           "(isProxying=\(ctrl.isProxying), running=\(eng.isRunning()))")
}

// -----------------------------------------------------------------------------
// Test 7 (Short DP HPD blip < disconnectFallbackDelay): Must absorb blip
// without flapping macOS default output away from virtualDev at all!
// -----------------------------------------------------------------------------
do {
    let hal = MockHALBackend()
    let eng = MockForwardingEngine()
    hal.devices = [monitorDev, builtInHeadphone, virtualDev]
    hal.defaultOutputID = monitorDev.id

    let ctrl = makeController(hal, eng)
    ctrl.disconnectFallbackDelay = 0.15
    ctrl.start()
    pumpMainRunLoop(seconds: 0.08)

    hal.runningDevices.insert(virtualDev.id)
    ctrl.handleVirtualIOChanged()
    expect(eng.isRunning(), "T7.setup: engine running before brief HPD blip")

    // Monitor disappears briefly (< 0.15s) then comes back with new ID
    hal.devices = [builtInHeadphone, virtualDev]
    ctrl.handleDevicesChanged()
    expect(!eng.isRunning() && hal.defaultOutputID == virtualDev.id,
           "T7.during_blip: engine paused immediately while default stays on virtualDev",
           "(running=\(eng.isRunning()), default=\(hal.defaultOutputID))")

    pumpMainRunLoop(seconds: 0.04)
    hal.devices = [monitorDevReattached, builtInHeadphone, virtualDev]
    ctrl.handleDevicesChanged()
    pumpMainRunLoop(seconds: 0.16)

    expect(ctrl.isProxying && hal.defaultOutputID == virtualDev.id && eng.isRunning() && eng.targetDevice() == monitorDevReattached.id,
           "T7.after_blip: absorbed HPD blip seamlessly and resumed on new device ID",
           "(isProxying=\(ctrl.isProxying), default=\(hal.defaultOutputID), running=\(eng.isRunning()), target=\(eng.targetDevice()))")
}

// -----------------------------------------------------------------------------
// Test 8 (OS itself falls back to built-in while monitor vanishes on sleep):
// Even if macOS changes default before disconnectFallbackDelay completes,
// waking monitor must still auto-reclaim!
// -----------------------------------------------------------------------------
do {
    let hal = MockHALBackend()
    let eng = MockForwardingEngine()
    hal.devices = [monitorDev, builtInHeadphone, virtualDev]
    hal.defaultOutputID = monitorDev.id

    let ctrl = makeController(hal, eng)
    ctrl.disconnectFallbackDelay = 0.2
    ctrl.start()
    pumpMainRunLoop(seconds: 0.08)

    // Monitor vanishes and macOS simultaneously moves default to builtInHeadphone
    hal.devices = [builtInHeadphone, virtualDev]
    hal.defaultOutputID = builtInHeadphone.id
    ctrl.handleDefaultOutputChanged()
    pumpMainRunLoop(seconds: 0.05)

    // Monitor wakes up later
    hal.devices = [monitorDevReattached, builtInHeadphone, virtualDev]
    ctrl.handleSystemOrScreenWake()
    pumpMainRunLoop(seconds: 0.08)

    expect(ctrl.isProxying && ctrl.activeTargetUID == monitorDev.uid && hal.defaultOutputID == virtualDev.id,
           "T8.os_fallback_during_sleep: auto-reclaims monitor after OS built-in fallback",
           "(isProxying=\(ctrl.isProxying), activeTarget=\(ctrl.activeTargetUID ?? "nil"), default=\(hal.defaultOutputID))")
}

// -----------------------------------------------------------------------------
// Test 9 (Control: User manually switches to built-in headphone while monitor
// is STILL connected -> MUST NOT hijack back to monitor!)
// -----------------------------------------------------------------------------
do {
    let hal = MockHALBackend()
    let eng = MockForwardingEngine()
    hal.devices = [monitorDev, builtInHeadphone, virtualDev]
    hal.defaultOutputID = monitorDev.id

    let ctrl = makeController(hal, eng)
    ctrl.start()
    pumpMainRunLoop(seconds: 0.08)

    // User explicitly selects 外置耳机 while R27U81 is still connected
    hal.defaultOutputID = builtInHeadphone.id
    ctrl.handleDefaultOutputChanged()
    pumpMainRunLoop(seconds: 0.05)

    // Later device refresh or wake event must NOT steal audio from 外置耳机
    ctrl.handleDevicesChanged()
    pumpMainRunLoop(seconds: 0.05)

    expect(!ctrl.isProxying && hal.defaultOutputID == builtInHeadphone.id,
           "T9.manual_builtin_switch: respects manual switch to built-in headphone",
           "(isProxying=\(ctrl.isProxying), default=\(hal.defaultOutputID))")
}

print("\nTotal routing test failures: \(failures)")
exit(failures == 0 ? 0 : 1)
}
}
