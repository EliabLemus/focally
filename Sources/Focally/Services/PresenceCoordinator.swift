import Foundation
import os

enum PresenceState: Equatable {
    case idle
    case calendarMeeting(CalendarMeeting)
    case manualFocus(FocusMode)
    case activeCall(CallClient)
}

/// Seam for the session pause/resume ownership of the call detector.
@MainActor
protocol CallFocusSessionControlling: AnyObject {
    var hasActiveSession: Bool { get }
    var isSessionPaused: Bool { get }
    func pauseSession()
    func resumeSession()
}

extension FocusTimerService: CallFocusSessionControlling {
    var hasActiveSession: Bool { hasSession }
    var isSessionPaused: Bool { isPaused }
}

/// Shared, testable flag for "a call is active right now" — consulted by
/// NotificationService for Layer 4 self-notification suppression.
@MainActor
final class CallActivityTracker {
    static let shared = CallActivityTracker()
    var isCallActive = false
}

@MainActor
protocol PresenceCoordinating: AnyObject {
    var currentPresence: PresenceState { get }
    var isManualFocusActive: Bool { get }
    var currentCalendarMeeting: CalendarMeeting? { get }
    var isSystemDNDActive: Bool { get }
    var ownsSystemDND: Bool { get }
    var wantsSystemDND: Bool { get }
    func refreshSystemDNDStatus() -> Bool

    func manualFocusStarted(mode: FocusMode, systemDNDEnabled: Bool)
    func manualFocusEnded()
    func calendarMeetingUpdated(_ meeting: CalendarMeeting?)
    func calendarSettingsUpdated(_ settings: SlackCalendarSettings)
    func reapplyActivePresence()
    func callStarted(_ client: CallClient)
    func callEnded()
    func callDetectionCleanupOnTerminate()
}

extension PresenceCoordinating {
    var ownsSystemDND: Bool { false }
    var wantsSystemDND: Bool { false }
    func refreshSystemDNDStatus() -> Bool { isSystemDNDActive }

    func manualFocusStarted(mode: FocusMode) {
        manualFocusStarted(mode: mode, systemDNDEnabled: true)
    }

    func reapplyActivePresence() {}

    func callStarted(_ client: CallClient) {}
    func callEnded() {}
    func callDetectionCleanupOnTerminate() {}
}

/// fix-presence-slack-state-loss: module alias — the snapshot type lives
/// nested in `SlackService`; the alias keeps the protocol signature short.
typealias SlackStatusSnapshot = SlackService.SlackStatusSnapshot

@MainActor
protocol PresenceSlackServicing: AnyObject {
    var isEnabled: Bool { get }
    var workspaceEmojiCodes: [String] { get }
    func savedStatusEmoji() -> String
    func setStatus(text: String, expirationTimestamp: Int, taskEmoji: String?, fallbackEmoji: String?)
    func clearStatus()
    @discardableResult
    func requestSlackDNDSnooze(minutes: Int) -> Bool
    func disableSlackDND()
    // slack-presence-sync 6.1/6.2 — status restore & manual-override pause.
    /// fix-presence-slack-state-loss: the pre-overwrite capture goes through
    /// this requirement. There is deliberately NO default implementation —
    /// an empty default is exactly how the pre-fetch silently never ran.
    func saveCurrentStatus(completion: ((SlackStatusSnapshot?) -> Void)?)
    /// slack-clear-fallback: restore reports what actually happened. Every
    /// non-mismatch failure path falls back to `clearStatus()` inside the
    /// service — callers never need to clear again on a failed restore.
    func restoreSavedStatus(completion: ((SlackStatusRestoreOutcome) -> Void)?)
    /// True when the live Slack profile still shows the status Focally set
    /// (users.profile.get check). False → the user changed it manually and
    /// status sync pauses until the next presence transition (6.2).
    func confirmFocallyStatusStillLive(completion: @escaping (Bool) -> Void)
    /// call-reliability 4.3: blocking status clear for the terminate path.
    @discardableResult
    func clearStatusSynchronously(timeoutSeconds: TimeInterval) -> Bool
}

