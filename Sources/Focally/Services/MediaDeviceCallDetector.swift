import AppKit
import CoreAudio
import CoreMediaIO
import Foundation
import os.log

// MARK: - Injected system seams (never hit real CoreAudio/CoreMediaIO in tests)

/// Identifies a media device being observed for `…DeviceIsRunningSomewhere`.
struct MediaDeviceID: Hashable {
    let systemID: UInt32
    let kind: Kind

    enum Kind: Hashable {
        case audioInput
        case video
    }
}

/// Token returned for a registered listener; used to unregister.
struct MediaListenerToken: Hashable {
    let device: MediaDeviceID
    let uuid = UUID()
}

@MainActor
protocol MediaDeviceListening: AnyObject {
    /// Enumerates every audio-input and video device currently present.
    func enumeratedDeviceIDs() -> [MediaDeviceID]
    /// Registers a passive property listener; the handler is invoked on every
    /// property change event (including bursts).
    func addListener(for device: MediaDeviceID, onChange: @escaping @MainActor () -> Void) -> MediaListenerToken
    func removeListener(_ token: MediaListenerToken)
    /// Re-queried inside callbacks — never trust the event payload (Bluetooth
    /// devices can report stale values).
    func isDeviceRunning(_ device: MediaDeviceID) -> Bool
    /// Hardware device-list change (hot-plug). The system implementation
    /// observes `kAudioHardwarePropertyDevices`; test doubles fire it manually.
    func setDeviceListChangeHandler(_ handler: (@MainActor () -> Void)?)
}

extension MediaDeviceListening {
    /// Default no-op so existing conformers (test fakes) keep compiling.
    func setDeviceListChangeHandler(_ handler: (@MainActor () -> Void)?) {}
}

@MainActor
protocol CallProcessAttributing: AnyObject {
    /// Bundle identifiers of processes currently capturing input, excluding
    /// nothing — filtering is the attributor's policy.
    func capturingBundleIdentifiers() -> [String]
}

// MARK: - Raw CoreAudio property seam (mock the audio-property layer in tests)

/// Minimal read/write seam over the raw CoreAudio property calls used by the
/// unknown-capture sentinel fallbacks. Production wraps the `AudioObject` C
/// API; tests fake device/process tables. `nil` / `false` = the HAL answered
/// with an error, which callers treat as "property unavailable".
protocol AudioPropertyReading {
    /// Array-of-object-ID property (device list, stream list, process list).
    func objectList(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope) -> [AudioObjectID]?
    /// UInt32 property value; `nil` = query failed.
    func u32Value(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope) -> UInt32?
    /// CFString property value (process bundle id); `nil` = query failed.
    func stringValue(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> String?
    /// UInt32 property write; `false` = set failed.
    @discardableResult
    func setU32Value(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope, value: UInt32) -> Bool
}

/// Real HAL-backed reader — never used in tests.
struct SystemAudioPropertyReader: AudioPropertyReading {
    func objectList(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope) -> [AudioObjectID]? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(objectID, &address, 0, nil, &size) == noErr, size > 0 else { return nil }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &ids) == noErr else { return nil }
        return ids
    }

    func u32Value(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope) -> UInt32? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    func stringValue(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: CFString? = nil
        var size = UInt32(MemoryLayout<CFString?>.size)
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value as String?
    }

    func setU32Value(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope, value: UInt32) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var writable = value
        return AudioObjectSetPropertyData(objectID, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &writable) == noErr
    }
}

// MARK: - Detector

/// Event-driven call detector. Zero scheduled work while idle: it only runs
/// while reacting to device property events, and every evaluation is debounced
/// so bursts (9+ callbacks/s during a Meet join) collapse into one transition.
@MainActor
final class MediaDeviceCallDetector: CaptureSignaling {
    static let debounceInterval: TimeInterval = 1.5
    static let startGraceInterval: TimeInterval = 3.0
    static let endGraceInterval: TimeInterval = 2.0
    /// Quiet window for the unknown-capture sentinel belt: when the ONLY
    /// attribution is the sentinel and the input side has been silent (no
    /// voice activity) for this long, the sentinel is expired so output-only
    /// playback cannot pin an ended call active forever.
    static let sentinelQuietInterval: TimeInterval = 20.0
    /// Lightweight heartbeat while a call is active. CoreAudio listeners do NOT
    /// fire when an existing process starts/stops capturing (and on Tahoe
    /// `IsRunningInput` listeners never fire at all), so active calls are
    /// re-evaluated on a timer. Idle cost stays zero: no timer while idle.
    static let heartbeatInterval: TimeInterval = 4.0

