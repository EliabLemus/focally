import CoreAudio
import Foundation
import Testing

@testable import Focally

// Sentinel pin regression tests (fix/sentinel-pin): a duplex device whose
// device-level running flag is true due to OUTPUT playback (macOS 26 ignores
// the scope qualifier on kAudioDevicePropertyDeviceIsRunningSomewhere) must
// not keep the unknown-capture sentinel alive, and the sentinel belt must
// expire it after the quiet window when the input side is silent.

// MARK: - Fakes (per-file private, per the repo test pattern)

/// Table-based fake of the raw CoreAudio property layer: absent keys are
/// HAL errors ('who?'), exactly like the real reader.
private final class FakeAudioPropertyReader: AudioPropertyReading {
    struct PropKey: Hashable {
        let object: UInt32
        let selector: UInt32
        let scope: UInt32
    }

    var lists: [PropKey: [UInt32]] = [:]
    var values: [PropKey: UInt32] = [:]
    var strings: [PropKey: String] = [:]
    var failedSets: Set<PropKey> = []

    private func key(_ object: UInt32, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> PropKey {
        PropKey(object: object, selector: selector, scope: scope)
    }

    func objectList(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope) -> [AudioObjectID]? {
        lists[key(objectID, selector, scope)]
    }

    func u32Value(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope) -> UInt32? {
        values[key(objectID, selector, scope)]
    }

    func stringValue(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        strings[PropKey(object: objectID, selector: selector, scope: kAudioObjectPropertyScopeGlobal)]
    }

    @discardableResult
    func setU32Value(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope, value: UInt32) -> Bool {
        let k = key(objectID, selector, scope)
        guard !failedSets.contains(k) else { return false }
        values[k] = value
        return true
    }
}

@MainActor
private final class MinimalDeviceListener: MediaDeviceListening {
    func enumeratedDeviceIDs() -> [MediaDeviceID] { [] }
    func addListener(for device: MediaDeviceID, onChange: @escaping @MainActor () -> Void) -> MediaListenerToken {
        MediaListenerToken(device: device)
    }
    func removeListener(_ token: MediaListenerToken) {}
    func isDeviceRunning(_ device: MediaDeviceID) -> Bool { false }
}

@MainActor
private final class SentinelAttributor: CallProcessAttributing {
    var bundleIDs: [String] = []
    func capturingBundleIdentifiers() -> [String] { bundleIDs }
}

/// Manual clock: the belt measures elapsed quiet time with `now`.
private final class ManualClock {
    var current = Date(timeIntervalSince1970: 1_000_000)
    func advance(_ interval: TimeInterval) { current = current.addingTimeInterval(interval) }
}

/// Manual scheduler: pending closures fire when `advance` covers their delay.
@MainActor
private final class ManualScheduler {
    let clock = ManualClock()
    private var pending: [(delay: TimeInterval, action: @MainActor () -> Void)] = []

    func schedule(_ delay: TimeInterval, _ action: @escaping @MainActor () -> Void) {
        pending.append((delay, action))
    }

    func cancel(_ id: UUID) {}

    func advance(_ interval: TimeInterval) {
        let due = pending.filter { $0.delay <= interval }
        pending.removeAll { $0.delay <= interval }
        clock.advance(interval)
        for item in due { item.action() }
    }
}

// MARK: - Device-level fallback (anyInputDeviceRunning / sentinel re-pin)

@MainActor
final class UnknownCaptureSentinelTests {
    private let system = AudioObjectID(kAudioObjectSystemObject)
    private let duplexDevice: AudioObjectID = 50
    private let duplexInputStream: AudioObjectID = 51
    private let outputOnlyDevice: AudioObjectID = 60

    /// The v0.14.5 owner-reported scenario: duplex device (input streams
    /// present) whose device-level 'gone' is 1 because OUTPUT is playing
    /// (scope ignored on macOS 26), VAD reports no voice → input is NOT
    /// running → no sentinel, no pin.
    private func duplexPlaybackReader(voiceDetected: UInt32?) -> FakeAudioPropertyReader {
        let reader = FakeAudioPropertyReader()
        reader.lists[key(system, kAudioHardwarePropertyDevices, .global)] = [duplexDevice]
        reader.lists[key(duplexDevice, kAudioDevicePropertyStreams, .input)] = [duplexInputStream]
        reader.values[key(duplexDevice, kAudioDevicePropertyDeviceIsRunningSomewhere, .input)] = 1
        if let voiceDetected {
            reader.values[key(duplexDevice, kAudioDevicePropertyVoiceActivityDetectionEnable, .input)] = 1
            reader.values[key(duplexDevice, kAudioDevicePropertyVoiceActivityDetectionState, .input)] = voiceDetected
        }
        return reader
    }