/// slack-clear-fallback: what the end-of-call status restore did.
enum SlackStatusRestoreOutcome: Equatable {
    /// The user's saved status was written back.
    case restored
    /// Restore was impossible (no snapshot / fetch failed twice / restore
    /// write failed) — `clearStatus()` ran instead.
    case clearedAsFallback
    /// The live status no longer matches what Focally set — the user changed
    /// it manually mid-presence; it is kept as-is.
    case keptManualStatus
    /// Nothing could be done (e.g. no Slack token configured).
    case unavailable
}

extension PresenceSlackServicing {
    /// Default for test fakes: no workspace emoji list loaded, so the
    /// unknown-shortcode warning (TASK-058) is silently skipped.
    var workspaceEmojiCodes: [String] { [] }
    func restoreSavedStatus(completion: ((SlackStatusRestoreOutcome) -> Void)?) { completion?(.restored) }
    func confirmFocallyStatusStillLive(completion: @escaping (Bool) -> Void) { completion(true) }
    func clearStatusSynchronously(timeoutSeconds: TimeInterval) -> Bool { false }
}

@MainActor
protocol PresenceDNDServicing: AnyObject {
    var isDNDActive: Bool { get }
    @discardableResult func refreshDNDStatus() -> Bool
    func activateDND()
    func deactivateDND()
    /// call-reliability 4.3: blocking DND deactivation for the terminate path.
    @discardableResult func performSynchronousDeactivationCleanup(timeoutSeconds: TimeInterval) -> Bool
}

extension PresenceDNDServicing {
    @discardableResult
    func refreshDNDStatus() -> Bool { isDNDActive }
    /// call-reliability 4.3: blocking DND deactivation for the terminate path.
    @discardableResult
    func performSynchronousDeactivationCleanup(timeoutSeconds: TimeInterval) -> Bool { false }
}

extension DNDService {
    func performSynchronousDeactivationCleanup(timeoutSeconds: TimeInterval) -> Bool {
        guard let reliabilityService else { return false }
        return MainActor.assumeIsolated {
            reliabilityService.performSynchronousDeactivationCleanup(timeoutSeconds: timeoutSeconds)
        }
    }
}

/// call-reliability 4.2 — ownership ledger seam consumed by the coordinator:
/// external DND at call start is registered, never released; owned DND is
/// released exactly once after verified deactivation.
/// fix-dnd-ownership-lifecycle: the ledger (not the coordinator) owns the
/// release timing — the coordinator mirrors the verified completion.
@MainActor
protocol SystemDNDOwnershipLedging: AnyObject {
    func registerOwnedSystemDND()
    func registerExternalSystemDND()
    func releaseOwnedSystemDNDAfterVerifiedDeactivation()
    /// Registered-ownership query — the terminate path must NOT deactivate
    /// external (user) DND on quit.
    var isSystemDNDOwnedByFocally: Bool { get }
    /// Fired when the ledger completes an owned release after externally
    /// verified deactivation — the coordinator mirrors `ownsSystemDND` from
    /// this notification instead of clearing the flag up front.
    var onOwnedSystemDNDReleased: (() -> Void)? { get set }
}

extension DNDReliabilityService: SystemDNDOwnershipLedging {}

extension SlackService: PresenceSlackServicing {
    func requestSlackDNDSnooze(minutes: Int) -> Bool {
        guard isEnabled, let token, !token.isEmpty else { return false }

        // SlackService's existing API reports request-preparation failures through
        // connectionError. A sentinel distinguishes a new synchronous failure from
        // an error left behind by an earlier request.
        let previousError = connectionError
        let preparationSentinel = "presence-dnd-preparation-\(UUID().uuidString)"
        connectionError = preparationSentinel
        setSlackDNDSnooze(minutes: minutes)
        guard connectionError == preparationSentinel else { return false }
        connectionError = previousError
        return true
    }
}
extension DNDService: PresenceDNDServicing {}