    private let logger = Logger.callDetection
    private let deviceListener: MediaDeviceListening
    private let attributor: CallProcessAttributing
    private let clientFilter: CallProcessAttributor
    private let outputBundleProbe: () -> [String]
    private let cameraProbe: () -> Bool
    /// Samples "input level above silence" for the sentinel quiet belt
    /// (voice-activity on the first input device). `nil` = level sampling
    /// unavailable on the hardware → the belt is skipped.
    private let voiceActivityProbe: () -> Bool?
    private let now: () -> Date
    private let schedule: (TimeInterval, @escaping @MainActor () -> Void) -> Void
    private let cancel: (UUID) -> Void
    /// In-app diagnostics: the sentinel-expiry code is recorded for the Calls
    /// settings history (`.shared` in production; tests inject their own store).
    private let diagnostics: CallPresenceDiagnostics

    /// Canonical push transition: fired exactly once when a corroborated call
    /// starts (first capturing client). Consumed by the PresenceCoordinator
    /// (wired in AppDelegate).
    var onCallStarted: ((CallClient) -> Void)?
    /// Canonical push transition: fired exactly once when the last client
    /// stops capturing. See `onCallStarted`.
    var onCallEnded: (() -> Void)?

    private var tokens: [MediaListenerToken] = []
    private var isObserving = false
    private(set) var lastKnownClients: [CallClient] = []
    private(set) var isCallActive = false
    private var pendingDebounceID: UUID?
    private var pendingStartID: UUID?
    private var pendingEndID: UUID?
    private var pendingStartClient: CallClient?
    private var heartbeatID: UUID?
    /// Start of the current silent-input stretch while the unknown-capture
    /// sentinel is the only attribution (sentinel quiet belt). `nil` = no
    /// quiet stretch in progress.
    private var sentinelQuietSince: Date?
    // Debug instrumentation for the idle-resource check: counts evaluations.
    private(set) var evaluationCount = 0

    init(
        deviceListener: MediaDeviceListening,
        attributor: CallProcessAttributing,
        clientFilter: CallProcessAttributor = CallProcessAttributor(),
        outputBundleProbe: @escaping () -> [String] = { SystemCallProcessAttributor.outputBundleIdentifiers() },
        cameraProbe: @escaping () -> Bool = { SystemMediaDeviceListener.anyCameraRunning() },
        voiceActivityProbe: @escaping () -> Bool? = { SystemCallProcessAttributor.anyInputDeviceVoiceDetected() },
        now: @escaping () -> Date = Date.init,
        schedule: @escaping (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, action in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { action() }
        },
        cancel: @escaping (UUID) -> Void = { _ in },
        diagnostics: CallPresenceDiagnostics = .shared
    ) {
        self.deviceListener = deviceListener
        self.attributor = attributor
        self.clientFilter = clientFilter
        self.outputBundleProbe = outputBundleProbe
        self.cameraProbe = cameraProbe
        self.voiceActivityProbe = voiceActivityProbe
        self.now = now
        self.schedule = schedule
        self.cancel = cancel
        self.diagnostics = diagnostics
    }

    func start() {
        guard !isObserving else { return }
        isObserving = true
        // Hot-plug: watch the hardware device list itself. A device connected
        // after launch never fires an event on the old per-device listeners;
        // this observer refreshes registration (idempotent — guarded here by
        // isObserving and in the listener by its install guard).
        deviceListener.setDeviceListChangeHandler { [weak self] in
            self?.handleDeviceListChange()
        }
        let handler: @MainActor () -> Void = { [weak self] in
            self?.handleDeviceEvent()
        }
        tokens = deviceListener.enumeratedDeviceIDs().map {
            deviceListener.addListener(for: $0, onChange: handler)
        }
        logger.info("Call detector observing \(self.tokens.count) devices")
        // A call already capturing before launch never fires a device event;
        // run one debounced evaluation so it is detected without a rejoin.
        // One-shot only — idle cost stays zero (no periodic timer).
        handleDeviceEvent()
    }

