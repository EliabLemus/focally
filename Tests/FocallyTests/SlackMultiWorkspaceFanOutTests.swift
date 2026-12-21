import Foundation
import Testing
@testable import Focally

// multi-workspace-slack — fan-out de presencia, aislamiento de fallos por
// workspace, eventos diagnósticos por workspace y rate limit PER-TOKEN
// (SlackAPIClient sigue siendo la única gate, una instancia por workspace).

/// Transporte falso multi-workspace: enruta por el token del header
/// Authorization. Thread-safe (los callbacks de red corren en hilos arbitrarios).
private final class MultiWorkspaceFakeTransport {
    struct Call {
        let token: String
        let path: String
        let body: String
    }

    private let lock = NSLock()
    private var calls: [Call] = []
    /// Tokens que responden `{"ok": false, "error": "invalid_auth"}`.
    var failingTokens: Set<String> = []
    /// Tokens que responden HTTP 429 + `Retry-After: 60`.
    var rateLimitedTokens: Set<String> = []
    /// Perfil vivo por token — eco de lo escrito por `users.profile.set`,
    /// sobrescribible para simular cambios manuales.
    private var profileByToken: [String: [String: Any]] = [:]

    func setManualProfile(_ profile: [String: Any], token: String) {
        lock.lock()
        defer { lock.unlock() }
        profileByToken[token] = profile
    }

    private func token(of request: URLRequest) -> String {
        (request.value(forHTTPHeaderField: "Authorization") ?? "")
            .replacingOccurrences(of: "Bearer ", with: "")
    }

    private func completeOK(_ request: URLRequest, json: [String: Any], completion: @escaping (Data?, URLResponse?, Error?) -> Void) {
        let data = try? JSONSerialization.data(withJSONObject: json)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
        completion(data, response, nil)
    }

    func perform(_ request: URLRequest, completion: @escaping (Data?, URLResponse?, Error?) -> Void) {
        let token = token(of: request)
        let path = request.url?.path ?? ""
        let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
        lock.lock()
        calls.append(Call(token: token, path: path, body: body))
        let rateLimited = rateLimitedTokens.contains(token)
        let failing = failingTokens.contains(token)
        var liveProfile = profileByToken[token] ?? [
            "status_text": "", "status_emoji": "", "status_expiration": 0
        ]
        // Eco: profile.set actualiza el perfil vivo del token (como Slack).
        if path.contains("users.profile.set"), let payload = Self.profilePayload(of: body) {
            profileByToken[token] = payload
            liveProfile = payload
        }
        lock.unlock()

        if rateLimited {
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 429,
                httpVersion: "HTTP/1.1",
                headerFields: ["Retry-After": "60"]
            )!
            completion(nil, response, nil)
            return
        }
        if failing {
            completeOK(request, json: ["ok": false, "error": "invalid_auth"], completion: completion)
            return
        }
        if path.contains("users.profile.get") {
            completeOK(request, json: ["ok": true, "profile": liveProfile], completion: completion)
            return
        }
        if path.contains("auth.test") {
            completeOK(request, json: ["ok": true, "team": "Acme", "user": "ceo"], completion: completion)
            return
        }
        completeOK(request, json: ["ok": true], completion: completion)
    }

    /// Decodifica el `profile=` JSON del cuerpo de un profile.set.
    private static func profilePayload(of body: String) -> [String: Any]? {
        for pair in body.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1)
            if parts.first == "profile",
               let raw = parts.last,
               let decoded = String(raw).removingPercentEncoding,
               let data = decoded.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return json
            }
        }
        return nil
    }

    func calls(token: String, containing path: String) -> [Call] {
        lock.lock()
        defer { lock.unlock() }
        return calls.filter { $0.token == token && $0.path.contains(path) }
    }

    func profilePayloadOfLastSet(token: String) -> [String: String] {
        let setCalls = calls(token: token, containing: "users.profile.set")
        guard let last = setCalls.last else { return [:] }
        return (Self.profilePayload(of: last.body) as? [String: String]) ?? [:]
    }

    /// round-5 P1-3: decoded `profile=` payload of EVERY users.profile.set
    /// for a token (the rest-clear assertions need them all, not just last).
    func setPayloads(token: String) -> [[String: String]] {
        calls(token: token, containing: "users.profile.set").compactMap {
            Self.profilePayload(of: $0.body) as? [String: String]
        }
    }

    func allCalls() -> [Call] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }
}