@MainActor
final class DefaultPresenceCoordinator: PresenceCoordinating {
    private enum SlackDNDSource: Equatable {
        case manual(UUID)
        case calendar(String)
    }

    private struct SlackDNDRequest: Equatable {
        let source: SlackDNDSource
        let minutes: Int
    }

    static let shared = DefaultPresenceCoordinator(
        slackService: SlackService.shared,
        dndService: DNDService.shared
    )

    private let slackService: PresenceSlackServicing
    private let dndService: PresenceDNDServicing
    private let now: () -> Date
    private let scheduleDNDReconciliation: (@escaping @MainActor () -> Void) -> Void
    private var manualMode: FocusMode?
    private var manualSystemDNDEnabled = true
    private var rememberedMeeting: CalendarMeeting?
    private var calendarSettings = SlackCalendarSettings()
    private(set) var activeCallClients: [CallClient] = []
    private var callStartedUnderCalendarPresence = false
    private var callPausedSessionByCallDetection = false
    private var sessionController: (any CallFocusSessionControlling)?
    private let callSettingsProvider: () -> CallDetectionSettings
    private let callEmojiLogger = Logger.callDetection
    private(set) var ownsSystemDND = false
    private(set) var wantsSystemDND = false
    private var ownedSlackDNDRequest: SlackDNDRequest?
    /// 4.2: ownership ledger (DNDReliabilityService in production).
    /// fix-dnd-ownership-lifecycle: the ledger reports each verified owned
    /// release — `ownsSystemDND` mirrors it and is never cleared up front.
    var dndOwnershipLedger: (any SystemDNDOwnershipLedging)? {
        didSet {
            dndOwnershipLedger?.onOwnedSystemDNDReleased = { [weak self] in
                self?.ownsSystemDND = false
            }
        }
    }
    /// 3.2: notice-mode captures — soft presence (no DND/pause/status).
    private(set) var isNoticePresenceActive = false
    private var noticeCallClients: [CallClient] = []
    /// Test seam: mirrors every emitted diagnostic event code without OSLog.
    var callPresenceEventSink: ((CallPresenceEvent) -> Void)?
    /// In-app diagnostics (audit-call-presence-lifecycle): every production
    /// event is also recorded here so Calls settings can show recent history
    /// without a terminal. In memory only, bounded, opaque codes only.
    private let diagnostics: CallPresenceDiagnostics
    private func emitCallPresenceEvent(_ event: CallPresenceEvent) {
        callEmojiLogger.callPresenceEvent(event)
        diagnostics.record(event)
        callPresenceEventSink?(event)
    }
    /// Local UI (menu bar) reacts to notice start/end through this
    /// notification — no polling; posted only when the flag flips.
    private func setNoticePresence(_ active: Bool) {
        guard isNoticePresenceActive != active else { return }
        isNoticePresenceActive = active
        NotificationCenter.default.post(name: .noticePresenceDidChange, object: self)
    }
    /// 6.1: Focally saved the user's status before overwriting → restore (not
    /// clear) when this presence ends.
    private var didOverrideStatusForPresence = false
    /// fix review finding 1: set ONLY when the first write actually landed
    /// (the capture's completion ran for this presence). `didOverride…` alone
    /// is optimistic — a presence that ends while its capture is still
    /// pending overwrote nothing, so idle must neither restore nor clear.
    private var didWriteStatusForPresence = false
    private var slackStatusSyncPausedForPresence = false
    /// fix-presence-slack-state-loss: bumped on every presence transition. A
    /// first write whose capture completion arrives after the presence ended
    /// or changed (generation moved) is discarded.
    private var slackStatusTransitionGeneration = 0
    /// fix review finding 4: generation-only transition reset — the outgoing
    /// presence's pause/override flags survive INTO `applyIdle`, which
    /// consumes them (no write / restore) and performs the full reset at its
    /// end. Pending writes of the outgoing presence still die.
    private func bumpSlackStatusTransitionGeneration() {
        slackStatusTransitionGeneration += 1
    }
    private func resetSlackSyncForTransition() {
        didOverrideStatusForPresence = false
        didWriteStatusForPresence = false
        slackStatusSyncPausedForPresence = false
        slackStatusTransitionGeneration += 1
    }
    /// 6.2: Slack status sync paused (manual override detected) until the next
    /// presence transition.
    private func pauseSlackStatusSyncForPresence() {
        guard !slackStatusSyncPausedForPresence else { return }
        slackStatusSyncPausedForPresence = true
        callEmojiLogger.info("Slack status sync paused for this presence: the user set a manual status; sync resumes on the next transition.")
    }
    /// 6.1/6.2: saves the user's status before Focally's first overwrite of
    /// this presence; on re-applies, overwrites only while Focally's status is
    /// still live on the profile — a manual change pauses sync until the next
    /// transition.
    /// fix-presence-slack-state-loss: the FIRST write chains to the capture's
    /// completion — it must not race the fetch. If the presence ended or
    /// changed (generation moved) or the sync paused before the completion
    /// arrives, the write is discarded without a visible error.
    private func overwriteSlackStatus(_ write: @escaping () -> Void) {
        guard !slackStatusSyncPausedForPresence else { return }
        if didOverrideStatusForPresence {
            // fix review finding 2: while the FIRST capture is still pending
            // the live-vs-set baseline (`focallySetStatusByWorkspace`) is
            // empty — comparing against it would declare a false manual
            // override. The pending capture's completion chains the write, so
            // this re-apply is a deliberate no-op.
            guard didWriteStatusForPresence else { return }
            let generation = slackStatusTransitionGeneration
            slackService.confirmFocallyStatusStillLive { [weak self] live in
                guard let self,
                      // fix review finding 2: the presence may have ended while
                      // this confirmation query was in flight — a generation
                      // mismatch discards the write instead of landing it.
                      self.slackStatusTransitionGeneration == generation,
                      !self.slackStatusSyncPausedForPresence else { return }
                if live { write() } else { self.pauseSlackStatusSyncForPresence() }
            }
        } else {
            didOverrideStatusForPresence = true
            let generation = slackStatusTransitionGeneration
            slackService.saveCurrentStatus { [weak self] _ in
                guard let self,
                      self.slackStatusTransitionGeneration == generation,
                      !self.slackStatusSyncPausedForPresence else { return }
                // fix review finding 1: from here the overwrite is real — the
                // end of this presence restores (never blindly clears).
                self.didWriteStatusForPresence = true
                write()
            }
        }
    }