    func stop() {
        guard isObserving else { return }
        isObserving = false
        deviceListener.setDeviceListChangeHandler(nil)
        for token in tokens {
            deviceListener.removeListener(token)
        }
        tokens = []
        cancelPending(pendingDebounceID); pendingDebounceID = nil
        cancelPending(pendingStartID); pendingStartID = nil; pendingStartClient = nil
        cancelPending(pendingEndID); pendingEndID = nil
        cancelHeartbeat()
        sentinelQuietSince = nil
        lastKnownClients = []
        isCallActive = false
    }

    /// Removing a device unregisters its listener cleanly; still-present devices
    /// keep (or regain) listeners.
    func refreshDeviceRegistration() {
        guard isObserving else { return }
        let current = deviceListener.enumeratedDeviceIDs()
        let currentSet = Set(current)
        for token in tokens where !currentSet.contains(token.device) {
            deviceListener.removeListener(token)
        }
        tokens.removeAll { !currentSet.contains($0.device) }
        let registered = Set(tokens.map(\.device))
        let handler: @MainActor () -> Void = { [weak self] in
            self?.handleDeviceEvent()
        }
        for device in current where !registered.contains(device) {
            tokens.append(deviceListener.addListener(for: device, onChange: handler))
        }
    }

    /// Hardware device list changed (hot-plug): re-register per-device
    /// listeners, then run the existing debounced re-evaluation so a call on
    /// the newly connected device is observed. Callback-driven — no polling.
    func handleDeviceListChange() {
        guard isObserving else { return }
        refreshDeviceRegistration()
        handleDeviceEvent()
    }

    /// Raw system-callback entry point. Re-queries real state; the event payload
    /// is never trusted (Bluetooth stale values).
    func handleDeviceEvent() {
        guard isObserving else { return }
        // Debounce: one evaluation per real burst.
        if let existing = pendingDebounceID { cancel(existing) }
        let id = UUID()
        pendingDebounceID = id
        schedule(Self.debounceInterval) { [weak self] in
            guard let self, self.pendingDebounceID == id else { return }
            self.pendingDebounceID = nil
            self.evaluate()
        }
    }

    /// Single debounced evaluation: queries attribution, compares against the
    /// last known state and confirms transitions only after the grace windows.
    func evaluate() {
        guard isObserving else { return }
        evaluationCount += 1
        let clients = clientFilter.attributedClients(
            fromBundleIdentifiers: deviceListenerDeviceClients()
        )

        if clients == lastKnownClients {
            // Stable state — no transition, no republish (documented livelock mode).
            return
        }

        let previous = lastKnownClients
        lastKnownClients = clients

        if previous.isEmpty, let first = clients.first {
            // Capture is back — any pending end from a mid-call blip is dead.
            if pendingEndID != nil {
                cancelPending(pendingEndID)
                pendingEndID = nil
            }
            // Candidate call start: confirm after the start grace so accidental
            // mic blips shorter than 3 s never fire.
            cancelPending(pendingStartID)
            pendingStartClient = first
            let id = UUID()
            pendingStartID = id
            schedule(Self.startGraceInterval) { [weak self] in
                guard let self, self.pendingStartID == id else { return }
                self.pendingStartID = nil
                self.confirmCallStart(first)
            }
        } else if !previous.isEmpty, clients.isEmpty {
            // Candidate call end: 2 s stable-idle absorbs mid-call input handoffs.
            cancelPending(pendingEndID)
            let id = UUID()
            pendingEndID = id
            schedule(Self.endGraceInterval) { [weak self] in
                guard let self, self.pendingEndID == id else { return }
                self.pendingEndID = nil
                self.confirmCallEnd()
            }
        } else {
            // Client composition changed while a call stays active (e.g. a second
            // capture joins). Presence semantics handle first-client persistence.
            pendingStartClient = clients.first
            // Mid-call handoff: a pending end was scheduled on the empty blip and
            // capture is back before the grace elapsed — cancel it for real.
            if pendingEndID != nil {
                cancelPending(pendingEndID)
                pendingEndID = nil
            }
        }
    }

    private func deviceListenerDeviceClients() -> [String] {
        applyingSentinelQuietBelt(to: attributor.capturingBundleIdentifiers())
    }