/// Reloj mutable para expirar deadlines de Retry-After sin esperar.
private final class MutableClock {
    var date = Date(timeIntervalSince1970: 1_000_000)
}

@MainActor
final class SlackMultiWorkspaceFanOutTests {
    private let transport = MultiWorkspaceFakeTransport()
    private let clock = MutableClock()
    private let defaults: UserDefaults
    private var diagnostics: [SlackWorkspaceDiagnosticEvent] = []

    init() {
        let name = "SlackMultiWorkspaceFanOutTests"
        UserDefaults().removePersistentDomain(forName: name)
        defaults = UserDefaults(suiteName: name)!
    }

    private func makeService() -> SlackService {
        let store = SlackWorkspaceStore(defaults: defaults, tokenStore: InMemoryTokenStore())
        let service = SlackService(
            tokenForTesting: nil,
            enabled: true,
            enabledDefaults: defaults,
            requestPerformer: { [transport] request, completion in
                transport.perform(request, completion: completion)
            },
            now: { [clock] in clock.date },
            clearStatusRetryDelay: { _ in },
            workspaceStore: store
        )
        service.workspaceDiagnosticEventSink = { [weak self] event in
            self?.diagnostics.append(event)
        }
        return service
    }

    private func waitUntil(_ condition: @MainActor () -> Bool, maxTicks: Int = 500) async -> Bool {
        for _ in 0..<maxTicks {
            if condition() { return true }
            await Task.yield()
        }
        return condition()
    }

    @discardableResult
    private func awaitSetStatus(_ service: SlackService, text: String, expiration: Int = 2_000_000) async -> Result<Void, Error> {
        await withCheckedContinuation { continuation in
            service.setStatus(text: text, expirationTimestamp: expiration) { result in
                continuation.resume(returning: result)
            }
        }
    }

    private func saveAndWait(_ service: SlackService) async -> SlackService.SlackStatusSnapshot? {
        await withCheckedContinuation { continuation in
            service.saveCurrentStatus { snapshot in
                continuation.resume(returning: snapshot)
            }
        }
    }

    private func restoreAndWait(_ service: SlackService) async -> SlackStatusRestoreOutcome {
        await withCheckedContinuation { continuation in
            service.restoreSavedStatus { outcome in
                continuation.resume(returning: outcome)
            }
        }
    }

    // MARK: - Fan-out de setStatus

    @Test func setStatusFansOutToAllWorkspaces() async {
        let service = makeService()
        service.addWorkspace(name: "Personal", token: "xoxp-A")
        service.addWorkspace(name: "Empresa", token: "xoxp-B")

        let result = await awaitSetStatus(service, text: "In a call")
        guard case .success = result else {
            Issue.record("expected aggregate success")
            return
        }

        let setA = transport.calls(token: "xoxp-A", containing: "users.profile.set")
        let setB = transport.calls(token: "xoxp-B", containing: "users.profile.set")
        #expect(setA.count == 1)
        #expect(setB.count == 1)
        #expect(transport.profilePayloadOfLastSet(token: "xoxp-A")["status_text"] == "In a call")
        #expect(transport.profilePayloadOfLastSet(token: "xoxp-B")["status_text"] == "In a call")
        #expect(service.isConnected)
        #expect(service.connectionError == nil)
        #expect(service.lastStatusText == "In a call")
    }

    @Test func failingWorkspaceIsIsolatedAndEmitsPerWorkspaceDiagnostic() async {
        let service = makeService()
        service.addWorkspace(name: "Personal", token: "xoxp-A")
        let empresa = service.addWorkspace(name: "Empresa", token: "xoxp-B")!
        transport.failingTokens = ["xoxp-B"]

        let result = await awaitSetStatus(service, text: "In a call")
        guard case .success = result else {
            Issue.record("the healthy workspace must yield aggregate success")
            return
        }

        // El workspace sano recibió SU escritura (no bloqueado por el fallo).
        #expect(transport.calls(token: "xoxp-A", containing: "users.profile.set").count == 1)
        #expect(service.isConnected)
        #expect(service.connectionError == nil)

        // Exactamente UN evento diagnóstico, atribuido al workspace que falló.
        let delivered = await waitUntil { !self.diagnostics.isEmpty }
        #expect(delivered)
        #expect(diagnostics.count == 1)
        #expect(diagnostics[0].workspaceId == empresa.id)
        #expect(diagnostics[0].workspaceName == "Empresa")
        #expect(diagnostics[0].code == .statusFailed)
    }