    private(set) var currentPresence: PresenceState = .idle
    var isManualFocusActive: Bool { manualMode != nil }
    var currentCalendarMeeting: CalendarMeeting? { rememberedMeeting }
    var isSystemDNDActive: Bool { dndService.isDNDActive }
    func refreshSystemDNDStatus() -> Bool { dndService.refreshDNDStatus() }

    init(
        slackService: PresenceSlackServicing,
        dndService: PresenceDNDServicing,
        now: @escaping () -> Date = Date.init,
        scheduleDNDReconciliation: @escaping (@escaping @MainActor () -> Void) -> Void = { action in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { action() }
        },
        sessionController: (any CallFocusSessionControlling)? = nil,
        callSettingsProvider: @escaping () -> CallDetectionSettings = { CallDetectionSettingsStore().currentSettings() },
        diagnostics: CallPresenceDiagnostics = .shared
    ) {
        self.slackService = slackService
        self.dndService = dndService
        self.now = now
        self.scheduleDNDReconciliation = scheduleDNDReconciliation
        self.sessionController = sessionController
        self.callSettingsProvider = callSettingsProvider
        self.diagnostics = diagnostics
    }

    /// Task 2.1: the `shared` singleton is built before the app's
    /// FocusTimerService exists, so AppDelegate attaches it at launch.
    /// Idempotent for the identical controller; replacing a different
    /// controller is refused (the singleton must not change mid-run).
    @discardableResult
    func attachSessionController(_ controller: any CallFocusSessionControlling) -> Bool {
        if let existing = sessionController {
            guard existing === controller else {
                callEmojiLogger.error("Refusing to replace an already-attached session controller.")
                return false
            }
            return true
        }
        sessionController = controller
        return true
    }