    /// Silence belt for the unknown-capture sentinel. When the ONLY
    /// attribution is the sentinel (process-level input truth with no bundle,
    /// or the device-level fallback) and the input side has been silent for
    /// `sentinelQuietInterval`, the sentinel is treated as expired: the
    /// client list drops it and the normal end-grace path emits call end.
    /// Expiry is sticky while input stays silent, so the end-confirmation
    /// re-query agrees; voice (or any real bundle attribution) re-arms it.
    /// Level sampling unavailable (`nil`) skips the belt — existing behavior.
    private func applyingSentinelQuietBelt(to bundles: [String]) -> [String] {
        guard bundles == [SystemCallProcessAttributor.unknownCaptureSentinel] else {
            sentinelQuietSince = nil
            return bundles
        }
        guard let inputActive = voiceActivityProbe() else { return bundles }
        guard inputActive else {
            let nowDate = now()
            if let since = sentinelQuietSince {
                if nowDate.timeIntervalSince(since) >= Self.sentinelQuietInterval {
                    logger.callPresenceEvent(.sentinelExpired)
                    diagnostics.record(.sentinelExpired)
                    return []
                }
            } else {
                sentinelQuietSince = nowDate
            }
            return bundles
        }
        sentinelQuietSince = nil
        return bundles
    }

    private func confirmCallStart(_ client: CallClient) {
        let clients = clientFilter.attributedClients(
            fromBundleIdentifiers: deviceListenerDeviceClients()
        )
        // Re-query real state before firing; stale payloads are ignored.
        guard !clients.isEmpty else {
            pendingStartClient = nil
            lastKnownClients = clients
            return
        }
        lastKnownClients = clients
        guard !isCallActive else { return }
        isCallActive = true
        startHeartbeat()
        let first = clients.first ?? client
        logger.info("Call started via \(first.bundlePrefix)")
        onCallStarted?(first)
    }

    private func confirmCallEnd() {
        let clients = clientFilter.attributedClients(
            fromBundleIdentifiers: deviceListenerDeviceClients()
        )
        // Bluetooth caveat: if any client still captures, the call has NOT ended.
        guard clients.isEmpty else {
            lastKnownClients = clients
            return
        }
        guard isCallActive else { return }
        isCallActive = false
        cancelHeartbeat()
        lastKnownClients = []
        logger.info("Call ended")
        onCallEnded?()
    }

    // MARK: - Heartbeat (active-call only; zero idle cost)

    private func startHeartbeat() {
        guard heartbeatID == nil else { return }
        tickHeartbeat()
    }

    private func tickHeartbeat() {
        let id = UUID()
        heartbeatID = id
        schedule(Self.heartbeatInterval) { [weak self] in
            guard let self, self.heartbeatID == id else { return }
            self.heartbeatID = nil
            // Re-evaluate real state: catches existing processes that started/
            // stopped capturing without any device event, and disarms orphaned
            // calls (empty capture → end grace → confirmCallEnd within 2 cycles).
            self.evaluate()
            if self.isCallActive { self.tickHeartbeat() }
        }
    }

    private func cancelHeartbeat() {
        guard let id = heartbeatID else { return }
        heartbeatID = nil
        cancel(id)
    }

    // MARK: - CaptureSignaling (corroborative boolean signal)

    func currentSnapshot() -> CaptureSnapshot {
        let bundles = attributor.capturingBundleIdentifiers()
        let clients = clientFilter.attributedClients(fromBundleIdentifiers: bundles)
        let anyOutputNative = outputBundleProbe().contains {
            CallClientCatalog.isTrustedNative($0)
        }
        return CaptureSnapshot(
            anyInput: !clients.isEmpty,
            anyOutputNative: anyOutputNative,
            cameraRunning: cameraProbe(),
            clients: clients
        )
    }

    private func cancelPending(_ id: UUID?) {
        guard let id else { return }
        cancel(id)
    }
}

// MARK: - Real system implementation (never used in tests)

/// CoreAudio + CoreMediaIO passive property listeners. Idle cost: zero timers —
/// callbacks only fire when the system reports a device property change.
@MainActor
final class SystemMediaDeviceListener: MediaDeviceListening {
    private let queue = DispatchQueue(label: "com.focally.mediacall.detection")
    private var audioCallbacks: [UInt32: @Sendable () -> Void] = [:]
    private var cmioCallbacks: [UInt32: @Sendable () -> Void] = [:]
    private var handlerBox: HandlerBox?
    /// Dedicated box for the device-list (hot-plug) handler — separate from
    /// `handlerBox` so per-device re-registrations never clobber it.
    private var deviceListBox: HandlerBox?
    private var deviceListListenerInstalled = false
    private var registeredAudioIDs: [UInt32] = []
    private var registeredVideoIDs: [UInt32] = []

