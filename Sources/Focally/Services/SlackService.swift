import Foundation
import Observation
import os.log

enum SlackOperationState: Equatable {
    case idle
    case working
    case success(String)
    case failed(String)
}

@Observable
class SlackService {
    typealias RequestPerformer = (URLRequest, @escaping (Data?, URLResponse?, Error?) -> Void) -> Void
    typealias EmojiUsageRecorder = (String) -> Void

    static let shared = SlackService()
    static let defaultStatusEmoji = ":hourglass_flowing_sand:"
    static let statusEmojiDefaultsKey = "slackStatusEmoji"
    static let emojiListURL = URL(string: "https://slack.com/api/emoji.list")!
    static let profileSetURL = URL(string: "https://slack.com/api/users.profile.set")!
    static let usersProfileGetURL = URL(string: "https://slack.com/api/users.profile.get")!
    static let authTestURL = URL(string: "https://slack.com/api/auth.test")!

    private let enabledDefaults: UserDefaults
    @ObservationIgnored private var suppressEnabledPersistence = false

    var isEnabled: Bool = false {
        didSet {
            guard !suppressEnabledPersistence else { return }
            enabledDefaults.set(isEnabled, forKey: "slackEnabled")
            if isEnabled && token != nil {
                refreshEmojiCatalogIfPossible()
            }
        }
    }
    var isConnected: Bool = false
    var connectionError: String?
    var connectionTestState: SlackOperationState = .idle
    var lastStatusText: String?
    var workspaceEmojiCodes: [String] = []
    var workspaceEmojiImageURLs: [String: String] = [:]
    var lastActionMessage: String?
    /// multi-workspace-slack: espejo observable de la lista de workspaces
    /// (ids/nombres/primario; los tokens viven en el Keychain).
    private(set) var workspaces: [SlackWorkspaceMetadata] = []

    private let logger = Logger.slack
    private let dndSetSnoozeURL = URL(string: "https://slack.com/api/dnd.setSnooze")!
    private let requestPerformer: RequestPerformer?
    private let emojiUsageRecorder: EmojiUsageRecorder
    private let testTokenOverride: String??
    private let now: () -> Date
    private let emojiCatalogFreshnessInterval: TimeInterval
    private var emojiRefreshInFlight = false
    private var lastEmojiRefreshAt: Date?
    private var lastEmojiRefreshToken: String?

    // MARK: multi-workspace-slack — motores por workspace

    /// Motor por workspace: SU `SlackAPIClient` y SU `SlackStatusService`.
    /// `SlackAPIClient` sigue siendo la ÚNICA gate 429/Retry-After; como su
    /// estado por-método vive por instancia, una instancia por workspace lo
    /// hace per-token sin tocar el cliente.
    private struct WorkspaceEngine {
        let metadata: SlackWorkspaceMetadata
        let client: SlackAPIClient
        let statusService: SlackStatusService
        let token: String?
    }

    private let workspaceStore: SlackWorkspaceStore?
    private let makeClient: () -> SlackAPIClient
    private var engines: [WorkspaceEngine] = []

    /// Test seam multi-workspace: mismo patrón que `callPresenceEventSink` —
    /// fallo por workspace (ver `emitWorkspaceDiagnosticEvent`).
    var workspaceDiagnosticEventSink: ((SlackWorkspaceDiagnosticEvent) -> Void)?

    private var primaryEngine: WorkspaceEngine? {
        engines.first(where: { $0.metadata.isPrimary }) ?? engines.first
    }

    var token: String? {
        get {
            if let testTokenOverride {
                return testTokenOverride
            }
            return workspaceStore?.primaryToken
        }
        set {
            lastEmojiRefreshAt = nil
            lastEmojiRefreshToken = nil
            workspaceEmojiCodes = []
            workspaceEmojiImageURLs = [:]
            if let workspaceStore {
                // Alcance primario (compat con el flujo de token único):
                // actualiza el token del workspace primario.
                workspaceStore.setPrimaryToken(newValue)
                rebuildEngines()
                // Paridad con el comportamiento previo: al cambiar el token
                // del primario se limpia SU gate — los demás workspaces
                // conservan sus deadlines 429 (aislamiento per-token).
                engines.first(where: { $0.metadata.isPrimary })?.client.clearRateLimits()
            }
        }
    }

    // MARK: - Gestión de workspaces (multi-workspace-slack)

    @discardableResult
    func addWorkspace(name: String, token: String) -> SlackWorkspaceMetadata? {
        guard let workspaceStore else { return nil }
        let metadata = workspaceStore.addWorkspace(name: name, token: token)
        rebuildEngines()
        return metadata
    }

    func removeWorkspace(id: String) {
        guard let workspaceStore else { return }
        workspaceStore.removeWorkspace(id: id)
        rebuildEngines()
    }

    func setPrimaryWorkspace(id: String) {
        guard let workspaceStore else { return }
        workspaceStore.setPrimary(id: id)
        rebuildEngines()
    }

    /// Reconstruye los motores desde el store. Los clientes de workspaces que
    /// sobreviven se conservan (sus deadlines 429 son estado per-token); los
    /// motores de workspaces removidos mueren con su gate.
    private func rebuildEngines() {
        guard let workspaceStore else { return }
        let existing = Dictionary(uniqueKeysWithValues: engines.map { ($0.metadata.id, $0) })
        engines = workspaceStore.workspaces.compactMap { metadata in
            guard let token = workspaceStore.token(for: metadata), !token.isEmpty else { return nil }
            if let kept = existing[metadata.id] {
                return WorkspaceEngine(metadata: metadata, client: kept.client, statusService: kept.statusService, token: token)
            }
            let client = makeClient()
            return WorkspaceEngine(metadata: metadata, client: client, statusService: SlackStatusService(client: client), token: token)
        }
        workspaces = workspaceStore.workspaces
    }

    // MARK: - Fan-out multi-workspace

    private struct WorkspaceOutcome {
        let engine: WorkspaceEngine
        let result: Result<Void, SlackError>
        var isSuccess: Bool {
            if case .success = result { return true }
            return false
        }
    }

    /// Fan-out con aislamiento de fallos: lanza la operación en todos los
    /// motores dados, agrega en main y emite UN evento diagnóstico por
    /// workspace fallido. `operation` MUST completar exactamente una vez.
    private func fanOut(
        engines: [WorkspaceEngine],
        operation: @escaping (WorkspaceEngine, @escaping (Result<Void, SlackError>) -> Void) -> Void,
        diagnosticCode: SlackWorkspaceDiagnosticEvent.Code,
        emitDiagnostics: Bool = true,
        completion: @escaping ([WorkspaceOutcome]) -> Void
    ) {
        guard !engines.isEmpty else {
            DispatchQueue.main.async { completion([]) }
            return
        }
        let lock = NSLock()
        var outcomes: [WorkspaceOutcome] = []
        let group = DispatchGroup()
        for engine in engines {
            group.enter()
            operation(engine) { result in
                lock.lock()
                outcomes.append(WorkspaceOutcome(engine: engine, result: result))
                lock.unlock()
                group.leave()
            }
        }
        group.notify(queue: .main) { [weak self] in
            guard let self else { completion([]); return }
            if emitDiagnostics {
                for outcome in outcomes where !outcome.isSuccess {
                    self.emitWorkspaceDiagnosticEvent(
                        SlackWorkspaceDiagnosticEvent(
                            workspaceId: outcome.engine.metadata.id,
                            workspaceName: outcome.engine.metadata.name,
                            code: diagnosticCode
                        )
                    )
                }
            }
            completion(outcomes)
        }
    }

    /// multi-workspace-slack: fallo por workspace con el patrón de
    /// `callPresenceEventSink` — os_log + sink opcional, entrega en main.
    /// Sin tokens ni status text: solo id/nombre/código.
    private func emitWorkspaceDiagnosticEvent(_ event: SlackWorkspaceDiagnosticEvent) {
        Logger.callDetection.info("Workspace diagnostic \(event.code.rawValue) workspace=\(event.workspaceName)")
        let sink = workspaceDiagnosticEventSink
        DispatchQueue.main.async { sink?(event) }
    }

    // MARK: - Public API

    func savedStatusEmoji() -> String {
        let rawValue: String = UserDefaults.standard.string(forKey: Self.statusEmojiDefaultsKey) ?? Self.defaultStatusEmoji
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Self.defaultStatusEmoji : trimmed
    }

    // MARK: - Launch Reconnection

    func reconnectOnLaunchIfConfigured(completion: ((Bool) -> Void)? = nil) {
        guard isEnabled,
              let token,
              !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            completion?(false)
            return
        }