    func manualFocusStarted(mode: FocusMode, systemDNDEnabled: Bool) {
        manualMode = mode.sanitized()
        manualSystemDNDEnabled = systemDNDEnabled
        resetSlackSyncForTransition()
        applyWinningPresence()
    }

    func manualFocusEnded() {
        manualMode = nil
        resetSlackSyncForTransition()
        applyWinningPresence()
    }

    func calendarMeetingUpdated(_ meeting: CalendarMeeting?) {
        let changed = meeting?.id != rememberedMeeting?.id
        rememberedMeeting = meeting
        if changed {
            if manualMode != nil {
                // Focus owns the presence; no apply runs now — but writes of
                // the outgoing meeting must still die.
                bumpSlackStatusTransitionGeneration()
            } else if meeting == nil && winningCallClient == nil {
                // fix review finding 4: transition to IDLE — the reset of the
                // pause/override indicators must NOT precede `applyIdle()`:
                // a detected manual override (pause) or a real overwrite
                // (restore) must still be honored while going idle. Only the
                // generation bumps here; `applyIdle` performs the full reset
                // at its end.
                bumpSlackStatusTransitionGeneration()
            } else {
                // A new non-idle presence wins: the pause does not leak into
                // its first write — full reset, as before.
                resetSlackSyncForTransition()
            }
        }
        guard manualMode == nil else { return }
        applyWinningPresence()
    }

    func calendarSettingsUpdated(_ settings: SlackCalendarSettings) {
        calendarSettings = settings
        guard manualMode == nil else { return }
        applyWinningPresence()
    }

    func reapplyActivePresence() {
        guard manualMode != nil || rememberedMeeting != nil || !activeCallClients.isEmpty else { return }
        applyWinningPresence()
    }

    // MARK: Call detection presence

    func callStarted(_ client: CallClient) {
        let settings = callSettingsProvider()
        // 3.1: capture without an active meeting — trusted natives are always a
        // call; anything else follows the configured mode (default .notice).
        if rememberedMeeting == nil,
           CallDetectionSettings.presenceMode(forBundlePrefix: client.bundlePrefix, setting: settings.uncorroboratedBrowserCapture) == .notice {
            guard !noticeCallClients.contains(where: { $0.bundlePrefix == client.bundlePrefix }) else { return }
            noticeCallClients.append(client)
            setNoticePresence(true)
            emitCallPresenceEvent(.noticeStarted)
            emitCallPresenceEvent(.skippedNoticeMode)
            return
        }

        guard !activeCallClients.contains(where: { $0.bundlePrefix == client.bundlePrefix }) else { return }
        let isFirstCapture = activeCallClients.isEmpty
        activeCallClients.append(client)
        // Calendar presence already showing when the call starts is richer
        // (title); the call must not overwrite it, but still pauses the session.
        callStartedUnderCalendarPresence = isFirstCapture && manualMode == nil && rememberedMeeting != nil
        guard isFirstCapture else { return }

        emitCallPresenceEvent(.callStarted)
        if settings.pauseFocusDuringCalls, let sessionController, sessionController.hasActiveSession {
            // A session the USER paused manually must never be resumed by us —
            // and is not paused again (double-pause would double-count pause time).
            let alreadyPausedByUser = sessionController.isSessionPaused
            callPausedSessionByCallDetection = !alreadyPausedByUser
            if !alreadyPausedByUser {
                sessionController.pauseSession()
                emitCallPresenceEvent(.sessionPauseRequested)
            }
        }
        CallActivityTracker.shared.isCallActive = true
        applyWinningPresence()
    }