    private final class HandlerBox: @unchecked Sendable {
        var handler: @MainActor () -> Void
        init(handler: @escaping @MainActor () -> Void) { self.handler = handler }
    }

    init() {}

    /// Global camera-in-use boolean: any CMIO video device reporting
    /// DeviceIsRunningSomewhere ('goin'). CoreMediaIO offers no per-process
    /// attribution — this is the only signal available.
    static nonisolated func anyCameraRunning() -> Bool {
        videoDeviceIDs().contains { id in
            var running: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            var address = CMIOObjectPropertyAddress(
                mSelector: CMIOObjectPropertySelector(0x676F696E), // 'goin'
                mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
            )
            guard CMIOObjectGetPropertyData(id, &address, 0, nil, size, &size, &running) == 0 else { return false }
            return running != 0
        }
    }

    func enumeratedDeviceIDs() -> [MediaDeviceID] {
        var ids = Self.audioDeviceIDs().map { MediaDeviceID(systemID: $0, kind: .audioInput) }
        ids.append(contentsOf: Self.videoDeviceIDs().map { MediaDeviceID(systemID: $0, kind: .video) })
        return ids
    }

    func addListener(for device: MediaDeviceID, onChange: @escaping @MainActor () -> Void) -> MediaListenerToken {
        let box = handlerBox ?? {
            let box = HandlerBox(handler: {})
            handlerBox = box
            return box
        }()
        // Preserve the latest handler on the shared box so re-registration keeps
        // forwarding to the detector's current closure.
        box.handler = onChange
        switch device.kind {
        case .audioInput:
            audioCallbacks[device.systemID] = { [weak box] in
                guard let box else { return }
                Task { @MainActor in box.handler() }
            }
            Self.addAudioListener(deviceID: device.systemID, queue: queue) { [weak self] in
                self?.audioCallbacks[$0]?()
            }
        case .video:
            cmioCallbacks[device.systemID] = { [weak box] in
                guard let box else { return }
                Task { @MainActor in box.handler() }
            }
            addVideoListener(deviceID: device.systemID, queue: queue) { [weak self] in
                self?.cmioCallbacks[$0]?()
            }
        }
        return MediaListenerToken(device: device)
    }

    func removeListener(_ token: MediaListenerToken) {
        switch token.device.kind {
        case .audioInput:
            audioCallbacks.removeValue(forKey: token.device.systemID)
            removeAudioListener(deviceID: token.device.systemID) { [weak self] in
                self?.audioCallbacks[$0]?()
            }
        case .video:
            cmioCallbacks.removeValue(forKey: token.device.systemID)
            removeVideoListener(deviceID: token.device.systemID) { [weak self] in
                self?.cmioCallbacks[$0]?()
            }
        }
    }

    /// Hardware device-list (hot-plug) observer: `kAudioHardwarePropertyDevices`
    /// on the system object. Install is idempotent — a second non-nil handler
    /// only updates the stored closure, never a second CoreAudio listener.
    func setDeviceListChangeHandler(_ handler: (@MainActor () -> Void)?) {
        guard let handler else {
            if deviceListListenerInstalled {
                deviceListListenerInstalled = false
                removeDeviceListListener { [weak self] in
                    self?.fireDeviceListChange()
                }
            }
            deviceListBox = nil
            return
        }
        let box = deviceListBox ?? {
            let box = HandlerBox(handler: {})
            deviceListBox = box
            return box
        }()
        box.handler = handler
        guard !deviceListListenerInstalled else { return }
        deviceListListenerInstalled = true
        Self.addDeviceListListener(queue: queue) { [weak self] in
            self?.fireDeviceListChange()
        }
    }

    private func fireDeviceListChange() {
        guard let box = deviceListBox else { return }
        Task { @MainActor in box.handler() }
    }

    func isDeviceRunning(_ device: MediaDeviceID) -> Bool {
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        switch device.kind {
        case .audioInput:
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            guard AudioObjectGetPropertyData(device.systemID, &address, 0, nil, &size, &running) == noErr else { return false }
        case .video:
            var address = CMIOObjectPropertyAddress(
                mSelector: CMIOObjectPropertySelector(0x676F696E), // 'goin' — DeviceIsRunningSomewhere
                mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
            )
            guard CMIOObjectGetPropertyData(device.systemID, &address, 0, nil, size, &size, &running) == 0 else { return false }
        }
        return running != 0
    }