    private func key(_ object: UInt32, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> FakeAudioPropertyReader.PropKey {
        FakeAudioPropertyReader.PropKey(object: object, selector: selector, scope: scope)
    }

    @Test("duplex device playing output (gone=1, no voice) does not count as input running")
    func duplexPlaybackIsNotInputRunning() {
        let reader = duplexPlaybackReader(voiceDetected: 0)
        #expect(!SystemCallProcessAttributor.anyInputDeviceRunning(reader: reader))
    }

    @Test("duplex device playing output does not re-pin the sentinel via the query-failed fallback")
    func duplexPlaybackDoesNotYieldSentinel() {
        let reader = duplexPlaybackReader(voiceDetected: 0)
        // Process-object query fails (transient coreaudiod state) → the
        // device-level fallback decides; it must not report the sentinel.
        let attributor = SystemCallProcessAttributor(reader: reader)
        #expect(attributor.capturingBundleIdentifiers().isEmpty)
    }

    @Test("duplex device with voice activity counts as input running")
    func duplexDeviceWithVoiceIsInputRunning() {
        let reader = duplexPlaybackReader(voiceDetected: 1)
        #expect(SystemCallProcessAttributor.anyInputDeviceRunning(reader: reader))
    }

    @Test("per-stream running truth is authoritative when the HAL supports it")
    func perStreamRunningCountsEvenWithoutVAD() {
        let reader = duplexPlaybackReader(voiceDetected: nil)
        reader.values[key(duplexInputStream, kAudioDevicePropertyDeviceIsRunningSomewhere, .input)] = 1
        #expect(SystemCallProcessAttributor.anyInputDeviceRunning(reader: reader))
    }

    @Test("output-only device running never counts (9298f90 behavior kept)")
    func outputOnlyDeviceNeverCounts() {
        let reader = FakeAudioPropertyReader()
        reader.lists[key(system, kAudioHardwarePropertyDevices, .global)] = [outputOnlyDevice]
        reader.values[key(outputOnlyDevice, kAudioDevicePropertyDeviceIsRunningSomewhere, .input)] = 1
        #expect(!SystemCallProcessAttributor.anyInputDeviceRunning(reader: reader))
    }

    // MARK: - Belt VAD sampling across ALL input devices

    /// Two input devices: voice on the SECOND (headset) while the first
    /// (built-in) stays silent must keep the belt re-armed — sampling only
    /// the first device would expire a live sentinel-only call.
    private func twoInputDeviceReader(voiceOnSecond: UInt32?, vadOnFirst: UInt32?) -> FakeAudioPropertyReader {
        let reader = FakeAudioPropertyReader()
        let firstDevice: AudioObjectID = 70
        let secondDevice: AudioObjectID = 80
        reader.lists[key(system, kAudioHardwarePropertyDevices, .global)] = [firstDevice, secondDevice]
        reader.lists[key(firstDevice, kAudioDevicePropertyStreams, .input)] = [71]
        reader.lists[key(secondDevice, kAudioDevicePropertyStreams, .input)] = [81]
        if let vadOnFirst {
            reader.values[key(firstDevice, kAudioDevicePropertyVoiceActivityDetectionEnable, .input)] = 1
            reader.values[key(firstDevice, kAudioDevicePropertyVoiceActivityDetectionState, .input)] = vadOnFirst
        }
        if let voiceOnSecond {
            reader.values[key(secondDevice, kAudioDevicePropertyVoiceActivityDetectionEnable, .input)] = 1
            reader.values[key(secondDevice, kAudioDevicePropertyVoiceActivityDetectionState, .input)] = voiceOnSecond
        }
        return reader
    }

    @Test("voice on a non-first input device still counts as input activity")
    func voiceOnSecondInputDeviceIsDetected() {
        let reader = twoInputDeviceReader(voiceOnSecond: 1, vadOnFirst: 0)
        #expect(SystemCallProcessAttributor.anyInputDeviceVoiceDetected(reader: reader) == true)
    }

    @Test("silent first device with VAD, second without VAD → quiet input")
    func silentFirstDeviceWithVadReportsQuiet() {
        let reader = twoInputDeviceReader(voiceOnSecond: nil, vadOnFirst: 0)
        #expect(SystemCallProcessAttributor.anyInputDeviceVoiceDetected(reader: reader) == false)
    }

    @Test("no device implements VAD → probe unavailable, belt skipped")
    func noVadAnywhereIsUnavailable() {
        let reader = twoInputDeviceReader(voiceOnSecond: nil, vadOnFirst: nil)
        #expect(SystemCallProcessAttributor.anyInputDeviceVoiceDetected(reader: reader) == nil)
    }

    // MARK: - Process-level attribution (kept: process truth decides)

    @Test("process running input without a bundle id still yields the sentinel")
    func processInputWithoutBundleYieldsSentinel() {
        let reader = FakeAudioPropertyReader()
        reader.lists[key(system, kAudioHardwarePropertyProcessObjectList, .global)] = [100]
        reader.values[key(100, kAudioProcessPropertyIsRunningInput, .global)] = 1
        // Bundle and pid extraction both fail (e.g. TCC-blocked).
        let attributor = SystemCallProcessAttributor(reader: reader)
        #expect(attributor.capturingBundleIdentifiers() == [SystemCallProcessAttributor.unknownCaptureSentinel])
    }

    @Test("process running input with a bundle id attributes normally")
    func processInputWithBundleAttributes() {
        let reader = FakeAudioPropertyReader()
        reader.lists[key(system, kAudioHardwarePropertyProcessObjectList, .global)] = [100]
        reader.values[key(100, kAudioProcessPropertyIsRunningInput, .global)] = 1
        reader.strings[key(100, kAudioProcessPropertyBundleID, .global)] = "com.google.Chrome"
        let attributor = SystemCallProcessAttributor(reader: reader)
        #expect(attributor.capturingBundleIdentifiers() == ["com.google.Chrome"])
    }

    // MARK: - Sentinel quiet belt (detector level)

    private func makeDetector(
        bundleIDs: [String],
        scheduler: ManualScheduler,
        probe: @escaping () -> Bool?,
        diagnostics: CallPresenceDiagnostics? = nil
    ) -> (MediaDeviceCallDetector, SentinelAttributor) {
        let attributor = SentinelAttributor()
        attributor.bundleIDs = bundleIDs
        let detector = MediaDeviceCallDetector(
            deviceListener: MinimalDeviceListener(),
            attributor: attributor,
            outputBundleProbe: { [] },
            cameraProbe: { false },
            voiceActivityProbe: probe,
            now: { scheduler.clock.current },
            schedule: { scheduler.schedule($0, $1) },
            cancel: { _ in },
            diagnostics: diagnostics ?? CallPresenceDiagnostics()
        )
        return (detector, attributor)
    }

    /// Starts a sentinel-only call: startup debounce → start grace → active.
    @discardableResult
    private func startSentinelCall(_ detector: MediaDeviceCallDetector, _ scheduler: ManualScheduler) -> Int {
        var started = 0
        detector.onCallStarted = { _ in started += 1 }
        detector.start()
        scheduler.advance(MediaDeviceCallDetector.debounceInterval)
        scheduler.advance(MediaDeviceCallDetector.startGraceInterval)
        return started
    }

    private func heartbeatTick(_ detector: MediaDeviceCallDetector, _ scheduler: ManualScheduler) {
        scheduler.clock.advance(MediaDeviceCallDetector.heartbeatInterval)
        detector.evaluate()
    }

    @Test("sentinel expires after the quiet window with silent input; call ends")
    func sentinelExpiresAfterQuietWindow() {
        let scheduler = ManualScheduler()
        let (detector, _) = makeDetector(
            bundleIDs: [SystemCallProcessAttributor.unknownCaptureSentinel],
            scheduler: scheduler,
            probe: { false }) // silent input, level sampling available
        var ended = 0
        detector.onCallEnded = { ended += 1 }
        #expect(startSentinelCall(detector, scheduler) == 1)
        #expect(detector.isCallActive)

        // Heartbeat polls: quiet window (20 s) elapses during the 5th tick.
        for _ in 0..<5 { heartbeatTick(detector, scheduler) }
        #expect(ended == 0) // not yet: expiry schedules the end grace
        scheduler.advance(MediaDeviceCallDetector.endGraceInterval)

        #expect(ended == 1)
        #expect(!detector.isCallActive)
    }

    @Test("sentinel expiry is recorded in the in-app diagnostics store")
    func sentinelExpiryIsRecordedInTheInAppStore() {
        let scheduler = ManualScheduler()
        let diagnostics = CallPresenceDiagnostics()
        let (detector, _) = makeDetector(
            bundleIDs: [SystemCallProcessAttributor.unknownCaptureSentinel],
            scheduler: scheduler,
            probe: { false }, // silent input, level sampling available
            diagnostics: diagnostics)
        startSentinelCall(detector, scheduler)

        for _ in 0..<5 { heartbeatTick(detector, scheduler) } // quiet window elapses
        scheduler.advance(MediaDeviceCallDetector.endGraceInterval)

        // The belt re-evaluates during the end grace, so the code can be
        // emitted twice per expiry (same as the pre-existing OSLog lines).
        // The wiring contract: at least one record, and nothing else recorded.
        #expect(!diagnostics.recentCodes.isEmpty)
        #expect(diagnostics.recentCodes.allSatisfy { $0 == .sentinelExpired })
    }

    @Test("sentinel does not expire while input level is active")
    func sentinelStaysWhileVoiceActive() {
        let scheduler = ManualScheduler()
        let (detector, _) = makeDetector(
            bundleIDs: [SystemCallProcessAttributor.unknownCaptureSentinel],
            scheduler: scheduler,
            probe: { true }) // voice above silence on every sample
        var ended = 0
        detector.onCallEnded = { ended += 1 }
        startSentinelCall(detector, scheduler)

        for _ in 0..<10 { heartbeatTick(detector, scheduler) }
        scheduler.advance(MediaDeviceCallDetector.endGraceInterval)

        #expect(ended == 0)
        #expect(detector.isCallActive)
    }

    @Test("level sampling unavailable skips the belt (existing behavior)")
    func beltSkippedWhenLevelSamplingUnavailable() {
        let scheduler = ManualScheduler()
        let (detector, _) = makeDetector(
            bundleIDs: [SystemCallProcessAttributor.unknownCaptureSentinel],
            scheduler: scheduler,
            probe: { nil }) // VAD/metering unavailable
        var ended = 0
        detector.onCallEnded = { ended += 1 }
        startSentinelCall(detector, scheduler)

        for _ in 0..<10 { heartbeatTick(detector, scheduler) }
        scheduler.advance(MediaDeviceCallDetector.endGraceInterval)

        #expect(ended == 0)
        #expect(detector.isCallActive)
    }

    @Test("voice mid-window resets the quiet window")
    func voiceMidWindowResetsQuietWindow() {
        let scheduler = ManualScheduler()
        var voice = false
        let (detector, _) = makeDetector(
            bundleIDs: [SystemCallProcessAttributor.unknownCaptureSentinel],
            scheduler: scheduler,
            probe: { voice })
        var ended = 0
        detector.onCallEnded = { ended += 1 }
        startSentinelCall(detector, scheduler)

        // 3 silent ticks, then voice re-arms the belt (window restarts).
        for _ in 0..<3 { heartbeatTick(detector, scheduler) }
        voice = true
        heartbeatTick(detector, scheduler)
        voice = false
        // 5 silent ticks (16 s since the reset) — not expired: no end is even
        // scheduled, so advancing the end grace fires nothing.
        for _ in 0..<5 { heartbeatTick(detector, scheduler) }
        scheduler.advance(MediaDeviceCallDetector.endGraceInterval)
        #expect(ended == 0)
        #expect(detector.isCallActive)

        // Next tick reaches the 20 s window since the reset → end grace →
        // call end.
        heartbeatTick(detector, scheduler)
        scheduler.advance(MediaDeviceCallDetector.endGraceInterval)
        #expect(ended == 1)
        #expect(!detector.isCallActive)
    }

    @Test("real bundle attribution is never dropped by the belt")
    func realBundlesPassThroughTheBelt() {
        let scheduler = ManualScheduler()
        let (detector, _) = makeDetector(
            bundleIDs: ["com.google.Chrome"],
            scheduler: scheduler,
            probe: { false }) // belt samples nothing for real bundles
        var ended = 0
        detector.onCallEnded = { ended += 1 }
        startSentinelCall(detector, scheduler)

        for _ in 0..<10 { heartbeatTick(detector, scheduler) }
        scheduler.advance(MediaDeviceCallDetector.endGraceInterval)
        #expect(ended == 0)
        #expect(detector.isCallActive)
    }
}

private extension AudioObjectPropertyScope {
    static var global: AudioObjectPropertyScope { kAudioObjectPropertyScopeGlobal }
    static var input: AudioObjectPropertyScope { kAudioObjectPropertyScopeInput }
}
