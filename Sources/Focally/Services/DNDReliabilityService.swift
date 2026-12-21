import Foundation
import os.log

/// Layer 1 adapter (macOS ≤ 13): `DNDService`'s legacy CFPreferences write path,
/// expressed as the reliability layer's core seam. On macOS 14+ the core write
/// is NOT the first layer — the signed shortcut is — so the core is only invoked
/// by callers for the legacy tier.
extension DNDService: DNDCoreWriting {}

/// Layer 2 — verification: reads the Control Center boolean
/// `defaults read com.apple.controlcenter "NSStatusItem Visible FocusModes"`.
/// 1 = some Focus active. This is the cheapest truth source and needs no special
/// permissions. `Assertions.json` (TCC/FDA-gated) is explicitly NOT a dependency.
@MainActor
protocol DNDVerifying: AnyObject {
    func isAnyFocusActive() -> Bool
}

/// Layer 3 — escalation: the signed generic "Set Focus by Name" shortcut.
@MainActor
protocol FocusShortcutEscalating: AnyObject {
    func runFocusByName(_ modeName: String) async throws
}

@MainActor
protocol DNDCoreWriting: AnyObject {
    func activateDND()
    func deactivateDND()
    var isDNDActive: Bool { get }
}

/// Wraps the legacy CFPreferences write (Layer 1, performed by `DNDService`) with
/// a verify → escalate-at-most-once state machine. Verification runs once per
/// transition — never continuously — and a failed escalation surfaces an
/// observability event without retry-looping.
@MainActor
final class DNDReliabilityService {
    enum ObservabilityEvent: Equatable {
        case activationRequested
        /// TASK-060: Layer 1 (signed shortcut) completed successfully on macOS 14+.
        case shortcutSucceeded(targetActive: Bool)
        case verificationConfirmed(targetActive: Bool)
        case escalationInvoked(targetActive: Bool)
        case escalationFailed(targetActive: Bool, detail: String)
        case deactivationRequested
        /// call-reliability 4.1: scheduled attempt N of the release-retry loop,
        /// after waiting `delaySeconds` (fake sleep advances the fake clock).
        case deactivationRetryScheduled(attempt: Int, delaySeconds: TimeInterval)
        /// call-reliability 4.1: a retry deactivating DND was verified externally.
        case deactivationRetrySucceeded
        /// slack-presence-sync 6.4: launch reconcile found a persisted
        /// ownership marker with Focus still active and no restored focus
        /// session — the standard deactivation path was started.
        case launchOrphanReconciled
    }

    /// 4.1: backoff schedule for failed de-escalation — ≥3 attempts, first ≤10 s.
    static let deactivationRetryDelaysSeconds: [TimeInterval] = [5, 10, 20]

    nonisolated static let defaultFocusModeName = "Do Not Disturb"
    static let verificationDelaySeconds: UInt64 = 1_000_000_000
    /// TASK-060: shortcut-first applies from macOS 14.0 on; CFPreferences is
    /// the primary (and only first) layer on macOS 13 or earlier.
    nonisolated static let shortcutFirstMinimumOSVersion = OperatingSystemVersion(
        majorVersion: 14, minorVersion: 0, patchVersion: 0
    )
    nonisolated static func isOperatingSystemAtLeastShortcutsFirst(
        _ info: ProcessInfo = .processInfo
    ) -> Bool {
        info.isOperatingSystemAtLeast(shortcutFirstMinimumOSVersion)
    }