    func callEnded() {
        // The detector's single callEnded tears down EVERYTHING — notice
        // captures and full calls alike. Clear notice presence
        // unconditionally: a notice capture overlapping a full call must not
        // leave isNoticePresenceActive stuck on after the final end.
        let hadNoticePresence = isNoticePresenceActive
        noticeCallClients = []
        setNoticePresence(false)
        if hadNoticePresence {
            emitCallPresenceEvent(.noticeEnded)
        }
        guard !activeCallClients.isEmpty else { return }
        activeCallClients = []
        callStartedUnderCalendarPresence = false
        CallActivityTracker.shared.isCallActive = false
        emitCallPresenceEvent(.callEnded)
        let hadOwnedPause = callPausedSessionByCallDetection
        callPausedSessionByCallDetection = false
        // Only resume a session the detector paused; if the session ended while
        // the call was active there is nothing to resume.
        if hadOwnedPause, let sessionController,
           sessionController.hasActiveSession, sessionController.isSessionPaused {
            sessionController.resumeSession()
            emitCallPresenceEvent(.sessionResumeRequested)
        }
        applyWinningPresence()
    }

    func callDetectionCleanupOnTerminate() {
        guard !activeCallClients.isEmpty else { return }
        activeCallClients = []
        callStartedUnderCalendarPresence = false
        callPausedSessionByCallDetection = false
        CallActivityTracker.shared.isCallActive = false
        // 4.3: blocking cleanup — the process is dying; no fire-and-forget.
        slackService.clearStatusSynchronously(timeoutSeconds: 3)
        // fix-dnd-ownership-lifecycle: consult the REGISTERED ownership before
        // the synchronous deactivation — external (user) DND must survive the
        // quit. The blocking Slack clear above still runs either way.
        guard dndOwnershipLedger?.isSystemDNDOwnedByFocally ?? ownsSystemDND else { return }
        if dndService.performSynchronousDeactivationCleanup(timeoutSeconds: 3) {
            ownsSystemDND = false
            dndOwnershipLedger?.releaseOwnedSystemDNDAfterVerifiedDeactivation()
        }
    }

    /// While a call is active the call presence wins — except when the call
    /// started under an already-showing calendar meeting (calendar keeps the
    /// presence until the meeting ends).
    private var winningCallClient: CallClient? {
        guard let client = activeCallClients.first else { return nil }
        if callStartedUnderCalendarPresence, rememberedMeeting != nil { return nil }
        return client
    }

    private func applyWinningPresence() {
        if let client = winningCallClient {
            currentPresence = .activeCall(client)
            applyActiveCall(client)
        } else if let manualMode {
            currentPresence = .manualFocus(manualMode)
            applyManualFocus(manualMode)
        } else if let rememberedMeeting {
            currentPresence = .calendarMeeting(rememberedMeeting)
            applyCalendarMeeting(rememberedMeeting)
        } else {
            currentPresence = .idle
            applyIdle()
        }
    }

    private func applyActiveCall(_ client: CallClient) {
        let settings = callSettingsProvider()
        if settings.callStatusEnabled {
            if slackService.isEnabled {
                emitCallPresenceEvent(.slackStatusRequested)
                // TASK-058: apply the user's per-client emoji overrides (emoji only;
                // attribution and display name stay code-defined).
                let resolved = client.applyingEmojiOverrides(
                    settings.callClientEmojiOverrides,
                    unknownEmoji: settings.unknownCallClientEmoji
                )
                warnIfEmojiNotInWorkspace(resolved.emoji)
                let expiration = Int(now().addingTimeInterval(4 * 3600).timeIntervalSince1970)
                overwriteSlackStatus { [weak self] in
                    self?.slackService.setStatus(
                        text: settings.sanitizedStatusMessage,
                        expirationTimestamp: expiration,
                        taskEmoji: resolved.emoji,
                        fallbackEmoji: self?.slackService.savedStatusEmoji()
                    )
                }
            } else {
                // Known branch: Slack integration not connected — the status
                // write is skipped for that reason (static reason code).
                emitCallPresenceEvent(.slackSkippedNotConnected)
            }
        }
        if settings.enableDNDDuringCalls {
            // No synchronous result API here — this is a request, not "applied".
            emitCallPresenceEvent(.dndActivateRequested)
        }
        applySystemDND(shouldActivate: settings.enableDNDDuringCalls)
    }

