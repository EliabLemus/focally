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

        emojiUsageRecorder(statusEmoji)

        let profile: [String: String] = [
            "status_text": effectiveText,
            "status_emoji": statusEmoji,
            "status_expiration": "\(effectiveExpiration)"
        ]
        // 6.1: remember what Focally set — restore only ever runs while this
        // exact status is still live on the profile (per workspace).
        let snapshot = SlackStatusSnapshot(
            statusText: effectiveText,
            statusEmoji: statusEmoji,
            statusExpiration: effectiveExpiration
        )
        // round-3 R2/R3: mint the write's identity token AT ISSUE. The SET is
        // on the wire from this moment; recording the token only in the
        // fan-out completion left a window where a restore starting in
        // between captured the PREVIOUS write's token and discarded itself
        // against the very write it should have seen (R2: the restore's
        // reference follows the LAST CONFIRMED write — a landed-but-not-yet-
        // recorded SET counts as confirmed).
        statusWriteGeneration += 1
        let issuedGeneration = statusWriteGeneration
        for engine in engines {
            statusWriteGenerationByWorkspace[engine.metadata.id] = issuedGeneration
        }

        fanOut(
            engines: engines,
            operation: { engine, done in
                engine.statusService.setProfile(profile: profile, token: engine.token ?? "") { result in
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
                if primaryOutcome?.isSuccess == true {
                    self.lastStatusText = effectiveText
                    self.focallySetStatus = snapshot
                }
                for outcome in outcomes where outcome.isSuccess {
                    // round-3 R3: record the reference with its ISSUED token.
                    self.recordConfirmedFocallyWrite(snapshot, workspaceId: outcome.engine.metadata.id, generation: issuedGeneration)
                }
                self.logger.info("Slack status set successfully: \(statusEmoji) \(effectiveText)")
                completion?(.success(()))
            } else {
                let message = outcomes.first(where: { !$0.isSuccess })?.result.failureMessage ?? "No Slack token configured"
                self.connectionError = message
                self.isConnected = false
                self.logger.error("Slack setStatus failed. userMessage=\(message)")
                completion?(.failure(SlackRequestError(message: message)))
            }
        }
    }

    func clearStatus() {
        clearStatus(attempt: 1, targets: nil)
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

    private func clearStatus(attempt: Int, targets: [WorkspaceEngine]?) {
        let maskedToken = maskedToken(token)
        logger.info("clearStatus called. isEnabled=\(self.isEnabled), token=\(maskedToken), attempt=\(attempt)")
        // slack-clear-fallback: a clear was requested — visible even when the
        // guards below skip it, so end-of-call never logs zero Slack lines.
        if attempt == 1 {
            emitCallPresenceEvent(.slackClearRequested)
        }
        guard isEnabled else {
            logger.info("Skipping clearStatus because Slack integration is disabled")
            return
        }
        let active = targets ?? engines
        guard !active.isEmpty else {
            logger.error("Skipping clearStatus because no Slack token is configured")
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
                    // round-3 R3: record the reference AND its identity token.
                    self.recordConfirmedFocallyWrite(clearedSnapshot, workspaceId: outcome.engine.metadata.id)
                }
                if primaryOutcome?.isSuccess == true {
                    self.focallySetStatus = clearedSnapshot
                }
                self.logger.info("Slack status cleared")
            } else if !isLastAttempt {
                let failedEngines = failures.map { $0.engine }
                Task { [weak self] in
                    await self?.clearStatusRetryDelay(Self.clearStatusRetryDelaySeconds)
                    self?.clearStatus(attempt: attempt + 1, targets: failedEngines)
                }
            } else {
                // slack-clear-fallback: all attempts failed — the call status
                // may still be pinned on that workspace's profile.
                let clearedSnapshot = SlackStatusSnapshot(statusText: "", statusEmoji: "", statusExpiration: nil)
                for outcome in outcomes where outcome.isSuccess {
                    // round-3 R3: record the reference AND its identity token.
                    self.recordConfirmedFocallyWrite(clearedSnapshot, workspaceId: outcome.engine.metadata.id)
                }
                if primaryOutcome?.isSuccess == true {
                    self.focallySetStatus = clearedSnapshot
                    self.lastStatusText = nil
                }
                self.emitCallPresenceEvent(.slackClearFailed)
            }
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
    private var savedSnapshotsByWorkspace: [String: SlackStatusSnapshot] = [:]
    private var focallySetStatusByWorkspace: [String: SlackStatusSnapshot] = [:]
    /// round-3 R3: identity token of the write that last landed per
    /// workspace. Profile equality cannot distinguish "A and B wrote the
    /// same status" — the token can. Every CONFIRMED Focally write records
    /// a fresh token; a restore captures the token at its start and
    /// discards itself (and its fallback clear) when the live token is no
    /// longer the one it captured — a newer confirmed write owns the
    /// profile, whatever its content.
    private var statusWriteGeneration = 0
    private var statusWriteGenerationByWorkspace: [String: Int] = [:]

    /// round-3 R3: a Focally write just confirmed on this workspace — the
    /// snapshot becomes the live reference AND gets its identity token: the
    /// token MINTED AT ISSUE when there is one (setStatus — closed the
    /// landed-but-unrecorded window), or a fresh one here (clear/restore
    /// writes).
    private func recordConfirmedFocallyWrite(_ snapshot: SlackStatusSnapshot, workspaceId: String, generation: Int? = nil) {
        if let generation {
            statusWriteGenerationByWorkspace[workspaceId] = generation
        } else {
            statusWriteGeneration += 1
            statusWriteGenerationByWorkspace[workspaceId] = statusWriteGeneration
        }
        focallySetStatusByWorkspace[workspaceId] = snapshot
    }

    /// 6.1: fetch and remember the current status before Focally overwrites
    /// it — de TODOS los workspaces (fan-out).
    /// fix-presence-slack-state-loss: no `= nil` default — the signature must
    /// match the `PresenceSlackServicing` requirement exactly.
    /// fix review finding 3: capture generation — a new capture invalidates
    /// every older in-flight one; a late response is checked BEFORE storing so
    /// it can never overwrite the snapshots a newer presence saved.
    private var statusCaptureGeneration = 0

    func saveCurrentStatus(completion: ((SlackStatusSnapshot?) -> Void)?) {
        statusCaptureGeneration += 1
        let generation = statusCaptureGeneration
        fetchCurrentProfiles { [weak self] fetched in
            guard let self else {
                completion?(nil)
                return
            }
            guard self.statusCaptureGeneration == generation else {
                // fix review finding 3: this capture belongs to a presence
                // that a newer capture already replaced — discard the whole
                // response (snapshots AND the completion's write).
                self.logger.info("Discarding stale Slack status capture: a newer capture already responded")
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
            self.savedStatusSnapshot = fetched.first { $0.0.metadata.id == primaryId }?.1
            completion?(self.savedStatusSnapshot)
        }
    }

    /// round-2 R1a: the presence (streak) that requested a still-pending
    /// capture ended before its response landed — bump the generation so the
    /// late response is discarded BEFORE storing. The capture's validity is
    /// now the generation at REQUEST time (the requesting presence is no
    /// longer vigente), not only "no newer capture started".
    func invalidatePendingStatusCaptures() {
        statusCaptureGeneration += 1
    }

    /// slack-clear-fallback: backoff before the single profile-fetch retry in
    /// restoreSavedStatus (tests zero it via clearStatusRetryDelay).
    static let restoreFetchRetryDelaySeconds: TimeInterval = 2

    /// 6.1: restore the saved status, but ONLY if the live profile is still the
    /// status Focally set (check before restore) — per workspace. La agregación
    /// respeta la semántica single-workspace: mismatch manual en cualquier
    /// workspace → `.keptManualStatus` (pausa del sync); el resto según
    /// `aggregateRestoreOutcome`.
    ///
    /// slack-clear-fallback: every exit path is logged and every failure path
    /// EXCEPT a genuine manual mismatch falls back to `clearStatus()` — a
    /// pinned "In a call" status is the worse failure. `restored` and
    /// `clearedAsFallback` both mean "Focally's status is no longer expected
    /// on the profile".
    func restoreSavedStatus(completion: ((SlackStatusRestoreOutcome) -> Void)? = nil) {
        let active = engines
        guard !active.isEmpty, !savedSnapshotsByWorkspace.isEmpty else {
            // The user's own status was never captured (the save at presence
            // start failed) — restoring is impossible; the live profile holds
            // Focally's call status, so clearing it is the correct action.
            logger.warning("Slack status restore: no saved snapshot (save at presence start failed); falling back to clearStatus")
            clearStatus()
            completion?(.clearedAsFallback)
            return
        }
        let lock = NSLock()
        var outcomes: [SlackStatusRestoreOutcome] = []
        let group = DispatchGroup()
        for engine in active {
            group.enter()
            restoreWorkspace(engine) { outcome in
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
    /// round-2 R3: the expected live reference is captured HERE, at the
    /// START of this restore — a newer presence's write landing mid-restore
    /// updates the live `focallySetStatusByWorkspace`; comparing the fetched
    /// profile against the CAPTURED reference makes the stale restore
    /// mismatch (and keep the newer status) instead of overwriting it.
    /// round-3 R3: the expected reference is ALSO bound to the identity
    /// token of the specific write that produced it (not just profile
    /// equality) — A and B writing the SAME status must still be told
    /// apart, so a stale restore can never clobber the newer write.
    private func restoreWorkspace(
        _ engine: WorkspaceEngine,
        retriedFetch: Bool = false,
        completion: @escaping (SlackStatusRestoreOutcome) -> Void
    ) {
        guard let saved = savedSnapshotsByWorkspace[engine.metadata.id] else {
            logger.warning("Slack status restore: no saved snapshot for workspace \(engine.metadata.name); falling back to clearStatus")
            clearStatus(attempt: 1, targets: [engine])
            completion(.clearedAsFallback)
            return
        }
        let expectedReference = focallySetStatusByWorkspace[engine.metadata.id]
        // round-3 R3: the identity token of the write this restore acts on.
        let expectedWriteGeneration = statusWriteGenerationByWorkspace[engine.metadata.id]
        fetchCurrentProfile(engine: engine) { [weak self] current in
            DispatchQueue.main.async {
                guard let self else { completion(.unavailable); return }
                self.finishRestoreWorkspace(
                    engine,
                    saved: saved,
                    expectedReference: expectedReference,
                    expectedWriteGeneration: expectedWriteGeneration,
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
        saved: SlackStatusSnapshot,
        expectedReference: SlackStatusSnapshot?,
        expectedWriteGeneration: Int?,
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
                            saved: saved,
                            expectedReference: expectedReference,
                            expectedWriteGeneration: expectedWriteGeneration,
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
            // round-3 R3: the fallback clear runs ONLY while the live write
            // reference is still the one this restore captured — a newer
            // confirmed write owns the profile and must survive.
            guard statusWriteGenerationByWorkspace[engine.metadata.id] == expectedWriteGeneration else {
                logger.info("Slack status restore: profile fetch failed twice but a newer Focally write owns the profile (workspace \(engine.metadata.name)); keeping it")
                completion(.keptManualStatus)
                return
            }
            // Second fetch failure: the live status is almost certainly still
            // Focally's call status — leaving it pinned is the worse failure.
            logger.error("Slack status restore: profile fetch failed twice (workspace \(engine.metadata.name)); falling back to clearStatus")
            clearStatus(attempt: 1, targets: [engine])
            completion(.clearedAsFallback)
            return
        }
        // round-2 R3: compare against the reference captured at restore
        // START — not the live (possibly newer) one. A newer presence's
        // write observed by this late fetch is a mismatch, so the stale
        // restore never overwrites it.
        guard current == expectedReference else {
            logger.info("Slack status restore skipped: live status was changed after Focally set it (workspace \(engine.metadata.name)); keeping the user's status")
            completion(.keptManualStatus)
            return
        }
        // round-2 R3 + round-3 R3: re-check the write IDENTITY right before
        // writing — a newer confirmed Focally write landing since this
        // restore started must not be clobbered by the stale restore, EVEN
        // when its profile content is IDENTICAL to the reference (the
        // equality checks above cannot tell the two writes apart; the
        // generation token can).
        guard statusWriteGenerationByWorkspace[engine.metadata.id] == expectedWriteGeneration else {
            logger.info("Slack status restore discarded: a newer Focally write took over the profile (workspace \(engine.metadata.name))")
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
                    // round-3 R3: the fallback clear runs ONLY while the live
                    // write reference is still this restore's — a newer
                    // confirmed write (racing this one) must survive.
                    guard self.statusWriteGenerationByWorkspace[engine.metadata.id] == expectedWriteGeneration else {
                        self.logger.info("Slack status restore write failed but a newer Focally write owns the profile (workspace \(engine.metadata.name)); keeping it")
                        completion(.keptManualStatus)
                        return
                    }
                    // The live profile was just verified to hold Focally's
                    // call status; the restore write failed — clear rather
                    // than leave "In a call" pinned (clearStatus retries).
                    self.logger.error("Slack status restore failed (workspace \(engine.metadata.name)). userMessage=\(error.displayMessage); falling back to clearStatus")
                    self.emitWorkspaceDiagnosticEvent(
                        SlackWorkspaceDiagnosticEvent(
                            workspaceId: engine.metadata.id,
                            workspaceName: engine.metadata.name,
                            code: .restoreFailed
                        )
                    )
                    self.clearStatus(attempt: 1, targets: [engine])
                    completion(.clearedAsFallback)
                case .success:
                    if engine.metadata.isPrimary {
                        self.lastStatusText = saved.statusText.isEmpty ? nil : saved.statusText
                        self.focallySetStatus = saved
                    }
                    // round-3 R3: the restored snapshot is now the live
                    // reference, with a fresh identity token.
                    self.recordConfirmedFocallyWrite(saved, workspaceId: engine.metadata.id)
                    self.logger.info("Slack status restored: \(saved.statusEmoji) \(saved.statusText)")
                    completion(.restored)
                }
            }
        }
    }

    /// 6.2 / round-2 R2: checks the live profile against the status Focally
    /// last set — en TODOS los workspaces. Tri-state: a REAL value that
    /// differs is `.changedManually` (definitive manual change → pause); a
    /// FAILED fetch (current == nil) is `.unverified` — NOT evidence of a
    /// manual change, so the caller retries on the next re-apply instead of
    /// pausing the sync for the rest of the presence.
    func confirmFocallyStatusStillLive(completion: @escaping (SlackStatusLiveness) -> Void) {
        fetchCurrentProfiles { [weak self] fetched in
            guard let self else { completion(.unverified); return }
            var sawUnverified = false
            for (engine, current) in fetched {
                guard let current else {
                    sawUnverified = true
                    continue
                }
                if current != self.focallySetStatusByWorkspace[engine.metadata.id] {
                    completion(.changedManually)
                    return
                }
            }
            completion(sawUnverified ? .unverified : .live)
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
                statusExpiration: (profile["status_expiration"] as? Int)
                    ?? (profile["status_expiration"] as? String).flatMap(Int.init)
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