    @Test func allWorkspacesFailingYieldsAggregateFailure() async {
        let service = makeService()
        service.addWorkspace(name: "Personal", token: "xoxp-A")
        service.addWorkspace(name: "Empresa", token: "xoxp-B")
        transport.failingTokens = ["xoxp-A", "xoxp-B"]

        let result = await awaitSetStatus(service, text: "In a call")
        guard case .failure = result else {
            Issue.record("expected aggregate failure when every workspace fails")
            return
        }

        #expect(!service.isConnected)
        #expect(service.connectionError != nil)

        let delivered = await waitUntil { self.diagnostics.count == 2 }
        #expect(delivered)
        #expect(diagnostics.count == 2)
    }

    // MARK: - DND snooze fan-out

    @Test func dndSnoozeFansOutToAllWorkspacesWithoutEndSnooze() async {
        let service = makeService()
        service.addWorkspace(name: "Personal", token: "xoxp-A")
        service.addWorkspace(name: "Empresa", token: "xoxp-B")

        #expect(service.requestSlackDNDSnooze(minutes: 30))

        let sent = await waitUntil {
            self.transport.calls(token: "xoxp-A", containing: "dnd.setSnooze").count == 1
                && self.transport.calls(token: "xoxp-B", containing: "dnd.setSnooze").count == 1
        }
        #expect(sent)
        #expect(transport.calls(token: "xoxp-A", containing: "dnd.setSnooze").first?.body.contains("num_minutes=30") == true)
        // 6.3: endSnooze prohibido como ruta de release.
        #expect(transport.allCalls().allSatisfy { !$0.path.contains("dnd.endSnooze") })
    }

    // MARK: - Rate limit per-token (SlackAPIClient = única gate)

    @Test func rateLimitIsPerTokenNotGlobal() async {
        let service = makeService()
        service.addWorkspace(name: "Personal", token: "xoxp-A")
        service.addWorkspace(name: "Empresa", token: "xoxp-B")
        transport.rateLimitedTokens = ["xoxp-A"]

        // 1ª transición: A recibe 429 (SU gate registra 60s), B escribe ok.
        let first = await awaitSetStatus(service, text: "In a call")
        guard case .success = first else {
            Issue.record("expected aggregate success")
            return
        }
        #expect(transport.calls(token: "xoxp-A", containing: "users.profile.set").count == 1)
        #expect(transport.calls(token: "xoxp-B", containing: "users.profile.set").count == 1)
        let firstDiagnostics = await waitUntil { !self.diagnostics.isEmpty }
        #expect(firstDiagnostics)
        #expect(diagnostics.count == 1)
        #expect(diagnostics[0].code == .statusFailed)

        // 2ª transición DENTRO del deadline: B sale, A queda retenido por SU
        // gate (per-token) — ninguna petición nueva al transportista.
        let second = await awaitSetStatus(service, text: "In a call")
        guard case .success = second else {
            Issue.record("workspace B must not be blocked by A's 429")
            return
        }
        #expect(transport.calls(token: "xoxp-B", containing: "users.profile.set").count == 2)
        #expect(transport.calls(token: "xoxp-A", containing: "users.profile.set").count == 1)

        // Deadline vencido (reloj inyectable): A vuelve a emitir.
        clock.date = clock.date.addingTimeInterval(61)
        let third = await awaitSetStatus(service, text: "In a call")
        guard case .success = third else {
            Issue.record("expected success after the Retry-After deadline")
            return
        }
        #expect(transport.calls(token: "xoxp-A", containing: "users.profile.set").count == 2)
        #expect(transport.calls(token: "xoxp-B", containing: "users.profile.set").count == 3)
    }

    // MARK: - Remove workspace

    @Test func removedWorkspaceStopsReceivingPresence() async {
        let service = makeService()
        service.addWorkspace(name: "Personal", token: "xoxp-A")
        let empresa = service.addWorkspace(name: "Empresa", token: "xoxp-B")!

        _ = await awaitSetStatus(service, text: "In a call")
        #expect(transport.calls(token: "xoxp-A", containing: "users.profile.set").count == 1)
        #expect(transport.calls(token: "xoxp-B", containing: "users.profile.set").count == 1)

        service.removeWorkspace(id: empresa.id)

        _ = await awaitSetStatus(service, text: "In a call")
        #expect(transport.calls(token: "xoxp-A", containing: "users.profile.set").count == 2)
        #expect(transport.calls(token: "xoxp-B", containing: "users.profile.set").count == 1)
        #expect(service.workspaces.count == 1)
        #expect(service.workspaces[0].name == "Personal")
    }