    private let logger = Logger.dnd
    private let core: DNDCoreWriting
    private let verifier: DNDVerifying
    private let escalator: FocusShortcutEscalating
    private let focusModeName: String
    private let verificationDelay: () async -> Void
    /// TASK-060: injected so tests can exercise both OS tiers.
    private let isShortcutsFirstOS: () -> Bool
    private(set) var lastEvent: ObservabilityEvent?
    private(set) var eventHistory: [ObservabilityEvent] = []
    /// Idempotency: at most one escalation per transition.
    private var didEscalateCurrentTransition = false
    private var pendingVerificationTask: Task<Void, Never>?
    /// 4.1: true while a deactivation has been requested but NOT yet externally
    /// verified — callers (PresenceCoordinator) must retain `ownsSystemDND`
    /// while this is set so the failed release is never orphaned.
    private(set) var hasPendingDeactivationRelease = false
    /// round-2 R6: retry-loop EPOCH. Every scheduled retry loop owns the
    /// current epoch; a newer release bumps it and schedules its OWN retries
    /// without waiting for a cancelled (still-suspended) task to exit. The
    /// superseded loop observes the bump at its next checkpoint and leaves
    /// without touching anything — there is no boolean left stuck true, so
    /// Focus can never stay on because a second release was discarded.
    private var deactivationRetryEpoch = 0
    /// fix-dnd-ownership-lifecycle: fired when a Focally-owned release is
    /// completed by EXTERNAL verification — the coordinator mirrors its
    /// `ownsSystemDND` flag from this notification instead of clearing the
    /// flag up front.
    var onOwnedSystemDNDReleased: (() -> Void)?
    /// 4.2: who owns the system DND right now. `.external` DND (user's manual
    /// Focus at call start) is never released by Focally; a retained
    /// `.ownedByFocally` (orphan of a failed release) is reused, not duplicated.
    enum SystemDNDOwnership: Equatable {
        case none
        case ownedByFocally
        case external
    }

    /// slack-presence-sync 6.4: persisted marker so a relaunch (crash/kill
    /// during a call) can tell Focally's DND residue from the user's manual
    /// Focus, which never sets it. Written by the ledger, consumed exactly
    /// once per launch by `reconcileOwnedSystemDNDAtLaunch`.
    static let ownedSystemDNDDefaultsKey = "FocallyOwnedSystemDND"

    private(set) var systemDNDOwnership: SystemDNDOwnership = .none
    /// fix-dnd-ownership-lifecycle: registered-ownership query — the
    /// terminate path skips the synchronous deactivation when the active
    /// DND is external (registered as the user's).
    var isSystemDNDOwnedByFocally: Bool { systemDNDOwnership == .ownedByFocally }
    /// 4.3: injectable blocking sleep for the terminate-path cleanup.
    private let cleanupPollSleep: (TimeInterval) -> Void
    /// 4.1: injectable backoff sleep between release retries.
    private let retryDelay: (TimeInterval) async -> Void
    /// 6.4: injected persistence for the ownership marker (tests use a suite).
    private let ownershipDefaults: UserDefaults

    init(
        core: DNDCoreWriting,
        verifier: DNDVerifying,
        escalator: FocusShortcutEscalating,
        focusModeName: String = DNDReliabilityService.defaultFocusModeName,
        verificationDelay: @escaping () async -> Void = {
            try? await Task.sleep(nanoseconds: DNDReliabilityService.verificationDelaySeconds)
        },
        isShortcutsFirstOS: @escaping () -> Bool = {
            DNDReliabilityService.isOperatingSystemAtLeastShortcutsFirst()
        },
        retryDelay: @escaping (TimeInterval) async -> Void = { seconds in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        },
        cleanupPollSleep: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
        ownershipDefaults: UserDefaults = .standard
    ) {
        self.core = core
        self.verifier = verifier
        self.escalator = escalator
        self.focusModeName = focusModeName
        self.verificationDelay = verificationDelay
        self.isShortcutsFirstOS = isShortcutsFirstOS
        self.retryDelay = retryDelay
        self.cleanupPollSleep = cleanupPollSleep
        self.ownershipDefaults = ownershipDefaults
    }

    /// Called to request an activation. TASK-060: on macOS 14+ the signed
    /// shortcut IS the first layer (the CFPreferences core is never written);
    /// on macOS ≤ 13 the caller has already performed the legacy core write
    /// and this goes straight to verification (escalating to the shortcut).
    func activationRequested() {
        record(.activationRequested)
        didEscalateCurrentTransition = false
        if isShortcutsFirstOS() {
            scheduleShortcutFirst(targetActive: true)
        } else {
            scheduleVerification(targetActive: true)
        }
    }