    private static func audioDeviceIDs() -> [UInt32] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr, size > 0 else {
            return []
        }
        var deviceIDs = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceIDs) == noErr else {
            return []
        }
        // Keep only devices with at least one input channel.
        var inputAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        return deviceIDs.filter { id in
            var streams: UInt32 = 0
            var streamSize = UInt32(MemoryLayout<UInt32>.size)
            return AudioObjectGetPropertyDataSize(id, &inputAddress, 0, nil, &streamSize) == noErr && streamSize > 0
        }
    }

    private nonisolated static func videoDeviceIDs() -> [UInt32] {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(CMIOObjectID(kCMIOObjectSystemObject), &address, 0, nil, &size) == 0, size > 0 else {
            return []
        }
        var deviceIDs = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        guard CMIOObjectGetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &address, 0, nil, size, &size, &deviceIDs) == 0 else {
            return []
        }
        return deviceIDs
    }

    private static func addAudioListener(deviceID: AudioObjectID, queue: DispatchQueue, fire: @escaping (UInt32) -> Void) {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(deviceID, &address, queue) { _, _ in
            fire(deviceID)
        }
    }

    /// System-object device-list listener: fires on any hot-plug/unplug
    /// (kAudioHardwarePropertyDevices). No polling — pure push from coreaudiod.
    private static func addDeviceListListener(queue: DispatchQueue, fire: @escaping () -> Void) {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue) { _, _ in
            fire()
        }
    }

    private func removeDeviceListListener(fire: @escaping () -> Void) {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue) { _, _ in
            fire()
        }
    }

    private func removeAudioListener(deviceID: AudioObjectID, fire: @escaping (UInt32) -> Void) {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(deviceID, &address, queue) { _, _ in
            fire(deviceID)
        }
    }

    private func addVideoListener(deviceID: CMIOObjectID, queue: DispatchQueue, fire: @escaping (UInt32) -> Void) {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(0x676F696E), // 'goin'
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        CMIOObjectAddPropertyListenerBlock(deviceID, &address, queue) { _, _ in
            fire(deviceID)
        }
    }

    private func removeVideoListener(deviceID: CMIOObjectID, fire: @escaping (UInt32) -> Void) {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(0x676F696E), // 'goin'
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        CMIOObjectRemovePropertyListenerBlock(deviceID, &address, queue) { _, _ in
            fire(deviceID)
        }
    }
}

/// Reads capturing processes via `kAudioHardwarePropertyProcessObjects` +
/// `kAudioProcessPropertyIsRunningInput` (macOS 14.2+). No permission prompt.
@MainActor
final class SystemCallProcessAttributor: CallProcessAttributing {
    private let baseAttributor: CallProcessAttributor
    /// Raw CoreAudio property seam — injected as a fake in tests, real HAL in
    /// production.
    private let reader: AudioPropertyReading

    init(
        baseAttributor: CallProcessAttributor = CallProcessAttributor(),
        reader: AudioPropertyReading = SystemAudioPropertyReader()
    ) {
        self.baseAttributor = baseAttributor
        self.reader = reader
    }

    static let unknownCaptureSentinel = "unknown.capture"

    func capturingBundleIdentifiers() -> [String] {
        guard #available(macOS 14.2, *) else { return [] }
        // Documented API (AudioHardware.h): kAudioHardwarePropertyProcessObjectList
        // ('prs#'). The 'pobj' selector does NOT exist in the SDK — it only
        // aliases on some macOS versions and fails outright on macOS 15.x.
        // coreaudiod on 15.7 can return transient '!obj'/'!sz?' for fresh state —
        // retry a few times before giving up. A transient empty process list is
        // indistinguishable from a failed query, so both retry then fall back.
        for attempt in 0..<3 {
            if let processIDs = reader.objectList(
                AudioObjectID(kAudioObjectSystemObject),
                selector: kAudioHardwarePropertyProcessObjectList,
                scope: kAudioObjectPropertyScopeGlobal
            ), !processIDs.isEmpty {
                return Self.capturingBundles(processIDs: processIDs, reader: reader)
            }
            if attempt == 2 {
                return Self.fallbackClients(queryFailed: true, anyInputDeviceRunning: Self.anyInputDeviceRunning(reader: reader))
            }
            usleep(20_000)
        }
        return Self.fallbackClients(queryFailed: true, anyInputDeviceRunning: Self.anyInputDeviceRunning(reader: reader))
    }