    /// Best-effort warning (TASK-058): if the workspace emoji list is loaded and
    /// does not contain the shortcode, log so the user can debug an emoji Slack
    /// silently dropped. Not blocking — the workspace list can be partial.
    private func warnIfEmojiNotInWorkspace(_ emoji: String) {
        let codes = slackService.workspaceEmojiCodes
        guard !codes.isEmpty, !codes.contains(emoji) else { return }
        callEmojiLogger.warning("Call emoji \(emoji) not found in the loaded workspace emoji list; Slack may drop it.")
    }

    private func applyIdle() {
        // 6.1: restore (not clear) — but only what Focally overwrote; a manual
        // user status detected mid-presence was never overwritten (6.2).
        if slackStatusSyncPausedForPresence {
            // fix-presence-slack-state-loss: the user set a manual status
            // mid-presence — it stays untouched. NO profile write at all on
            // any workspace (neither clearStatus nor restoreSavedStatus);
            // only the DND side of the presence is released below.
            callEmojiLogger.info("Slack status left untouched at presence end: the user set a manual status mid-presence")
        } else if didWriteStatusForPresence {
            // slack-clear-fallback: every non-mismatch failure path inside
            // SlackService.restoreSavedStatus already falls back to
            // clearStatus() (and emits slack.clear:requested). Deliberately
            // NO second clearStatus() here — a "bad" outcome means the status
            // was intentionally kept (manual change) or nothing is settable
            // (no token). The completion only mirrors the outcome into the
            // CallDetection log stream the owner triages.
            slackService.restoreSavedStatus { [weak self] outcome in
                guard let self else { return }
                switch outcome {
                case .restored:
                    self.callEmojiLogger.info("Slack status restored after presence end")
                case .clearedAsFallback:
                    self.callEmojiLogger.warning("Slack call status cleared after failed restore")
                case .keptManualStatus:
                    self.callEmojiLogger.info("Slack status kept after presence end: changed manually mid-presence")
                case .unavailable:
                    self.callEmojiLogger.error("Slack status not cleared after presence end: no token")
                }
            }
        } else if didOverrideStatusForPresence {
            // fix review finding 1: the presence ended while its first capture
            // was still pending — no snapshot was captured and no overwrite
            // happened, so the live profile still holds the USER's status.
            // Neither restore nor clear may run: restore would fall back to
            // clearStatus and destroy it.
            callEmojiLogger.info("Slack status left untouched at presence end: the presence ended before Focally's first write")
        } else {
            slackService.clearStatus()
        }
        resetSlackSyncForTransition()
        releaseOwnedDND()
    }

    private func applyManualFocus(_ mode: FocusMode) {
        if slackService.isEnabled {
            let expiration = Int(now().addingTimeInterval(TimeInterval(mode.sanitizedDurationMinutes * 60)).timeIntervalSince1970)
            slackService.setStatus(
                text: mode.statusText,
                expirationTimestamp: expiration,
                taskEmoji: mode.emoji,
                fallbackEmoji: slackService.savedStatusEmoji()
            )
        }
        applySystemDND(shouldActivate: manualSystemDNDEnabled && mode.enableMacOSDND)
        applySlackDND(
            request: mode.enableSlackDND
                ? SlackDNDRequest(source: .manual(mode.id), minutes: mode.sanitizedDurationMinutes)
                : nil
        )
    }