    /// Called to request a deactivation — same tiering as activation.
    func deactivationRequested() {
        record(.deactivationRequested)
        didEscalateCurrentTransition = false
        if isShortcutsFirstOS() {
            scheduleShortcutFirst(targetActive: false)
        } else {
            scheduleVerification(targetActive: false)
        }
    }

    /// Stops in-flight verification without firing (cleanup-on-terminate runs
    /// above all layers).
    func cancelPendingVerification() {
        pendingVerificationTask?.cancel()
        pendingVerificationTask = nil
    }

    // MARK: call-reliability 4.1 — release retries with backoff

    /// Schedules the deactivation retry loop after a failed release escalation.
    /// `hasPendingDeactivationRelease` (and thus the caller's ownership) is
    /// retained until the Control Center boolean confirms DND is off.
    /// round-2 R6: no boolean gate, no defer. Each scheduling bumps the epoch
    /// and owns it; a superseded loop exits at its checkpoints. A second
    /// release while the first loop's task is still suspended (cancelled but
    /// parked in its backoff) gets its OWN retries immediately.
    private func scheduleDeactivationReleaseRetries() {
        deactivationRetryEpoch += 1
        let epoch = deactivationRetryEpoch
        hasPendingDeactivationRelease = true
        pendingVerificationTask?.cancel()
        pendingVerificationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for (index, delay) in Self.deactivationRetryDelaysSeconds.enumerated() {
                await self.retryDelay(delay) // tests: fake sleep advances fake clock
                // round-2 R6: superseded (a newer release scheduled its own
                // retries) or cancelled — exit without resetting any gate.
                guard !Task.isCancelled, self.deactivationRetryEpoch == epoch else { return }
                self.record(.deactivationRetryScheduled(attempt: index + 1, delaySeconds: delay))
                do {
                    try await self.escalator.runFocusByName(self.focusModeName)
                } catch {
                    self.record(.escalationFailed(targetActive: false, detail: error.localizedDescription))
                    continue
                }
                await self.verificationDelay()
                guard !Task.isCancelled, self.deactivationRetryEpoch == epoch else { return }
                if !self.verifier.isAnyFocusActive() {
                    // Externally verified: only now is ownership cleared.
                    self.record(.verificationConfirmed(targetActive: false))
                    self.record(.deactivationRetrySucceeded)
                    self.finishDeactivationRelease()
                    return
                }
                self.record(.escalationFailed(targetActive: false, detail: "retry verification mismatch"))
            }
            // Ownership stays retained: the release remains pending for a later
            // call/launch to reconcile (spec: never leave an owned DND orphaned
            // silently).
        }
    }

    private func finishDeactivationRelease() {
        hasPendingDeactivationRelease = false
        if systemDNDOwnership == .ownedByFocally {
            systemDNDOwnership = .none
            ownershipDefaults.set(false, forKey: Self.ownedSystemDNDDefaultsKey)
            // fix-dnd-ownership-lifecycle: notify the coordinator mirror —
            // this is the ONLY place an owned release completes.
            onOwnedSystemDNDReleased?()
        }
    }

    // MARK: call-reliability 4.2 — ownership ledger

    /// Registers an activation performed by Focally. Reuse rule: a retained
    /// ownership from a previous failed release is reused — never a second one.
    func registerOwnedSystemDND() {
        guard systemDNDOwnership == .none else { return }
        systemDNDOwnership = .ownedByFocally
        ownershipDefaults.set(true, forKey: Self.ownedSystemDNDDefaultsKey)
    }

    /// Registers DND found active at call start that Focally did NOT activate.
    /// External DND is never released by Focally and never claimed as owned.
    func registerExternalSystemDND() {
        guard systemDNDOwnership == .none else { return }
        systemDNDOwnership = .external
    }

    /// Releases ownership only when Focally owns it AND the deactivation was
    /// externally verified (no pending release). External DND is untouched.
    /// fix-dnd-ownership-lifecycle: the clearing itself lives in
    /// `finishDeactivationRelease`, shared with the verified release paths.
    func releaseOwnedSystemDNDAfterVerifiedDeactivation() {
        guard systemDNDOwnership == .ownedByFocally, !hasPendingDeactivationRelease else { return }
        finishDeactivationRelease()
    }

    // MARK: slack-presence-sync 6.4 — launch-time orphan reconcile

    /// Crash/kill during a call can leave Focally-owned system DND on with no
    /// live process owning it. The persisted ownership marker (written by the
    /// ledger above) distinguishes our residue from the user's manual Focus,
    /// which never sets it. The marker is consumed exactly once per launch:
    /// when it is set, a Focus is still active, and no focus session was
    /// restored, the standard deactivation path (verification + 4.1 retries)
    /// releases it. A restored focus session may legitimately own the DND, so
    /// it is deliberately left alone.
    /// fix review finding 5: `hasActiveRestoredSession` is consulted BEFORE
    /// any defaults write (a restored session leaves the marker untouched),
    /// and an orphaned marker is NOT deleted up front — it survives until the
    /// repair's external verification completes (a second crash mid-repair
    /// still finds the marker on the next launch).
    @discardableResult
    func reconcileOwnedSystemDNDAtLaunch(hasActiveRestoredSession: Bool) -> Bool {
        // Consulted before ANY defaults write — a restored session may
        // legitimately own the DND; the marker is left for its release path.
        guard !hasActiveRestoredSession else { return false }
        let marker = ownershipDefaults.bool(forKey: Self.ownedSystemDNDDefaultsKey)
        guard marker else { return false }
        guard verifier.isAnyFocusActive() else {
            // Stale marker (Focus already off): nothing to repair — consume.
            ownershipDefaults.set(false, forKey: Self.ownedSystemDNDDefaultsKey)
            return false
        }
        record(.launchOrphanReconciled)
        // The persisted marker says this Focus is Focally-owned: adopt the
        // in-memory ownership so the repair's verified completion
        // (finishDeactivationRelease) clears BOTH the memory state and the
        // persisted marker — until then the marker deliberately persists.
        systemDNDOwnership = .ownedByFocally
        deactivationRequested()
        return true
    }

    // MARK: call-reliability 4.3 — synchronous cleanup on terminate

    /// Blocking cleanup for app termination with an active call: deactivates
    /// DND and polls the external verifier until confirmed or `timeoutSeconds`
    /// elapse. Blocks the calling thread (by design — the process is dying).
    /// ponytail: busy-polls at 100 ms; a condition-variable would be overkill
    /// for a ≤3 s quit path.
    func performSynchronousDeactivationCleanup(timeoutSeconds: TimeInterval = 3) -> Bool {
        cancelPendingVerification()
        core.deactivateDND()
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if !verifier.isAnyFocusActive() {
                record(.verificationConfirmed(targetActive: false))
                finishDeactivationRelease()
                return true
            }
            cleanupPollSleep(0.1)
        }
        // Unverified within timeout: retain ownership for launch reconciliation.
        hasPendingDeactivationRelease = true
        return false
    }

    private func scheduleVerification(targetActive: Bool) {
        pendingVerificationTask?.cancel()
        pendingVerificationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.verificationDelay()
            guard !Task.isCancelled else { return }
            await self.verify(targetActive: targetActive)
        }
    }

    /// TASK-060: macOS 14+ Layer 1 — the signed shortcut runs FIRST. The
    /// CFPreferences core is never invoked here; on failure we surface the
    /// event without silently degrading to the legacy write path.
    private func scheduleShortcutFirst(targetActive: Bool) {
        pendingVerificationTask?.cancel()
        pendingVerificationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard !Task.isCancelled else { return }
            self.didEscalateCurrentTransition = true
            do {
                // Timeout policy: `shortcuts run` is bounded by the shortcuts
                // service timeout (5 s); a failure here is never retried and
                // never falls back to CFPreferences on macOS 14+.
                try await self.escalator.runFocusByName(self.focusModeName)
                guard !Task.isCancelled else { return }
                self.record(.shortcutSucceeded(targetActive: targetActive))
                await self.verificationDelay()
                guard !Task.isCancelled else { return }
                // Layer 2 verification reads the Control Center boolean —
                // never the value any layer wrote.
                await self.verify(targetActive: targetActive)
            } catch {
                guard !Task.isCancelled else { return }
                self.record(.escalationFailed(targetActive: targetActive, detail: error.localizedDescription))
                if targetActive == false {
                    self.scheduleDeactivationReleaseRetries()
                }
            }
        }
    }

    /// Layer 2 verification: reads ONLY the external truth source (`verifier`,
    /// the Control Center boolean in production). It never reads the legacy
    /// CFPreferences key that the core layer writes, so a legacy write can
    /// never self-validate.
    private func verify(targetActive: Bool) async {
        let focusActive = verifier.isAnyFocusActive()
        if focusActive == targetActive {
            // Layer 2 confirmed — no escalation needed.
            record(.verificationConfirmed(targetActive: targetActive))
            if targetActive == false {
                // fix-dnd-ownership-lifecycle: a confirmed deactivation IS the
                // external confirmation — clear the owned marker and the
                // persisted registry now. The coordinator mirrors via
                // onOwnedSystemDNDReleased; nothing clears them up front.
                finishDeactivationRelease()
            }
            return
        }
        guard !didEscalateCurrentTransition else {
            // Shortcut-first tier: the shortcut returned success but the
            // Focus is still active (silent no-effect release). That is a
            // failed release in fact — schedule the 4.1 release retries so
            // an owned DND is never orphaned by an exit-0 no-op shortcut.
            if targetActive == false {
                scheduleDeactivationReleaseRetries()
            }
            return
        }
        didEscalateCurrentTransition = true
        record(.escalationInvoked(targetActive: targetActive))
        do {
            // Timeout/retry policy: invoke once. `shortcuts run` itself is
            // bounded by the shortcuts service timeout; failures are never
            // retried here.
            try await escalator.runFocusByName(focusModeName)
        } catch {
            // Layer 3 failed: surface an observability event, keep app state
            // consistent. For deactivations (targetActive: false) the release
            // is NOT abandoned — retries with backoff are scheduled and the
            // ownership is retained until verification confirms (4.1).
            record(.escalationFailed(targetActive: targetActive, detail: error.localizedDescription))
            if targetActive == false {
                scheduleDeactivationReleaseRetries()
            }
        }
    }

    private func record(_ event: ObservabilityEvent) {
        lastEvent = event
        eventHistory.append(event)
        if case .escalationFailed = event {
            logger.error("DND escalation failed: \(String(describing: event))")
        } else {
            logger.info("DND reliability event: \(String(describing: event))")
        }
    }
}