    private static func capturingBundles(processIDs: [AudioObjectID], reader: AudioPropertyReading) -> [String] {
        var bundleIDs: [String] = []
        var anyProcessInput = false
        for processID in processIDs {
            guard reader.u32Value(processID, selector: kAudioProcessPropertyIsRunningInput, scope: kAudioObjectPropertyScopeGlobal) == 1 else {
                continue
            }
            // Process-level truth: SOME process reports input running even if
            // bundle extraction fails. Never infer this from device state — on
            // macOS 26 `DeviceIsRunningSomewhere` ignores its scope and reports
            // true for duplex devices merely playing output, which pinned ended
            // calls active forever via the sentinel below.
            anyProcessInput = true
            if let bundleID = Self.bundleIdentifier(for: processID, reader: reader) {
                bundleIDs.append(bundleID)
            }
        }
        if bundleIDs.isEmpty, anyProcessInput {
            // Processes run input but attribution yielded nothing (e.g. bundle
            // extraction blocked by TCC).
            bundleIDs = [Self.unknownCaptureSentinel]
        }
        return bundleIDs
    }

    /// Pure decision for a post-query outcome (unit-testable): an empty bundle
    /// list while an input device is running is a transient attribution miss →
    /// unknown-capture sentinel; otherwise the list is taken as-is.
    static func captureOutcome(bundles: [String], anyInputDeviceRunning: Bool) -> [String] {
        guard bundles.isEmpty else { return bundles }
        return anyInputDeviceRunning ? [unknownCaptureSentinel] : []
    }