        logger.info("Validating configured Slack connection on launch. token=\(maskedToken(token))")
        isConnected = false
        testConnection(completion: completion)
    }

    /// slack-presence-sync 6.3: releasing a Slack DND snooze is left to its
    /// NATURAL expiration. Calling `dnd.endSnooze` as a release path is
    /// prohibited (it would also kill a snooze the user set manually).
    func disableSlackDND() {
        logger.info("disableSlackDND: letting Slack snooze expire naturally (endSnooze forbidden as release)")
        lastActionMessage = "Slack notifications resume when the snooze expires"
    }

    func setSlackFocusStatus(text: String = "In focus", emoji: String = "🎯", expirationTimestamp: Int? = nil) {
        let maskedToken = maskedToken(token)
        logger.info(
            "setSlackFocusStatus called. isEnabled=\(self.isEnabled), " +
                "token=\(maskedToken), workspaces=\(self.engines.count), text=\(text), " +
                "emoji=\(emoji), workspaceEmojisLoaded=\(self.workspaceEmojiCodes.count)"
        )
        guard isEnabled else {
            logger.info("Skipping setSlackFocusStatus because Slack integration is disabled")
            return
        }
        guard !engines.isEmpty else {
            logger.error("Skipping setSlackFocusStatus because no Slack token is configured")
            connectionError = "No Slack token configured"
            isConnected = false
            return
        }

        var profile: [String: String] = [
            "status_text": text,
            "status_emoji": emoji
        ]
        if let expirationTimestamp {
            profile["status_expiration"] = "\(expirationTimestamp)"
        }

        let url = SlackService.profileSetURL
        fanOut(
            engines: engines,
            operation: { engine, done in
                guard let token = engine.token, !token.isEmpty,
                      let request = SlackStatusService.makeSlackRequest(
                          url: url,
                          token: token,
                          formFields: ["profile": SlackStatusService.encodedJSONString(for: profile)]
                      ) else {
                    done(.failure(.unknown(statusCode: -1, slackError: "request_build_failed")))
                    return
                }
                engine.client.perform(request) { data, response, error in
                    if let error {
                        done(.failure(SlackError.network(underlying: error)))
                        return
                    }
                    let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
                    guard let data,
                          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                        done(.failure(.decoding))
                        return
                    }
                    let responseOK: Bool = json["ok"] as? Bool ?? false
                    if responseOK && (200...299).contains(statusCode) {
                        done(.success(()))
                    } else {
                        let errorMsg: String = json["error"] as? String ?? "Unknown error"
                        done(.failure(.unknown(statusCode: statusCode, slackError: errorMsg)))
                    }
                }
            },
            diagnosticCode: .statusFailed
        ) { [weak self] outcomes in
            guard let self else { return }
            let primaryOutcome = outcomes.first { $0.engine.metadata.isPrimary } ?? outcomes.first
            if outcomes.contains(where: \.isSuccess) {
                self.isConnected = true
                self.connectionError = nil
                if primaryOutcome?.isSuccess == true {
                    self.lastStatusText = text
                }
                self.lastActionMessage = "Slack focus status updated"
            } else {
                let message = outcomes.first(where: { !$0.isSuccess })?.result.failureMessage ?? "Slack status request failed"
                self.connectionError = message
                self.lastActionMessage = "Slack status request failed"
                self.isConnected = false
                self.logger.error("Slack setSlackFocusStatus failed. userMessage=\(message)")
            }
        }
    }

    func setStatus(
        text: String,
        expirationTimestamp: Int,
        taskEmoji: String? = nil,
        fallbackEmoji: String? = nil
    ) {
        setStatus(
            text: text,
            expirationTimestamp: expirationTimestamp,
            taskEmoji: taskEmoji,
            fallbackEmoji: fallbackEmoji,
            completion: nil
        )
    }

    /// round-4: the write is QUEUED on the serialized status pipeline. The
    /// desired write recorded here is the newest one — a queued apply op
    /// reads it at execution, so a newer presence's write always replaces an
    /// older queued one and a rest (nil desired) kills it. The completion
    /// fires when the op settles.
    func setStatus(
        text: String,
        expirationTimestamp: Int,
        taskEmoji: String? = nil,
        fallbackEmoji: String? = nil,
        completion: ((Result<Void, Error>) -> Void)?
    ) {
        let maskedToken = maskedToken(token)
        logger.info("setStatus called. isEnabled=\(self.isEnabled), token=\(maskedToken), workspaces=\(self.engines.count), text=\(text), taskEmoji=\(taskEmoji ?? "nil"), fallbackEmoji=\(fallbackEmoji ?? "nil"), expirationTimestamp=\(expirationTimestamp)")
        guard isEnabled else {
            logger.info("Skipping setStatus because Slack integration is disabled")
            completion?(.failure(SlackRequestError(message: "Slack integration is disabled")))
            return
        }
        guard !engines.isEmpty else {
            logger.error("Skipping setStatus because no Slack token is configured")
            connectionError = "No Slack token configured"
            isConnected = false
            completion?(.failure(SlackRequestError(message: "No Slack token configured")))
            return
        }
        let statusEmoji = normalizedStatusEmoji(in: text, taskEmoji: taskEmoji, fallbackEmoji: fallbackEmoji)
        // slack-presence-sync 6.5: Slack caps status_text at 100 chars.
        let effectiveText = Self.truncatedStatusText(text)
        // 6.5: backup expiration so the status never outlives the call even if
        // Focally dies: any past timestamp becomes now + margin.
        let nowEpoch = Int(now().timeIntervalSince1970)
        let effectiveExpiration = expirationTimestamp > nowEpoch
            ? expirationTimestamp
            : nowEpoch + Self.backupExpirationMarginSeconds

        // 6.1: remember what Focally set — restore only ever runs while this
        // exact status is still live on the profile (per workspace).
        let snapshot = SlackStatusSnapshot(
            statusText: effectiveText,
            statusEmoji: statusEmoji,
            statusExpiration: effectiveExpiration
        )
        // round-5 P1-1: replacing a pending desired write fires ITS completion
        // exactly once with the discard result — an awaiter (runSlackTest et
        // al.) must never hang on a superseded write, and identity (not
        // content) decides whose request the queued op consumes.
        retireDesiredStatusWrite()
        nextDesiredStatusWriteID += 1
        desiredStatusWrite = DesiredStatusWrite(
            id: nextDesiredStatusWriteID,
            streak: statusStreak,
            profile: [
                "status_text": effectiveText,
                "status_emoji": statusEmoji,
                "status_expiration": "\(effectiveExpiration)"
            ],
            statusEmoji: statusEmoji,
            snapshot: snapshot,
            completion: completion
        )
        streakWriteRequested = statusStreak
        enqueueStatusPipeline(.apply)
    }

    func clearStatus() {
        // round-4: a clear means "no desired status" — a queued apply op
        // finds nothing to write at its dequeue validation.
        retireDesiredStatusWrite()
        enqueueStatusPipeline(.clear(targets: nil))
    }

    /// call-reliability 4.4: `clearStatus` retries with a short backoff (≥2
    /// attempts) on network/rate-limit failure before giving up — solo sobre
    /// los workspaces que fallaron (aislamiento).
    static let clearStatusMaxAttempts = 2
    static let clearStatusRetryDelaySeconds: TimeInterval = 2
    /// 4.4: injectable backoff sleep between clearStatus retries (tests zero it).
    private let clearStatusRetryDelay: (TimeInterval) async -> Void

    /// slack-clear-fallback observability: mirror of every emitted
    /// call-presence event code without OSLog (test seam — same shape as the
    /// coordinator's sink). nil in production.
    var callPresenceEventSink: ((CallPresenceEvent) -> Void)?

    /// In-app diagnostics: every event from this emitter (the end-of-call
    /// clear codes) is also recorded for the Calls settings history. nil in
    /// production → resolved to `.shared` on main at emit time; tests inject
    /// their own store. (Optional so the nonisolated init needs no
    /// MainActor-isolated default argument.)
    private let diagnostics: CallPresenceDiagnostics?

    /// slack-clear-fallback: emits a diagnostic code into the CallDetection
    /// os_log stream (unredacted static literals) + the in-app diagnostics
    /// store + the test sink. os_log is thread-safe; the store and the sink
    /// hop to main so test assertions are deterministic (store first, then
    /// sink — same per-event order as the coordinator's emit).
    private func emitCallPresenceEvent(_ event: CallPresenceEvent) {
        Logger.callDetection.callPresenceEvent(event)
        let sink = callPresenceEventSink
        let injectedDiagnostics = diagnostics
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                (injectedDiagnostics ?? CallPresenceDiagnostics.shared).record(event)
            }
            sink?(event)
        }
    }

    /// round-4: the clear op of the serialized pipeline (attempt 1 semantics
    /// unchanged: the requested event fires before any guard so end-of-call
    /// never logs zero Slack lines). Retries only the failed workspaces with
    /// the injectable backoff; before EVERY send (R3) the write ownership is
    /// revalidated — a write confirmed since this clear started owns the
    /// profile now and must survive the retry. The queue makes that window
    /// unreachable in practice; the check stays as the guard for anything
    /// that ever bypasses the pipeline.
    private func runClearOp(
        streak: Int,
        attempt: Int,
        targets: [WorkspaceEngine]?,
        expectedOwnerStreak: Int?
    ) {
        logger.info("clearStatus op. isEnabled=\(self.isEnabled), attempt=\(attempt)")
        if attempt == 1 {
            emitCallPresenceEvent(.slackClearRequested)
        }
        guard isEnabled else {
            logger.info("Skipping clearStatus because Slack integration is disabled")
            statusPipelineItemDidFinish()
            return
        }
        let active = targets ?? engines
        guard !active.isEmpty else {
            logger.error("Skipping clearStatus because no Slack token is configured")
            statusPipelineItemDidFinish()
            return
        }
        // round-4 R3: revalidate ownership before each send.
        guard writeOwnerStreak == expectedOwnerStreak else {
            logger.info("Slack clearStatus discarded: a newer Focally write owns the profile; keeping it")
            statusPipelineItemDidFinish()
            return
        }

        let profile: [String: String] = [
            "status_text": "",
            "status_emoji": ""
        ]
        let isLastAttempt = attempt >= Self.clearStatusMaxAttempts
        fanOut(
            engines: active,
            operation: { engine, done in
                engine.statusService.setProfile(profile: profile, token: engine.token ?? "") { result in
                    done(result)
                }
            },
            diagnosticCode: .clearFailed,
            // los fallos de intentos intermedios se reintentan; el evento
            // diagnóstico por workspace se emite solo al agotar intentos.
            emitDiagnostics: isLastAttempt
        ) { [weak self] outcomes in
            guard let self else { return }
            let failures = outcomes.filter { !$0.isSuccess }
            let primaryOutcome = outcomes.first { $0.engine.metadata.isPrimary } ?? outcomes.first
            if failures.isEmpty {
                self.lastStatusText = nil
                // 6.1: an empty profile is still a status Focally owns —
                // restore is allowed from here.
                let clearedSnapshot = SlackStatusSnapshot(statusText: "", statusEmoji: "", statusExpiration: nil)
                for outcome in outcomes {
                    self.focallySetStatusByWorkspace[outcome.engine.metadata.id] = clearedSnapshot
                    // round-5 P1-3: per-workspace ownership on every
                    // confirmed write (clears included).
                    self.writeOwnerStreakByWorkspace[outcome.engine.metadata.id] = streak
                }
                if primaryOutcome?.isSuccess == true {
                    self.focallySetStatus = clearedSnapshot
                }
                self.writeOwnerStreak = streak
                self.logger.info("Slack status cleared")
            } else if !isLastAttempt {
                let failedEngines = failures.map { $0.engine }
                Task { [weak self] in
                    await self?.clearStatusRetryDelay(Self.clearStatusRetryDelaySeconds)
                    self?.runClearOp(
                        streak: streak,
                        attempt: attempt + 1,
                        targets: failedEngines,
                        expectedOwnerStreak: expectedOwnerStreak
                    )
                }
                return // the retry still holds the pipeline slot
            } else {
                // slack-clear-fallback: all attempts failed — the call status
                // may still be pinned on that workspace's profile.
                let clearedSnapshot = SlackStatusSnapshot(statusText: "", statusEmoji: "", statusExpiration: nil)
                for outcome in outcomes where outcome.isSuccess {
                    self.focallySetStatusByWorkspace[outcome.engine.metadata.id] = clearedSnapshot
                    // round-5 P1-3: per-workspace ownership on every
                    // confirmed write (clears included).
                    self.writeOwnerStreakByWorkspace[outcome.engine.metadata.id] = streak
                }
                if primaryOutcome?.isSuccess == true {
                    self.focallySetStatus = clearedSnapshot
                    self.lastStatusText = nil
                }
                self.emitCallPresenceEvent(.slackClearFailed)
            }
            self.statusPipelineItemDidFinish()
        }
    }

    // MARK: slack-presence-sync 6.1 — save & restore the user's status

    struct SlackStatusSnapshot: Equatable {
        let statusText: String
        let statusEmoji: String
        let statusExpiration: Int?
    }

    /// Slack API cap on `status_text` (slack-presence-sync 6.5).
    static let statusTextLimit = 100
    /// Backup expiration margin when the estimated end is already past (6.5).
    static let backupExpirationMarginSeconds = 300

    static func truncatedStatusText(_ text: String, limit: Int = statusTextLimit) -> String {
        String(text.prefix(limit))
    }

    /// 6.5: only user tokens (xoxp-) may write profiles. Logged as a warning —
    /// Slack itself rejects workspace/bot tokens with a user-facing error.
    static func isValidUserToken(_ token: String) -> Bool {
        token.hasPrefix("xoxp-")
    }

    /// The status currently saved for restore (the user's own status at call
    /// start) — scoped al workspace primario (multi-workspace-slack).
    private(set) var savedStatusSnapshot: SlackStatusSnapshot?
    /// The status Focally itself last set ("" / "" once cleared). Restore only
    /// runs while the live profile still matches this — a manual mid-call
    /// change by the user is never overwritten. Scoped al primario; el estado
    /// completo vive en `savedSnapshotsByWorkspace`/`focallySetStatusByWorkspace`.
    private(set) var focallySetStatus: SlackStatusSnapshot?
    /// Snapshots por workspace (multi-workspace-slack): la clave es el id.
    /// A failed fetch stores NOTHING for that workspace (nil subscript
    /// assignment removes the key) — restore then falls back to clearing.
    private var savedSnapshotsByWorkspace: [String: SlackStatusSnapshot] = [:]
    private var focallySetStatusByWorkspace: [String: SlackStatusSnapshot] = [:]

    // MARK: round-4 — the serialized status pipeline (single queue)

    /// A streak is the whole run of consecutive non-idle winning presences
    /// (round-2 R1). The coordinator opens one at every idle→presence
    /// boundary via `beginStatusStreak()`.
    ///
    /// EVERY Slack status mutation — capture, write, restore, clear — is a
    /// queued item on ONE serialized pipeline; each item carries the streak
    /// it was enqueued for and is VALIDATED AT DEQUEUE, so an op from a
    /// superseded streak is discarded BEFORE it can execute. Restore and
    /// clear are queued too. This closes the interleaving windows of rounds
    /// 1-4 by construction: no profile mutation runs while another status op
    /// is in flight, and a write's reference and ownership are recorded
    /// ATOMICALLY when the write confirms — a FAILED write never takes
    /// ownership (round-4 R3), so a pending restore of the older state is
    /// never discarded by a write that did not land.
    private var statusStreak = 0
    /// The streak of the last CONFIRMED profile write (SET, restore or
    /// clear). A queued restore still runs for its own streak while its
    /// write owns the profile — a late-landing write of a dead streak is
    /// repaired BEFORE the next streak's capture can see it (round-4 R2b).
    private var writeOwnerStreak: Int?
    /// round-5 P1-3: per-workspace write ownership — the streak of the last
    /// CONFIRMED write (SET, restore or clear) on THAT workspace. Rest-time
    /// repair clears only touch workspaces where the streak actually landed
    /// a write; a workspace whose capture AND write failed still holds the
    /// USER's status and is left alone (a global owner would clear it).
    private var writeOwnerStreakByWorkspace: [String: Int] = [:]
    /// The streak whose sync is paused (a manual change was detected
    /// mid-streak, 6.2); cleared at every streak start — sync resumes on the
    /// next transition. A paused streak's ops discard themselves.
    private var pausedStreak: Int?
    /// The streak whose snapshots `savedSnapshotsByWorkspace` holds; a new
    /// streak's first write re-captures.
    private var savedSnapshotsStreak: Int?
    /// The streak that last requested a status write, at ENQUEUE time — the
    /// queue-level replacement of `didOverrideStatusForPresence`: a streak
    /// that ends with a request pending but nothing landed overwrote
    /// nothing, so rest must leave the user's status untouched (round-1
    /// finding 1).
    private var streakWriteRequested: Int?
    /// The newest desired status write. The coordinator replaces it on every
    /// apply; the queue consumes it when the SET actually goes out.
    /// Replacement IS the old "queued write cancellation" (round-3 R1b): a
    /// queued apply op reads this at execution, so the newest write always
    /// wins and a rest (nil desired) kills the write.
    private struct DesiredStatusWrite {
        /// round-5 P1-1: identity of THIS registration. Completions are keyed
        /// by it, never by content equality — two identical setStatus calls
        /// are two different awaiters, and one must never consume the other's
        /// request.
        let id: UInt
        let streak: Int
        let profile: [String: String]
        let statusEmoji: String
        let snapshot: SlackStatusSnapshot
        let completion: ((Result<Void, Error>) -> Void)?
    }
    private var desiredStatusWrite: DesiredStatusWrite?
    private var nextDesiredStatusWriteID: UInt = 0

    private enum StatusPipelineWork {
        /// Fetch and remember the user's status before Focally overwrites it
        /// (6.1 save).
        case capture(((SlackStatusSnapshot?) -> Void)?)
        /// Write the desired status — capture-first when the streak has no
        /// snapshot yet (the SET never races the fetch), confirmation-first
        /// when one of our writes is already live (6.2 manual-change check).
        case apply
        /// The streak's rest: conditional restore of the streak-start
        /// snapshot — "there is an original snapshot AND Slack does not show
        /// it" (round-4 R1b) — with clear fallbacks (slack-clear-fallback)
        /// and the manual-change pause.
        case restore(((SlackStatusRestoreOutcome) -> Void)?)
        /// Clear the status (idle janitor, calendar-off, restore fallback).
        /// `targets` scopes a fallback clear to the failed workspaces.
        case clear(targets: [WorkspaceEngine]?)
    }
    private var statusPipeline: [(streak: Int, work: StatusPipelineWork)] = []
    private var statusPipelineRunning = false

    /// round-4: opens a new streak (idle→presence boundary). Everything the
    /// old streak queued is discarded at its own dequeue validation; the
    /// pause dies with it (6.2).
    func beginStatusStreak() {
        statusStreak += 1
        pausedStreak = nil
        retireDesiredStatusWrite()
    }

    /// round-5 P1-4: invalidates the pending desired write WITHOUT queueing
    /// anything — called by the coordinator at a winner change, because the
    /// new winner may never call setStatus (e.g. a call with
    /// callStatusEnabled=false) and the outgoing winner's write must not land
    /// after it lost the winner slot.
    func retirePendingStatusWrite() {
        retireDesiredStatusWrite()
    }

    private func enqueueStatusPipeline(_ work: StatusPipelineWork, streak: Int? = nil, front: Bool = false) {
        let streak = streak ?? statusStreak
        if case .apply = work {
            // Coalesce: the newest desired write replaces a still-queued one.
            statusPipeline.removeAll { item in
                if case .apply = item.work { return true }
                return false
            }
        }
        if front {
            // A restore's fallback clear jumps the queue: it completes the
            // rest (wiping the streak's own pin) and must land BEFORE any
            // write queued by whatever comes after the rest (round-4 R3 —
            // the retry may never wipe a newer, still-queued write).
            statusPipeline.insert((streak, work), at: 0)
        } else {
            statusPipeline.append((streak, work))
        }
        pumpStatusPipeline()
    }

    /// Dequeues the next item, VALIDATING it first: an item whose streak is
    /// no longer the current one is discarded without executing (round-4).
    /// The restore is the exception — it also runs for a superseded streak
    /// while its write still owns the profile (the repair path).
    private func pumpStatusPipeline() {
        guard !statusPipelineRunning else { return }
        while let item = statusPipeline.first, !statusPipelineItemIsValid(item) {
            statusPipeline.removeFirst()
            discardStatusPipelineItem(item)
        }
        guard let item = statusPipeline.first else { return }
        statusPipeline.removeFirst()
        statusPipelineRunning = true
        switch item.work {
        case .capture(let completion):
            runCaptureOp(streak: item.streak, completion: completion)
        case .apply:
            runApplyOp(streak: item.streak)
        case .restore(let completion):
            runRestoreOp(streak: item.streak, completion: completion)
        case .clear(let targets):
            runClearOp(
                streak: item.streak,
                attempt: 1,
                targets: targets,
                expectedOwnerStreak: writeOwnerStreak
            )
        }
    }

    private func statusPipelineItemIsValid(_ item: (streak: Int, work: StatusPipelineWork)) -> Bool {
        switch item.work {
        case .capture, .apply:
            return item.streak == statusStreak
        case .clear:
            // round-5 P1-2: a repair/fallback clear also runs while its streak
            // is still the last CONFIRMED owner of the profile — a newer
            // streak must not discard the repair that wipes the old write
            // BEFORE the new streak's capture can save it as the user's
            // "original". runClearOp revalidates ownership before every send,
            // so a newer confirmed write still wins.
            return item.streak == statusStreak || writeOwnerStreak == item.streak
        case .restore:
            // Runs for the resting streak (no newer one began) OR while its
            // own write still owns the profile (the late-write repair).
            return statusStreak == item.streak || writeOwnerStreak == item.streak
        }
    }

    private func discardStatusPipelineItem(_ item: (streak: Int, work: StatusPipelineWork)) {
        logger.info("Discarding stale Slack status op (streak \(item.streak), current \(statusStreak))")
        switch item.work {
        case .capture(let completion):
            completion?(nil)
        case .apply:
            // round-5 P1-1: the desired write's completion is fired exactly
            // once by whoever invalidated it (replace/rest/streak/clear retire
            // or the op's own settle) — never here, never twice.
            break
        case .restore(let completion):
            completion?(.keptManualStatus)
        case .clear:
            break
        }
    }

    /// Called when an op fully settles; the retry-inside-an-op paths keep the
    /// slot and return without finishing.
    private func statusPipelineItemDidFinish() {
        statusPipelineRunning = false
        pumpStatusPipeline()
    }

    // MARK: pipeline ops — capture

    /// 6.1: fetch and remember the current status before Focally overwrites
    /// it — de TODOS los workspaces (fan-out).
    /// fix-presence-slack-state-loss: no `= nil` default — a silent empty
    /// capture is exactly how the pre-fetch never ran.
    /// round-5 P3 (documented, deliberately NOT consolidated): this capture op
    /// and the inline capture in `runApplyOp`'s capture-first branch duplicate
    /// ~8 lines of fetch-and-store. Consolidating them would mean re-entering
    /// the pipeline from inside a running op (the capture op finishes the
    /// slot; the apply op already holds it) — a control-flow change, not a
    /// trivial extraction. Production captures inline in `runApplyOp`; this
    /// path serves the explicit API (tests, direct callers).
    func saveCurrentStatus(completion: ((SlackStatusSnapshot?) -> Void)?) {
        enqueueStatusPipeline(.capture(completion))
    }

    private func runCaptureOp(streak: Int, completion: ((SlackStatusSnapshot?) -> Void)?) {
        fetchCurrentProfiles { [weak self] fetched in
            guard let self else {
                completion?(nil)
                return
            }
            for (engine, snapshot) in fetched {
                self.savedSnapshotsByWorkspace[engine.metadata.id] = snapshot
                // slack-clear-fallback: a nil snapshot must never be silent
                // again — restore at presence end would otherwise abort with
                // nothing to restore to (this is the v0.14.6 root cause).
                if snapshot == nil {
                    self.logger.error("Slack status save failed for workspace \(engine.metadata.name): no snapshot captured (fetch error, disabled, or no token) — restore at presence end will fall back to clearing")
                }
            }
            let primaryId = self.primaryEngine?.metadata.id
            self.savedSnapshotsStreak = streak
            self.savedStatusSnapshot = fetched.first { $0.0.metadata.id == primaryId }?.1
            self.statusPipelineItemDidFinish()
            completion?(self.savedStatusSnapshot)
        }
    }

    // MARK: pipeline ops — apply (the desired write)

    private func runApplyOp(streak: Int) {
        guard let desired = desiredStatusWrite, desired.streak == streak else {
            // The streak rested (nil desired) or a newer desired exists with
            // its own queued op — nothing for this item to do.
            statusPipelineItemDidFinish()
            return
        }
        guard pausedStreak != streak else {
            failPendingApply(desired, message: "Slack status sync paused")
            statusPipelineItemDidFinish()
            return
        }
        if streak > 0, savedSnapshotsStreak != streak {
            // 6.1 capture-first: the SET must never race the fetch that saves
            // the user's original status. Only coordinator streaks capture
            // (streak 0 = the legacy direct API — no streak will ever rest
            // to restore it, so it keeps the old SET-direct behavior).
            fetchCurrentProfiles { [weak self] fetched in
                guard let self else { return }
                for (engine, snapshot) in fetched {
                    self.savedSnapshotsByWorkspace[engine.metadata.id] = snapshot
                }
                self.savedSnapshotsStreak = streak
                self.continueApplyOp(streak: streak, desired: desired)
            }
        } else {
            continueApplyOp(streak: streak, desired: desired)
        }
    }

    /// The apply op after its (possible) capture: mid-op revalidation — the
    /// streak must still be current and the desired write must still be THE
    /// desired one (a rest retires it, a newer apply replaces it and runs
    /// its own op; round-3 R1b generalized).
    private func continueApplyOp(streak: Int, desired: DesiredStatusWrite) {
        guard statusStreak == streak, desiredMatchesQueued(desired) else {
            statusPipelineItemDidFinish()
            return
        }
        guard writeOwnerStreak == streak else {
            // No confirmed write of THIS streak is live (a previous streak's
            // or the janitor clear's reference is not ours to confirm
            // against) — the first write of the streak goes straight out;
            // its capture already ran ahead of it in the queue.
            issueApplySet(streak: streak, desired: desired, targets: engines)
            return
        }
        // 6.2 confirmation-first: one of our writes is live — overwrite only
        // while the profile still shows it. Per workspace: a REAL mismatch
        // (a reference exists and the live profile differs) is a manual
        // change — pause, never overwrite, nowhere. A FAILED fetch is NOT
        // evidence of anything (round-2 R2): that workspace is deferred to
        // the next re-apply while the others still write (multi-workspace
        // isolation — a 429 on one token never blocks the rest). A workspace
        // with no reference (our write never landed there) is free to write.
        fetchCurrentProfiles { [weak self] fetched in
            guard let self else { return }
            var verified: [WorkspaceEngine] = []
            for (engine, current) in fetched {
                guard let reference = self.focallySetStatusByWorkspace[engine.metadata.id] else {
                    verified.append(engine)
                    continue
                }
                guard let current else { continue } // unverified — deferred
                if current != reference {
                    self.pausedStreak = streak
                    self.logger.info("Slack status sync paused for this presence: the user set a manual status; sync resumes on the next transition.")
                    self.failPendingApply(desired, message: "Slack status changed manually")
                    self.statusPipelineItemDidFinish()
                    return
                }
                verified.append(engine)
            }
            guard !verified.isEmpty else {
                // Every workspace's confirmation failed — the write is
                // deferred, not failed (round-2 R2: the next re-apply
                // retries the confirmation).
                self.logger.info("Slack status confirmation fetch failed; the next re-apply will retry it")
                self.failPendingApply(desired, message: "Slack status confirmation unverified")
                self.statusPipelineItemDidFinish()
                return
            }
            self.issueApplySet(streak: streak, desired: desired, targets: verified)
        }
    }

    /// round-5 P1-1: identity, not content — two identical writes are two
    /// different registrations; only the registration whose id still occupies
    /// the slot owns the pending request.
    private func desiredMatchesQueued(_ desired: DesiredStatusWrite) -> Bool {
        desiredStatusWrite?.id == desired.id
    }

    /// Fires the pending apply completion when THIS op's desired is still the
    /// queued one (a replaced desired already fired at its replacement —
    /// round-5 P1-1) and clears the slot.
    private func failPendingApply(_ desired: DesiredStatusWrite, message: String) {
        guard desiredMatchesQueued(desired) else { return }
        desiredStatusWrite = nil
        desired.completion?(.failure(SlackRequestError(message: message)))
    }

    /// A superseding event (rest, clear, new streak) retires the pending
    /// desired write: its completion fires (an awaiter must never hang) and
    /// the queued apply op finds nothing to write at its own validation.
    private func retireDesiredStatusWrite() {
        if let desired = desiredStatusWrite {
            desiredStatusWrite = nil
            desired.completion?(.failure(SlackRequestError(message: "Slack status write superseded")))
        }
    }

    private func issueApplySet(streak: Int, desired: DesiredStatusWrite, targets: [WorkspaceEngine]) {
        guard desiredMatchesQueued(desired) else {
            statusPipelineItemDidFinish()
            return
        }
        // Consume at issue: the queued re-apply op behind this one finds
        // nothing stale to rewrite (round-2 R2 — the write is real only once
        // its SET settles, and a fresh re-apply re-registers the desired).
        desiredStatusWrite = nil
        emojiUsageRecorder(desired.statusEmoji)
        fanOut(
            engines: targets,
            operation: { engine, done in
                engine.statusService.setProfile(profile: desired.profile, token: engine.token ?? "") { result in
                    done(result)
                }
            },
            diagnosticCode: .statusFailed
        ) { [weak self] outcomes in
            guard let self else { return }
            let primaryOutcome = outcomes.first { $0.engine.metadata.isPrimary } ?? outcomes.first
            if outcomes.contains(where: \.isSuccess) {
                self.isConnected = true
                self.connectionError = nil
                for outcome in outcomes where outcome.isSuccess {
                    self.focallySetStatusByWorkspace[outcome.engine.metadata.id] = desired.snapshot
                    // round-5 P1-3: per-workspace ownership — only the
                    // workspaces where the write CONFIRMED own it; a failed
                    // workspace keeps the user's status (and no rest clear).
                    self.writeOwnerStreakByWorkspace[outcome.engine.metadata.id] = streak
                }
                if primaryOutcome?.isSuccess == true {
                    self.lastStatusText = desired.snapshot.statusText
                    self.focallySetStatus = desired.snapshot
                }
                self.writeOwnerStreak = streak
                self.logger.info("Slack status set successfully: \(desired.statusEmoji) \(desired.snapshot.statusText)")
                desired.completion?(.success(()))
            } else {
                // round-4 R3: a FAILED write never takes ownership and never
                // becomes the restore reference — the pending restore of the
                // older state must not be discarded by a write that did not
                // land.
                let message = outcomes.first(where: { !$0.isSuccess })?.result.failureMessage ?? "No Slack token configured"
                self.connectionError = message
                self.isConnected = false
                self.logger.error("Slack setStatus failed. userMessage=\(message)")
                desired.completion?(.failure(SlackRequestError(message: message)))
            }
            self.statusPipelineItemDidFinish()
        }
    }

    /// slack-clear-fallback: backoff before the single profile-fetch retry in
    /// the restore op (tests zero it via clearStatusRetryDelay).
    static let restoreFetchRetryDelaySeconds: TimeInterval = 2

    /// 6.1 / round-4: the streak's REST, enqueued by the coordinator (or
    /// called directly). The whole decision lives HERE — never in coordinator
    /// flags: a paused streak writes nothing (6.2); with the streak's
    /// snapshot the restore runs "there is an original snapshot AND Slack
    /// does not show it" (round-4 R1b — works for manual focus's direct SET
    /// too, because it registers in the same queue); every failure path
    /// EXCEPT a genuine manual mismatch falls back to a queued clear
    /// (slack-clear-fallback) — a pinned "In a call" status is the worse
    /// failure. `restored` and `clearedAsFallback` both mean "Focally's
    /// status is no longer expected on the profile".
    func restoreSavedStatus(completion: ((SlackStatusRestoreOutcome) -> Void)? = nil) {
        // round-4: rest invalidates the streak's queued write — the apply op
        // behind this item finds nothing to write at its own dequeue
        // validation.
        retireDesiredStatusWrite()
        enqueueStatusPipeline(.restore(completion))
    }

    private func runRestoreOp(streak: Int, completion: ((SlackStatusRestoreOutcome) -> Void)?) {
        guard pausedStreak != streak else {
            // 6.2: the user set a manual status mid-streak — it stays
            // untouched. NO profile write at all on any workspace.
            logger.info("Slack status left untouched at presence end: the user set a manual status mid-presence")
            completion?(.keptManualStatus)
            statusPipelineItemDidFinish()
            return
        }
        let active = engines
        guard savedSnapshotsStreak == streak, !savedSnapshotsByWorkspace.isEmpty, !active.isEmpty else {
            if writeOwnerStreak == streak {
                // (a) The save failed but the streak WROTE — the live profile
                // holds Focally's status; restoring is impossible, so
                // clearing it is the correct action (v0.14.6 root cause).
                // round-5 P1-3: clear exactly the workspaces with a CONFIRMED
                // write of this streak — the others still hold the user's
                // status and are not ours to wipe.
                let confirmed = active.filter { writeOwnerStreakByWorkspace[$0.metadata.id] == streak }
                if confirmed.isEmpty {
                    completion?(.unavailable)
                } else {
                    logger.warning("Slack status restore: no saved snapshot (save at presence start failed); falling back to clearStatus")
                    enqueueStatusPipeline(.clear(targets: confirmed), streak: streak, front: true)
                    completion?(.clearedAsFallback)
                }
            } else if streakWriteRequested == streak {
                // (b) A write was requested but nothing landed (the streak
                // ended while its capture/write was still queued — those ops
                // are discarded at their own dequeue validation) — the live
                // profile still holds the USER's status, which neither
                // restore nor clear may touch (round-1 finding 1).
                logger.info("Slack status left untouched at presence end: the presence ended before Focally's first write")
                completion?(.unavailable)
            } else {
                // (c) Plain idle: nothing this streak touched Slack — the
                // janitor clear (a status pinned by a dead run is the worse
                // failure).
                enqueueStatusPipeline(.clear(targets: nil), streak: streak, front: true)
                completion?(.clearedAsFallback)
            }
            statusPipelineItemDidFinish()
            return
        }
        guard writeOwnerStreak == streak else {
            // The streak captured but never confirmed a write — nothing of
            // OURS is on the profile, so there is nothing to restore (and
            // nothing to fetch: round-2 R1a without the extra GET).
            completion?(.keptManualStatus)
            statusPipelineItemDidFinish()
            return
        }
        let lock = NSLock()
        var outcomes: [SlackStatusRestoreOutcome] = []
        let group = DispatchGroup()
        for engine in active {
            group.enter()
            restoreWorkspace(engine, streak: streak) { outcome in
                lock.lock()
                outcomes.append(outcome)
                lock.unlock()
                group.leave()
            }
        }
        group.notify(queue: .main) { [weak self] in
            guard let self else {
                completion?(.unavailable)
                return
            }
            let aggregate = Self.aggregateRestoreOutcome(outcomes)
            self.logger.info("Slack status restore finished for \(outcomes.count) workspace(s): \(aggregate)")
            completion?(aggregate)
            self.statusPipelineItemDidFinish()
        }
    }

    /// Agregación multi-workspace: prioridad mismatch manual > todos
    /// restaurados > todos indisponibles > fallback a clear.
    static func aggregateRestoreOutcome(_ outcomes: [SlackStatusRestoreOutcome]) -> SlackStatusRestoreOutcome {
        if outcomes.contains(.keptManualStatus) {
            return .keptManualStatus
        }
        if outcomes.allSatisfy({ $0 == .restored }) {
            return .restored
        }
        if outcomes.allSatisfy({ $0 == .unavailable }) {
            return .unavailable
        }
        return .clearedAsFallback
    }

    /// Restore de UN workspace — espejo de la lógica single-workspace
    /// (fetch con retry único, mismatch manual se respeta, fallo de
    /// escritura cae a clear).
    /// round-4: the reference is captured at the START of this restore and
    /// the serialized pipeline guarantees no other Focally write can land
    /// between the fetch and the SET — the round-2/3 R2/R3 identity tokens
    /// are gone because the interleavings they guarded against cannot
    /// happen: a mismatch against the reference IS the manual-change test,
    /// and a failed write never owns the profile.
    private func restoreWorkspace(
        _ engine: WorkspaceEngine,
        streak: Int,
        retriedFetch: Bool = false,
        completion: @escaping (SlackStatusRestoreOutcome) -> Void
    ) {
        guard let saved = savedSnapshotsByWorkspace[engine.metadata.id] else {
            if writeOwnerStreakByWorkspace[engine.metadata.id] == streak {
                // The streak's write landed here without a snapshot (the
                // capture failed) — the pinned status is ours to clear.
                logger.warning("Slack status restore: no saved snapshot for workspace \(engine.metadata.name); falling back to clearStatus")
                enqueueStatusPipeline(.clear(targets: [engine]), streak: streak, front: true)
                completion(.clearedAsFallback)
            } else {
                // round-5 P1-3: no snapshot AND no confirmed write of this
                // streak on that workspace — the profile there still holds
                // the USER's status; a rest clear must not wipe it.
                logger.info("Slack status restore left untouched (workspace \(engine.metadata.name)): no snapshot and no confirmed Focally write there")
                completion(.unavailable)
            }
            return
        }
        let expectedReference = focallySetStatusByWorkspace[engine.metadata.id]
        fetchCurrentProfile(engine: engine) { [weak self] current in
            DispatchQueue.main.async {
                guard let self else { completion(.unavailable); return }
                self.finishRestoreWorkspace(
                    engine,
                    streak: streak,
                    saved: saved,
                    expectedReference: expectedReference,
                    current: current,
                    retriedFetch: retriedFetch,
                    completion: completion
                )
            }
        }
    }

    /// slack-clear-fallback: shared tail of the workspace restore after the
    /// (possibly retried) profile fetch. `current == nil` means the fetch
    /// failed — it is NOT a manual mismatch (a mismatch needs a real value).
    private func finishRestoreWorkspace(
        _ engine: WorkspaceEngine,
        streak: Int,
        saved: SlackStatusSnapshot,
        expectedReference: SlackStatusSnapshot?,
        current: SlackStatusSnapshot?,
        retriedFetch: Bool,
        completion: @escaping (SlackStatusRestoreOutcome) -> Void
    ) {
        if current == nil, !retriedFetch {
            logger.error("Slack status restore: current profile fetch failed (workspace \(engine.metadata.name)); retrying once after \(Int(Self.restoreFetchRetryDelaySeconds))s")
            Task { [weak self] in
                await self?.clearStatusRetryDelay(Self.restoreFetchRetryDelaySeconds)
                self?.fetchCurrentProfile(engine: engine) { [weak self] current in
                    DispatchQueue.main.async {
                        guard let self else { completion(.unavailable); return }
                        self.finishRestoreWorkspace(
                            engine,
                            streak: streak,
                            saved: saved,
                            expectedReference: expectedReference,
                            current: current,
                            retriedFetch: true,
                            completion: completion
                        )
                    }
                }
            }
            return
        }
        if current == nil {
            if writeOwnerStreakByWorkspace[engine.metadata.id] == streak {
                // Second fetch failure on a workspace this streak WROTE: the
                // live status is almost certainly still Focally's call status
                // — leaving it pinned is the worse failure. (round-3 R3's
                // ownership check is the pipeline's guarantee now: no Focally
                // write can land while this op holds the pipeline.)
                logger.error("Slack status restore: profile fetch failed twice (workspace \(engine.metadata.name)); falling back to clearStatus")
                enqueueStatusPipeline(.clear(targets: [engine]), streak: streak, front: true)
                completion(.clearedAsFallback)
            } else {
                // round-5 P1-3: nothing of ours ever confirmed on this
                // workspace — the unknown live status may well be the
                // user's own; wiping it is not ours to do.
                logger.info("Slack status restore left untouched (workspace \(engine.metadata.name)): profile fetch failed and no confirmed Focally write there")
                completion(.unavailable)
            }
            return
        }
        // round-4 R1b: restore only "there is an original snapshot AND Slack
        // does not show it" — the live profile already holding the original
        // needs no write at all.
        if current == saved {
            completion(.restored)
            return
        }
        // 6.1: the live profile must still hold what Focally set — a manual
        // mid-presence change is kept as-is, never overwritten.
        guard current == expectedReference else {
            logger.info("Slack status restore skipped: live status was changed after Focally set it (workspace \(engine.metadata.name)); keeping the user's status")
            completion(.keptManualStatus)
            return
        }
        guard let token = engine.token, !token.isEmpty else {
            logger.error("Slack status restore failed: no token for workspace \(engine.metadata.name)")
            completion(.unavailable)
            return
        }
        var profile = [
            "status_text": saved.statusText,
            "status_emoji": saved.statusEmoji
        ]
        if let expiration = saved.statusExpiration {
            profile["status_expiration"] = "\(expiration)"
        }
        engine.statusService.setProfile(profile: profile, token: token) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { completion(.unavailable); return }
                switch result {
                case .failure(let error):
                    // The live profile was just verified to hold Focally's
                    // call status; the restore write failed — clear rather
                    // than leave "In a call" pinned (the queued clear
                    // retries).
                    self.logger.error("Slack status restore failed (workspace \(engine.metadata.name)). userMessage=\(error.displayMessage); falling back to clearStatus")
                    self.emitWorkspaceDiagnosticEvent(
                        SlackWorkspaceDiagnosticEvent(
                            workspaceId: engine.metadata.id,
                            workspaceName: engine.metadata.name,
                            code: .restoreFailed
                        )
                    )
                    self.enqueueStatusPipeline(.clear(targets: [engine]), streak: streak, front: true)
                    completion(.clearedAsFallback)
                case .success:
                    if engine.metadata.isPrimary {
                        self.lastStatusText = saved.statusText.isEmpty ? nil : saved.statusText
                        self.focallySetStatus = saved
                    }
                    // The restored snapshot is now the live reference — the
                    // restore IS a write of this streak.
                    self.focallySetStatusByWorkspace[engine.metadata.id] = saved
                    // round-5 P1-3: per-workspace ownership on every
                    // confirmed write.
                    self.writeOwnerStreakByWorkspace[engine.metadata.id] = streak
                    self.writeOwnerStreak = streak
                    self.logger.info("Slack status restored: \(saved.statusEmoji) \(saved.statusText)")
                    completion(.restored)
                }
            }
        }
    }

    /// call-reliability 4.3: blocking status clear for the terminate path
    /// (≤ timeoutSeconds per workspace, real URLSession — the process is dying).
    /// true solo si TODOS los workspaces conectados quedaron limpiados.
    @discardableResult
    func clearStatusSynchronously(timeoutSeconds: TimeInterval) -> Bool {
        guard isEnabled, !engines.isEmpty else { return false }
        var allCleared = true
        for engine in engines {
            guard let token = engine.token, !token.isEmpty else { continue }
            var request = URLRequest(url: Self.profileSetURL, timeoutInterval: timeoutSeconds)
            request.httpMethod = "POST"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(#"{"profile":{"status_text":"","status_emoji":""}}"#.utf8)
            let semaphore = DispatchSemaphore(value: 0)
            var ok = false
            URLSession.shared.dataTask(with: request) { _, response, _ in
                ok = ((response as? HTTPURLResponse)?.statusCode == 200)
                semaphore.signal()
            }.resume()
            _ = semaphore.wait(timeout: .now() + timeoutSeconds + 0.5)
            if !ok {
                logger.error("Slack synchronous clear failed for workspace \(engine.metadata.name)")
            }
            allCleared = allCleared && ok
        }
        return allCleared
    }

    /// Fan-out de `users.profile.get` por workspace → (engine, snapshot).
    private func fetchCurrentProfiles(
        _ completion: @escaping ([(WorkspaceEngine, SlackStatusSnapshot?)]) -> Void
    ) {
        let active = engines
        guard !active.isEmpty else {
            DispatchQueue.main.async { completion([]) }
            return
        }
        let lock = NSLock()
        var results: [(WorkspaceEngine, SlackStatusSnapshot?)] = []
        let group = DispatchGroup()
        for engine in active {
            group.enter()
            fetchCurrentProfile(engine: engine) { snapshot in
                lock.lock()
                results.append((engine, snapshot))
                lock.unlock()
                group.leave()
            }
        }
        group.notify(queue: .main) { completion(results) }
    }

    private func fetchCurrentProfile(engine: WorkspaceEngine, completion: @escaping (SlackStatusSnapshot?) -> Void) {
        guard isEnabled, let token = engine.token, !token.isEmpty else {
            completion(nil)
            return
        }
        guard let request = SlackStatusService.makeSlackRequest(url: Self.usersProfileGetURL, token: token, formFields: [:]) else {
            completion(nil)
            return
        }
        engine.client.perform(request) { [weak self] data, response, error in
            guard let self else { completion(nil); return }
            if let error = error {
                self.logger.error("Slack users.profile.get failed (workspace \(engine.metadata.name)): \(error.localizedDescription)")
                completion(nil)
                return
            }
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
            guard (200...299).contains(statusCode),
                  let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  json["ok"] as? Bool == true,
                  let profile = json["profile"] as? [String: Any] else {
                self.logger.error("Slack users.profile.get returned invalid response (workspace \(engine.metadata.name)). httpStatus=\(statusCode)")
                completion(nil)
                return
            }
            completion(SlackStatusSnapshot(
                statusText: profile["status_text"] as? String ?? "",
                statusEmoji: profile["status_emoji"] as? String ?? "",
                // Slack encodes status_expiration as a JSON number, but it may
                // arrive as a numeric string (e.g. echoed from a form-encoded
                // profile.set) — accept both or snapshot comparisons break.
                // 0 means "no expiration" (Slack zero-fills); normalize to nil
                // so it compares equal to snapshots cleared with nil.
                statusExpiration: ((profile["status_expiration"] as? Int)
                    ?? (profile["status_expiration"] as? String).flatMap(Int.init))
                    .flatMap { $0 == 0 ? nil : $0 }
            ))
        }
    }

    func testConnection(completion: ((Bool) -> Void)? = nil) {
        guard connectionTestState != .working else { return }
        connectionTestState = .working

        logger.info("testConnection called. isEnabled=\(self.isEnabled), token=\(self.maskedToken(self.token))")
        guard token != nil else {
            connectionError = "No token configured"
            isConnected = false
            connectionTestState = .failed("No token configured")
            logger.error("Slack testConnection failed because no token is configured")
            completion?(false)
            return
        }

        validateToken(completion: completion)
    }

    // MARK: - Init

    private init() {
        self.enabledDefaults = .standard
        self.requestPerformer = nil
        self.diagnostics = nil
        self.makeClient = { SlackAPIClient(now: Date.init) }
        self.emojiUsageRecorder = { statusEmoji in
            // Registrar uso del emoji (async para evitar conflicto con @MainActor)
            Task { @MainActor in
                EmojiUsageTracker.shared.recordUsage(statusEmoji)
            }
        }
        self.testTokenOverride = nil
        self.now = Date.init
        self.emojiCatalogFreshnessInterval = 3_600
        self.clearStatusRetryDelay = { seconds in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
        // multi-workspace-slack: la primera lectura corre la migración del
        // ítem legacy `slack-token` al workspace primario.
        self.workspaceStore = SlackWorkspaceStore()
        rebuildEngines()
        self.suppressEnabledPersistence = true
        self.isEnabled = UserDefaults.standard.bool(forKey: "slackEnabled")
        self.suppressEnabledPersistence = false
        // Load the saved token, but do not claim connectivity before launch auth.test.
        if let savedToken = token, !savedToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.isConnected = false
            // Auto-enable if disabled but token exists
            if !self.isEnabled {
                logger.info("Auto-enabling Slack: token exists but was disabled")
                self.isEnabled = true
            }
            // Delay emoji catalog refresh to avoid blocking init
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.refreshEmojiCatalogIfPossible()
            }
        }
    }

    init(
        tokenForTesting: String?,
        enabled: Bool = false,
        enabledDefaults: UserDefaults = .standard,
        requestPerformer: @escaping RequestPerformer,
        emojiUsageRecorder: @escaping EmojiUsageRecorder = { _ in },
        now: @escaping () -> Date = Date.init,
        emojiCatalogFreshnessInterval: TimeInterval = 3_600,
        clearStatusRetryDelay: @escaping (TimeInterval) async -> Void = { seconds in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        },
        workspaceStore: SlackWorkspaceStore? = nil,
        diagnostics: CallPresenceDiagnostics? = nil
    ) {
        self.enabledDefaults = enabledDefaults
        self.requestPerformer = requestPerformer
        self.diagnostics = diagnostics
        self.makeClient = { SlackAPIClient(transport: requestPerformer, now: now) }
        self.emojiUsageRecorder = emojiUsageRecorder
        self.now = now
        self.emojiCatalogFreshnessInterval = emojiCatalogFreshnessInterval
        self.clearStatusRetryDelay = clearStatusRetryDelay
        if let workspaceStore {
            // multi-workspace: el store manda (tests de fan-out inyectan
            // almacén en memoria + defaults aislados).
            self.workspaceStore = workspaceStore
            self.testTokenOverride = nil
            rebuildEngines()
        } else {
            self.workspaceStore = nil
            self.testTokenOverride = .some(tokenForTesting)
            if let tokenForTesting, !tokenForTesting.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // Motor sintético único: los tests single-workspace existentes
                // no tocan ni Keychain ni UserDefaults de workspaces.
                let client = makeClient()
                self.engines = [
                    WorkspaceEngine(
                        metadata: SlackWorkspaceMetadata(id: "test-override", name: "Test", isPrimary: true),
                        client: client,
                        statusService: SlackStatusService(client: client),
                        token: tokenForTesting
                    )
                ]
            } else {
                self.engines = []
            }
        }
        self.suppressEnabledPersistence = true
        self.isEnabled = enabled
        self.suppressEnabledPersistence = false
    }

    func refreshEmojiCatalogIfPossible(force: Bool = false) {
        // El catálogo sigue siendo del workspace primario (multi-workspace-slack).
        guard let engine = primaryEngine,
              let token = engine.token, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            logger.info("Skipping emoji catalog refresh: no token available")
            workspaceEmojiCodes = []
            workspaceEmojiImageURLs = [:]
            return
        }

        let timestamp = now()
        let emojiMethod = SlackAPIClient.methodKey(for: Self.emojiListURL)
        if let blockedUntil = engine.client.blockedUntil(method: emojiMethod), blockedUntil > timestamp {
            connectionError = "Too many requests. Please wait a moment and try again."
            logger.info("Skipping Slack emoji catalog refresh until Retry-After deadline")
            return
        }
        guard !emojiRefreshInFlight else {
            logger.info("Skipping Slack emoji catalog refresh: request already in flight")
            return
        }
        if !force,
           let lastEmojiRefreshAt,
           lastEmojiRefreshToken == token,
           timestamp.timeIntervalSince(lastEmojiRefreshAt) < emojiCatalogFreshnessInterval {
            logger.info("Skipping Slack emoji catalog refresh: cached catalog is fresh")
            return
        }

        logger.info("Refreshing Slack emoji catalog (enabled=\(self.isEnabled), token length=\(token.count))...")

        guard let request = SlackStatusService.makeSlackRequest(url: Self.emojiListURL, token: token, formFields: [:]) else {
            logger.error("Failed to prepare Slack emoji.list request")
            connectionError = "Failed to prepare emoji catalog request"
            return
        }

        emojiRefreshInFlight = true
        engine.client.perform(request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.emojiRefreshInFlight = false

                guard self.token == token else {
                    self.logger.info("Discarding Slack emoji catalog response because the token changed")
                    self.refreshEmojiCatalogIfPossible(force: true)
                    return
                }

                if let error {
                    let errorType = SlackService.categorizeNetworkError(error)
                    self.logger.error("Slack emoji.list request failed: \(error.localizedDescription), categorized as: \(errorType)")
                    self.connectionError = errorType
                    return
                }

                let httpResponse = response as? HTTPURLResponse
                let statusCode = httpResponse?.statusCode ?? -1
                if statusCode == 429 {
                    let retryAfter = TimeInterval(httpResponse?.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 60
                    self.connectionError = SlackService.userFriendlyError(for: statusCode, slackError: "ratelimited")
                    self.logger.warning("Slack emoji.list rate limited; honoring Retry-After=\(retryAfter) seconds")
                    return
                }

                guard let json = self.decodeSlackResponseBody(data) else {
                    self.logger.error("Slack emoji.list failed to decode response")
                    self.connectionError = "Emoji catalog: failed to decode response"
                    return
                }

                guard let responseOK = json["ok"] as? Bool,
                      responseOK,
                      (200...299).contains(statusCode) else {
                    let errorDetail: String = json["error"] as? String ?? "Unknown error"
                    let userFriendlyError = SlackService.userFriendlyError(
                        for: statusCode,
                        slackError: errorDetail
                    )
                    self.logger.error("Slack emoji.list returned not ok: \(errorDetail), httpStatus=\(statusCode), userMessage=\(userFriendlyError)")
                    self.connectionError = userFriendlyError
                    return
                }

                guard let emojiMap = json["emoji"] as? [String: String] else {
                    self.logger.error("Slack emoji.list missing emoji field")
                    self.connectionError = "Emoji catalog response missing emoji field"
                    return
                }

                let codes = emojiMap.keys
                    .map { ":\($0):" }
                    .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
                let imageURLs = Self.workspaceEmojiImageURLs(from: emojiMap)

                self.workspaceEmojiCodes = codes
                self.workspaceEmojiImageURLs = imageURLs
                self.lastEmojiRefreshAt = self.now()
                self.lastEmojiRefreshToken = token
                self.connectionError = nil
                self.logger.info("Loaded \(codes.count) Slack workspace emojis successfully (\(imageURLs.count) image URLs)")
            }
        }
    }

    static func workspaceEmojiImageURLs(from emojiMap: [String: String]) -> [String: String] {
        func resolvedURLString(for emojiName: String, visited: Set<String>) -> String? {
            guard !visited.contains(emojiName), let rawValue = emojiMap[emojiName] else {
                return nil
            }

            if rawValue.hasPrefix("alias:") {
                let aliasedName = String(rawValue.dropFirst("alias:".count))
                return resolvedURLString(for: aliasedName, visited: visited.union([emojiName]))
            }

            guard URL(string: rawValue)?.scheme?.lowercased() == "https" else {
                return nil
            }

            return rawValue
        }

        return emojiMap.reduce(into: [:]) { partialResult, entry in
            guard let urlString = resolvedURLString(for: entry.key, visited: []) else { return }
            partialResult[":\(entry.key):"] = urlString
        }
    }

    /// Valida si un emoji existe en el workspace de Slack
    /// - Parameter emoji: Emoji unicode o shortcode a validar
    /// - Returns: true si es válido, false si no
    func validateEmoji(_ emoji: String) -> Bool {
        return EmojiValidator.isValidForSlack(emoji, workspaceEmojis: workspaceEmojiCodes)
    }

    /// Pausa las notificaciones de Slack por X minutos (DND de Slack) — en
    /// TODOS los workspaces conectados (fan-out multi-workspace-slack).
    /// - Parameter minutes: Duración en minutos para pausar notificaciones
    func setSlackDNDSnooze(minutes: Int) {
        guard self.isEnabled else {
            logger.warning("Skipping setSlackDNDSnooze: Slack is disabled (isEnabled=\(self.isEnabled))")
            return
        }

        guard !engines.isEmpty else {
            logger.warning("Skipping setSlackDNDSnooze: No token available")
            connectionError = "No Slack token configured"
            isConnected = false
            return
        }

        let numMinutes = max(1, minutes)
        logger.info("Setting Slack DND snooze for \(numMinutes) minutes on \(engines.count) workspace(s)")

        let url = dndSetSnoozeURL
        fanOut(
            engines: engines,
            operation: { engine, done in
                guard let token = engine.token, !token.isEmpty,
                      let request = SlackStatusService.makeSlackRequest(
                          url: url,
                          token: token,
                          formFields: ["num_minutes": "\(numMinutes)"]
                      ) else {
                    done(.failure(.unknown(statusCode: -1, slackError: "request_build_failed")))
                    return
                }
                engine.client.perform(request) { data, response, error in
                    if let error {
                        done(.failure(SlackError.network(underlying: error)))
                        return
                    }
                    let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
                    guard let data,
                          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                        done(.failure(.decoding))
                        return
                    }
                    let responseOK: Bool = json["ok"] as? Bool ?? false
                    if responseOK && (200...299).contains(statusCode) {
                        done(.success(()))
                    } else {
                        let errorMsg: String = json["error"] as? String ?? "Unknown error"
                        done(.failure(.unknown(statusCode: statusCode, slackError: errorMsg)))
                    }
                }
            },
            diagnosticCode: .dndFailed
        ) { [weak self] outcomes in
            guard let self else { return }
            if outcomes.contains(where: \.isSuccess) {
                self.connectionError = nil
                self.lastActionMessage = "Slack notifications paused"
                self.logger.info("Slack DND snooze set successfully for \(numMinutes) minutes")
            } else {
                let message = outcomes.first(where: { !$0.isSuccess })?.result.failureMessage ?? "Unknown error"
                self.connectionError = message
                self.lastActionMessage = "Slack DND snooze failed: \(message)"
                self.isConnected = false
                self.logger.error("Slack setSlackDNDSnooze failed. userMessage=\(message)")
            }
        }
    }

    func validateToken(completion: ((Bool) -> Void)? = nil) {
        guard let token else {
            connectionError = "No token configured"
            isConnected = false
            connectionTestState = .failed("No token configured")
            logger.error("validateToken called without a token")
            completion?(false)
            return
        }

        logger.info("validateToken called. token=\(self.maskedToken(token))")

        statusServiceForValidation.validateToken(token) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .failure(let error):
                    let message = error.displayMessage
                    self.connectionError = message
                    self.isConnected = false
                    self.connectionTestState = .failed(message)
                    self.logger.error("Slack auth.test failed. userMessage=\(message)")
                    completion?(false)
                case .success(let outcome):
                    if outcome.ok {
                        if token.hasPrefix("xoxp-") {
                            self.isConnected = true
                            self.connectionError = nil
                            self.connectionTestState = .success("Connected ✓")
                            // multi-workspace-slack: el nombre real del equipo
                            // reported by auth.test refresca el nombre del primario.
                            if let workspaceStore = self.workspaceStore,
                               let primary = workspaceStore.primaryWorkspace,
                               let teamName = outcome.teamName, !teamName.isEmpty {
                                workspaceStore.renameWorkspace(id: primary.id, name: teamName)
                                self.rebuildEngines()
                            }
                            self.refreshEmojiCatalogIfPossible()
                            self.logger.info("Slack auth.test succeeded for a user token")
                            completion?(true)
                        } else {
                            self.isConnected = false
                            self.connectionError = "Slack status updates require a user token (xoxp-) with users.profile:write"
                            self.connectionTestState = .failed("Slack status updates require a user token (xoxp-) with users.profile:write")
                            self.logger.error("Slack auth.test succeeded but token type is not a user token")
                            completion?(false)
                        }
                    } else {
                        let errorMsg: String = outcome.slackError ?? "Unknown error"
                        let userFriendlyError = SlackError.userFriendlyMessage(for: outcome.httpStatus, slackError: errorMsg)
                        self.connectionError = userFriendlyError
                        self.isConnected = false
                        self.connectionTestState = .failed(userFriendlyError)
                        self.logger.error("Slack auth.test failed. httpStatus=\(outcome.httpStatus), error=\(errorMsg), userMessage=\(userFriendlyError)")
                        completion?(false)
                    }
                }
            }
        }
    }

    /// multi-workspace-slack: valida un token candidato SIN persistirlo
    /// (flujo de alta de workspace). Devuelve el nombre del equipo (`team`)
    /// que reporta `auth.test` cuando el token es válido.
    func validateWorkspaceToken(
        _ candidateToken: String,
        completion: @escaping (Result<String?, SlackError>) -> Void
    ) {
        statusServiceForValidation.validateToken(candidateToken) { result in
            DispatchQueue.main.async {
                switch result {
                case .failure(let error):
                    completion(.failure(error))
                case .success(let outcome):
                    if outcome.ok {
                        completion(.success(outcome.teamName))
                    } else {
                        let slackError = outcome.slackError ?? "invalid_token"
                        completion(.failure(.unknown(statusCode: outcome.httpStatus, slackError: slackError)))
                    }
                }
            }
        }
    }

    /// El `SlackStatusService` del motor primario para validaciones
    /// (auth.test) — usa el mismo client/gate que el resto del primario.
    private var statusServiceForValidation: SlackStatusService {
        if let primaryEngine {
            return primaryEngine.statusService
        }
        // Sin workspaces: un cliente efímero (el guard de token manda en el caller).
        let client = makeClient()
        return SlackStatusService(client: client)
    }

    private func normalizedStatusEmoji(in text: String, taskEmoji: String?, fallbackEmoji: String?) -> String {
        if let inlineEmoji = firstEmoji(in: text) {
            return normalizeEmojiForSlack(inlineEmoji)
        }

        let taskValue: String = taskEmoji?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !taskValue.isEmpty {
            return normalizeEmojiForSlack(taskValue)
        }

        let fallbackValue: String = fallbackEmoji?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !fallbackValue.isEmpty {
            return normalizeEmojiForSlack(fallbackValue)
        }

        return normalizeEmojiForSlack(savedStatusEmoji())
    }

    private func normalizeEmojiForSlack(_ emoji: String) -> String {
        let trimmed = emoji.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return savedStatusEmoji() }
        if EmojiValidator.isSlackShortcode(trimmed) {
            return trimmed
        }
        if let shortcode = EmojiValidator.convertUnicodeToShortcode(trimmed, workspaceEmojis: workspaceEmojiCodes) {
            return shortcode
        }
        return trimmed
    }

    private func firstEmoji(in text: String) -> String? {
        if let shortcode = firstSlackEmojiCode(in: text) {
            return shortcode
        }

        for character in text where isEmoji(character) {
            return String(character)
        }

        return nil
    }

    private func firstSlackEmojiCode(in text: String) -> String? {
        let pattern: String = #":[a-z0-9_+\-]+:"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return nil
        }

        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              let matchRange = Range(match.range, in: text) else {
            return nil
        }

        return String(text[matchRange])
    }

    private func isEmoji(_ character: Character) -> Bool {
        character.unicodeScalars.contains { scalar in
            scalar.properties.isEmojiPresentation || scalar.properties.isEmoji
        }
    }

    private func decodeSlackResponseBody(_ data: Data?) -> [String: Any]? {
        guard let data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            logger.error("Failed to decode Slack response body")
            return nil
        }
        return json
    }

    private func maskedToken(_ token: String?) -> String {
        guard let token, !token.isEmpty else { return "nil" }
        if token.count <= 8 {
            return String(repeating: "*", count: token.count)
        }
        let prefix = token.prefix(4)
        let suffix = token.suffix(4)
        return "\(prefix)…\(suffix)"
    }

    // MARK: - Error Helpers

    /// Categoriza errores de red en mensajes amigables
    fileprivate static func categorizeNetworkError(_ error: Error) -> String {
        SlackError.networkMessage(error)
    }

    /// Convierte errores de Slack en mensajes amigables para el usuario
    fileprivate static func userFriendlyError(for statusCode: Int, slackError: String) -> String {
        SlackError.userFriendlyMessage(for: statusCode, slackError: slackError)
    }

    static func localizedOperationError(
        _ message: String,
        localizedString: (String) -> String
    ) -> String {
        let exactKeys: [String: String] = [
            "Slack integration is disabled": "slack_error_integration_disabled",
            "No Slack token configured": "slack_error_no_token",
            "No token configured": "slack_error_no_token",
            "Failed to prepare Slack status request": "slack_error_prepare_status_request",
            "Failed to prepare Slack auth.test request": "slack_error_prepare_connection_request",
            "Invalid response from Slack": "slack_error_invalid_response",
            "No internet connection": "slack_error_no_internet",
            "Network request timed out": "slack_error_network_timeout",
            "Cannot connect to Slack server": "slack_error_cannot_connect",
            "Cannot find Slack server": "slack_error_cannot_find_server",
            "Invalid Slack token. Please check your token and try again.": "slack_error_invalid_token",
            "Access denied. Your token may not have the required permissions.": "slack_error_access_denied",
            "Too many requests. Please wait a moment and try again.": "slack_error_rate_limited",
            "Your token is missing required permissions.": "slack_error_missing_permissions",
            "Your Slack account is inactive.": "slack_error_account_inactive",
            "Your Slack token has been revoked.": "slack_error_token_revoked",
            "Your Slack workspace requires login.": "slack_error_workspace_login",
            "Slack status updates require a user token (xoxp-) with users.profile:write": "slack_error_user_token_required"
        ]

        if let key = exactKeys[message] {
            return localizedString(key)
        }

        return localizedOperationError(
            message,
            prefix: "Network error: ",
            key: "slack_error_network_format",
            localizedString: localizedString
        ) ?? localizedOperationError(
            message,
            prefix: "Slack API error: ",
            key: "slack_error_api_format",
            localizedString: localizedString
        ) ?? message
    }

    private static func localizedOperationError(
        _ message: String,
        prefix: String,
        key: String,
        localizedString: (String) -> String
    ) -> String? {
        guard message.hasPrefix(prefix) else { return nil }
        let detail = String(message.dropFirst(prefix.count))
        return String(format: localizedString(key), detail)
    }
}

private struct SlackRequestError: LocalizedError {
    let message: String

    var errorDescription: String? { message }
}

private extension Result where Success == Void, Failure == SlackError {
    var failureMessage: String {
        switch self {
        case .failure(let error):
            return error.displayMessage
        case .success:
            return "Unknown error"
        }
    }
}