    // MARK: - Save/restore por workspace

    @Test func saveAndRestoreFanOutPerWorkspaceWithManualOverrideRespected() async {
        let service = makeService()
        service.addWorkspace(name: "Personal", token: "xoxp-A")
        service.addWorkspace(name: "Empresa", token: "xoxp-B")
        transport.setManualProfile(
            ["status_text": "Lunch", "status_emoji": ":hamburger:", "status_expiration": 1_700_000_000],
            token: "xoxp-A"
        )
        transport.setManualProfile(
            ["status_text": "Focus", "status_emoji": ":large_blue_circle:", "status_expiration": 0],
            token: "xoxp-B"
        )

        let saved = await saveAndWait(service)
        #expect(saved?.statusText == "Lunch")

        _ = await awaitSetStatus(service, text: "In a call")
        #expect(service.focallySetStatus?.statusText == "In a call")

        // Cambio manual SOLO en B: el restore de B debe respetarlo.
        transport.setManualProfile(
            ["status_text": "Vacation", "status_emoji": ":palm_tree:", "status_expiration": 0],
            token: "xoxp-B"
        )

        let outcome = await restoreAndWait(service)
        #expect(outcome == .keptManualStatus)

        // A se restauró a SU snapshot ("Lunch"); B no recibió escritura
        // adicional tras el cambio manual (exactamente 1 profile.set: el setStatus).
        #expect(transport.profilePayloadOfLastSet(token: "xoxp-A")["status_text"] == "Lunch")
        #expect(transport.calls(token: "xoxp-B", containing: "users.profile.set").count == 1)
    }

    @Test func restClearSkipsWorkspacesWithoutConfirmedWrite() async {
        // round-5 P1-3: X fails BOTH its capture and its SET while Y succeeds
        // → the (old, global) writeOwnerStreak said the streak owned the
        // profile, so rest enqueued a fallback clear for X too and wiped the
        // USER's status on a workspace Focally never wrote. Ownership is per
        // workspace now: the rest clear only touches workspaces with a
        // confirmed write; Y restores normally.
        let service = makeService()
        service.addWorkspace(name: "X", token: "xoxp-X")
        service.addWorkspace(name: "Y", token: "xoxp-Y")
        transport.setManualProfile(
            ["status_text": "UserX", "status_emoji": ":x:", "status_expiration": 0],
            token: "xoxp-X"
        )
        transport.setManualProfile(
            ["status_text": "UserY", "status_emoji": ":y:", "status_expiration": 1_700_000_000],
            token: "xoxp-Y"
        )

        // The presence: X's capture fails (no snapshot stored) and X's SET
        // fails; Y captures and writes fine → aggregate success.
        transport.failingTokens = ["xoxp-X"]
        _ = await saveAndWait(service)
        let result = await awaitSetStatus(service, text: "In a call")
        guard case .success = result else {
            Issue.record("the healthy workspace must yield aggregate success")
            return
        }

        // X recovers — a buggy rest clear would now LAND there.
        transport.failingTokens = []
        _ = await restoreAndWait(service)

        // X: no rest clear may wipe the user's status where Focally never
        // confirmed a write — X's only SET is the failed "In a call" one.
        #expect(transport.setPayloads(token: "xoxp-X").count == 1)
        #expect(transport.setPayloads(token: "xoxp-X").contains { $0["status_text"] == "" } == false)

        // Y: Focally's write DID land there → the original is restored.
        #expect(transport.profilePayloadOfLastSet(token: "xoxp-Y")["status_text"] == "UserY")
    }

    @Test func aggregateRestoreOutcomePriority() {
        #expect(SlackService.aggregateRestoreOutcome([.restored]) == .restored)
        #expect(SlackService.aggregateRestoreOutcome([.restored, .clearedAsFallback]) == .clearedAsFallback)
        #expect(SlackService.aggregateRestoreOutcome([.keptManualStatus, .restored]) == .keptManualStatus)
        #expect(SlackService.aggregateRestoreOutcome([.unavailable]) == .unavailable)
        #expect(SlackService.aggregateRestoreOutcome([]) == .restored)
    }
}