    /// Bundle ids of processes currently running audio OUTPUT (macOS 14.2+).
    /// Used for the "muted but listening" corroboration on trusted native apps.
    static nonisolated func outputBundleIdentifiers() -> [String] {
        guard #available(macOS 14.2, *) else { return [] }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr, size > 0 else {
            return []
        }
        var processIDs = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &processIDs) == noErr else {
            return []
        }
        var outputAddress = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningOutput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var bundleIDs: [String] = []
        for processID in processIDs {
            var isRunning: UInt32 = 0
            var runningSize = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(processID, &outputAddress, 0, nil, &runningSize, &isRunning) == noErr, isRunning != 0 else {
                continue
            }
            if let bundleID = bundleIdentifier(for: processID, reader: SystemAudioPropertyReader()) {
                bundleIDs.append(bundleID)
            }
        }
        return bundleIDs
    }

    /// Pure decision core of the attribution fallback (unit-testable):
    /// - query failed + device running  → unknown client sentinel
    /// - query failed + nothing running → no clients (no call)
    static func fallbackClients(queryFailed: Bool, anyInputDeviceRunning: Bool) -> [String] {
        guard queryFailed else { return [] }
        return anyInputDeviceRunning ? [unknownCaptureSentinel] : []
    }

    /// True when at least one audio INPUT device is actually running INPUT.
    /// v0.14.5 bug (owner-confirmed): `kAudioDevicePropertyDeviceIsRunningSomewhere`
    /// ignores its scope qualifier on macOS 26, so a duplex device (built-in
    /// mic+speakers) merely playing OUTPUT reported input-running via the
    /// input-scope query and re-pinned the ended call's unknown-capture
    /// sentinel forever. Per-stream `'gone'` queries on stream objects are not
    /// supported by the HAL (they answer 'who?' — live-verified), so when the
    /// per-stream truth is unavailable the device-level flag is only trusted
    /// when the input side is provably live: VAD state is 1 only when input
    /// audio is actively running AND (echo-cancelled) voice is detected, so
    /// output-only playback can never satisfy it.
    nonisolated static func anyInputDeviceRunning(reader: AudioPropertyReading = SystemAudioPropertyReader()) -> Bool {
        guard let deviceIDs = reader.objectList(
            AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyDevices,
            scope: kAudioObjectPropertyScopeGlobal
        ) else { return false }
        for deviceID in deviceIDs {
            guard let inputStreams = reader.objectList(
                deviceID,
                selector: kAudioDevicePropertyStreams,
                scope: kAudioObjectPropertyScopeInput
            ), !inputStreams.isEmpty else { continue }
            // Per-stream truth first: if the HAL ever supports 'gone' on stream
            // objects, the input stream's own running state is authoritative.
            if inputStreams.contains(where: { streamID in
                reader.u32Value(streamID, selector: kAudioDevicePropertyDeviceIsRunningSomewhere, scope: kAudioObjectPropertyScopeInput) == 1
            }) {
                return true
            }
            // Device-level 'gone' (scope-ignored on macOS 26) only counts when
            // input is provably live: voice activity above silence.
            if reader.u32Value(deviceID, selector: kAudioDevicePropertyDeviceIsRunningSomewhere, scope: kAudioObjectPropertyScopeInput) == 1,
               inputVoiceDetected(on: deviceID, reader: reader) == true {
                return true
            }
        }
        return false
    }

    /// Input-level truth for the device-level fallback: the documented
    /// read-only `kAudioDevicePropertyVoiceActivityDetectionState` is 1 only
    /// when input audio is actively running AND voice is above silence
    /// (echo-cancelled — output playback does not satisfy it). VAD must be
    /// enabled for the state to be analyzed. Returns `nil` when the device
    /// does not implement VAD (belt callers skip, per the fix spec).
    nonisolated static func inputVoiceDetected(on deviceID: AudioObjectID, reader: AudioPropertyReading) -> Bool? {
        if reader.u32Value(deviceID, selector: kAudioDevicePropertyVoiceActivityDetectionEnable, scope: kAudioObjectPropertyScopeInput) != 1 {
            reader.setU32Value(deviceID, selector: kAudioDevicePropertyVoiceActivityDetectionEnable, scope: kAudioObjectPropertyScopeInput, value: 1)
        }
        guard let state = reader.u32Value(deviceID, selector: kAudioDevicePropertyVoiceActivityDetectionState, scope: kAudioObjectPropertyScopeInput) else {
            return nil
        }
        return state != 0
    }

    /// Sentinel-belt default sample point: voice activity on ANY input
    /// device. The live capture can sit on a non-first device (e.g. a
    /// headset while the built-in mic stays silent), and sampling only the
    /// first device would expire a live sentinel-only call at the quiet
    /// window. `true` = voice above silence somewhere; `false` = at least
    /// one input device reports VAD and none has voice; `nil` = no input
    /// device or VAD unavailable on all of them → the belt is skipped.
    nonisolated static func anyInputDeviceVoiceDetected(reader: AudioPropertyReading = SystemAudioPropertyReader()) -> Bool? {
        guard let deviceIDs = reader.objectList(
            AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyDevices,
            scope: kAudioObjectPropertyScopeGlobal
        ) else { return nil }
        var anyVADCapable = false
        for deviceID in deviceIDs {
            guard let streams = reader.objectList(
                deviceID,
                selector: kAudioDevicePropertyStreams,
                scope: kAudioObjectPropertyScopeInput
            ), !streams.isEmpty else { continue }
            switch inputVoiceDetected(on: deviceID, reader: reader) {
            case .some(true): return true
            case .some(false): anyVADCapable = true
            case .none: continue
            }
        }
        return anyVADCapable ? false : nil
    }

    private nonisolated static func bundleIdentifier(for processObjectID: AudioObjectID, reader: AudioPropertyReading) -> String? {
        // Documented path (AudioHardware.h): kAudioProcessPropertyBundleID
        // ('pbid') returns the CFString bundle id for a process object. The
        // "process object id == pid" assumption is NOT part of the API contract;
        // keep the pid lookup only as a fallback.
        if let bundleID = reader.stringValue(processObjectID, selector: kAudioProcessPropertyBundleID) {
            return bundleID
        }
        guard let rawPID = reader.u32Value(processObjectID, selector: kAudioProcessPropertyPID, scope: kAudioObjectPropertyScopeGlobal), rawPID > 0 else {
            return nil
        }
        return NSRunningApplication(processIdentifier: pid_t(clamping: rawPID))?.bundleIdentifier
    }

    func attributedClients(fromBundleIdentifiers bundleIDs: [String]) -> [CallClient] {
        baseAttributor.attributedClients(fromBundleIdentifiers: bundleIDs)
    }
}