/// Real Layer 2 reader: Control Center's `NSStatusItem Visible FocusModes` key.
@MainActor
final class ControlCenterFocusVerifier: DNDVerifying {
    private let defaultsDomain = "com.apple.controlcenter"
    private let key = "NSStatusItem Visible FocusModes"

    func isAnyFocusActive() -> Bool {
        // Read via the global domain entry in the control center plist. CFPreferences
        // on another app's domain requires the value to be visible; fall back to the
        // `defaults` CLI when the preference is not readable in-process.
        let cfKey = key as CFString
        let domain = defaultsDomain as CFString
        if let value = CFPreferencesCopyAppValue(cfKey, domain) {
            if let boolValue = value as? Bool { return boolValue }
            if let intValue = value as? Int { return intValue != 0 }
            if let dict = value as? [String: Any] {
                // Control Center stores per-status-item visibility dictionaries in
                // some macOS versions; any truthy entry means the item is visible.
                return dict.values.contains { ($0 as? Bool) == true || ($0 as? Int) == 1 }
            }
        }
        return Self.readViaDefaultsCLI(domain: defaultsDomain, key: key)
    }

    private nonisolated static func readViaDefaultsCLI(domain: String, key: String) -> Bool {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        process.arguments = ["read", domain, key]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let output = String(bytes: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return output == "1"
        } catch {
            return false
        }
    }
}