    private func applyCalendarMeeting(_ meeting: CalendarMeeting) {
        if calendarSettings.showCalendarInSlack {
            let text: String
            switch calendarSettings.titleDisplay {
            case .showFullTitle:
                text = meeting.title
            case .showVideoCallOnly:
                text = AppLanguage.shared.localizedString(
                    meeting.hasVideoCall ? "calendar_in_video_call" : "calendar_in_meeting"
                )
            case .hideTitle:
                text = ""
            }

            let extractedEmojis = EmojiExtractor.shared.extractAllEmojis(from: meeting.title)
            let eventEmoji = calendarSettings.useEventEmojisForStatus && !extractedEmojis.isEmpty
                ? EmojiExtractor.shared.concatenate(emojis: extractedEmojis)
                : nil
            overwriteSlackStatus { [weak self] in
                self?.slackService.setStatus(
                    text: text,
                    expirationTimestamp: Int(meeting.endTime.timeIntervalSince1970),
                    taskEmoji: eventEmoji,
                    fallbackEmoji: nil
                )
            }
        } else {
            slackService.clearStatus()
        }

        let shouldActivateDND = calendarSettings.activateDNDForVideoCalls && meeting.hasVideoCall
        let remainingMinutes = max(1, Int(ceil(meeting.endTime.timeIntervalSince(now()) / 60)))
        applySystemDND(shouldActivate: shouldActivateDND)
        applySlackDND(
            request: shouldActivateDND
                ? SlackDNDRequest(source: .calendar(meeting.id), minutes: remainingMinutes)
                : nil
        )
    }

    private func applySystemDND(shouldActivate: Bool) {
        wantsSystemDND = shouldActivate
        if shouldActivate {
            // 4.2: DND already on and not ours → external ownership (never
            // released by Focally). Ours and still on is reused. Ours with a
            // pending (unverified) release already flipped the DND-service
            // mirror off → re-activate: fix-dnd-ownership-lifecycle, wants
            // came back before the release was confirmed.
            if dndService.isDNDActive {
                if !ownsSystemDND {
                    dndOwnershipLedger?.registerExternalSystemDND()
                }
                return
            }
            dndService.activateDND()
            ownsSystemDND = true
            dndOwnershipLedger?.registerOwnedSystemDND()
        } else if ownsSystemDND {
            // fix-dnd-ownership-lifecycle: the coordinator NO LONGER clears
            // ownsSystemDND or the persisted marker here — the reliability
            // service clears both only after externally verifying the DND is
            // off (then notifies via onOwnedSystemDNDReleased). A process
            // death in between leaves the marker for launch reconciliation.
            let mirrorWasActive = dndService.isDNDActive
            dndService.deactivateDND()
            if !mirrorWasActive {
                scheduleDNDReconciliation { [weak self] in
                    self?.reconcilePendingSystemDNDRelease()
                }
            }
        }
    }

    private func reconcilePendingSystemDNDRelease() {
        guard ownsSystemDND, !wantsSystemDND else { return }
        // fix-dnd-ownership-lifecycle: re-request the deactivation only — the
        // release itself completes through the ledger's verified path
        // (onOwnedSystemDNDReleased); this method never clears ownership.
        dndService.deactivateDND()
    }

    private func applySlackDND(request: SlackDNDRequest?) {
        if let request {
            guard request != ownedSlackDNDRequest else { return }
            if slackService.requestSlackDNDSnooze(minutes: request.minutes) {
                ownedSlackDNDRequest = request
            }
        } else if ownedSlackDNDRequest != nil {
            slackService.disableSlackDND()
            ownedSlackDNDRequest = nil
        }
    }

    private func releaseOwnedDND() {
        applySystemDND(shouldActivate: false)
        applySlackDND(request: nil)
    }
}

extension Notification.Name {
    /// Posted by `DefaultPresenceCoordinator` (object: the coordinator) when
    /// `isNoticePresenceActive` flips — local UI indication, no polling.
    static let noticePresenceDidChange = Notification.Name("noticePresenceDidChange")
}
