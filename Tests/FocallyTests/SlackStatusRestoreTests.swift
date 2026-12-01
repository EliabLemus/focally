import Foundation
import Testing
@testable import Focally

// Lane C (calendar-first-call-detection) — slack-presence-sync 6.1, 6.3, 6.5
// + call-reliability 4.4: save/restore status with check-before-restore,
// endSnooze prohibited as release, 100-char truncation, backup expiration,
// xoxp token validation, clearStatus retry.
// + slack-clear-fallback: restore failures fall back to clearStatus so a call
// status can never stay pinned after call.ended (v0.14.6 bug).

/// Request recorder + stub responder for `SlackService`'s test initializer.
/// Thread-safe (the transport closure runs on whatever thread the API client uses).
private final class FakeSlackTransport {
    struct Call {
        let path: String
        let body: String
    }

    private let lock = NSLock()
    private var calls: [Call] = []
    /// Number of leading calls per path that fail (transport error / ok:false).
    var failuresRemainingByPath: [String: Int] = [:]
    /// Number of leading users.profile.get calls that fail (ok:false) —
    /// slack-clear-fallback tests make the fetch fail.
    var profileGetFailuresRemaining = 0
    /// Fixed users.profile.get response (mutate mid-test for manual changes).
    var currentProfileJSON: [String: Any] = ["ok": true, "profile": ["status_text": "", "status_emoji": "", "status_expiration": 0]]

    private func json(for request: URLRequest) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        let path = request.url?.path ?? ""
        if path.contains("users.profile.get") {
            if profileGetFailuresRemaining > 0 {
                profileGetFailuresRemaining -= 1
                return ["ok": false, "error": "fetch_error"]
            }
            var json = currentProfileJSON
            json["ok"] = true
            return json
        }
        let remaining = failuresRemainingByPath[path] ?? 0
        if remaining > 0 {
            failuresRemainingByPath[path] = remaining - 1
            return ["ok": false, "error": "ratelimited"]
        }
        return ["ok": true]
    }

    func perform(_ request: URLRequest, completion: @escaping (Data?, URLResponse?, Error?) -> Void) {
        let call = Call(path: request.url?.path ?? "", body: String(data: request.httpBody ?? Data(), encoding: .utf8) ?? "")
        lock.lock()
        calls.append(call)
        lock.unlock()
        let json = json(for: request)
        let data = try? JSONSerialization.data(withJSONObject: json)
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        completion(data, response, nil)
    }

    func setFailuresRemaining(_ value: Int, path: String) {
        lock.lock()
        defer { lock.unlock() }
        failuresRemainingByPath[path] = value
    }

    func setCurrentProfile(_ json: [String: Any]) {
        lock.lock()
        defer { lock.unlock() }
        currentProfileJSON = json
    }

    func profileSetCalls() -> [Call] {
        lock.lock()
        defer { lock.unlock() }
        return calls.filter { $0.path.contains("users.profile.set") }
    }

    func profileGetCalls() -> [Call] {
        lock.lock()
        defer { lock.unlock() }
        return calls.filter { $0.path.contains("users.profile.get") }
    }

    func allCalls() -> [Call] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    /// Decodes the `profile=` JSON payload of a profile.set call.
    func profilePayload(of call: Call) -> [String: String] {
        for pair in call.body.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1)
            if parts.first == "profile",
               let raw = parts.last,
               let decoded = String(raw).removingPercentEncoding,
               let data = decoded.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
                return json
            }
        }
        return [:]
    }
}

@MainActor
final class SlackStatusRestoreTests {
    private let transport = FakeSlackTransport()
    private let defaults = UserDefaults(suiteName: "SlackStatusRestoreTests")!

    private func makeService(
        now: @escaping () -> Date = Date.init,
        clearStatusRetryDelay: @escaping (TimeInterval) async -> Void = { _ in }
    ) -> SlackService {
        SlackService(
            tokenForTesting: "***",
            enabled: true,
            enabledDefaults: defaults,
            requestPerformer: { [transport] request, completion in
                transport.perform(request, completion: completion)
            },
            now: now,
            clearStatusRetryDelay: clearStatusRetryDelay
        )
    }

    private func waitUntil(_ condition: @MainActor () -> Bool, maxTicks: Int = 300) async -> Bool {
        for _ in 0..<maxTicks {
            if condition() { return true }
            await Task.yield()
        }
        return condition()
    }

    // MARK: 6.5 — truncation & payload

    @Test func statusTextIsTruncatedToOneHundredChars() {
        #expect(SlackService.truncatedStatusText(String(repeating: "a", count: 150)).count == 100)
        #expect(SlackService.truncatedStatusText("short") == "short")
    }

    @Test func setStatusSendsTruncatedTextAndBackupExpiration() async {
        let fixedNow = Date(timeIntervalSince1970: 1_000_000)
        let service = makeService(now: { fixedNow })
        service.saveCurrentStatus() // no snapshot → restore no-ops later, irrelevant here

        await service.setStatusForTest(
            text: String(repeating: "x", count: 120),
            expirationTimestamp: 0 // past → backup expiration expected
        )

        let call = transport.profileSetCalls().last
        #expect(call != nil)
        let payload = transport.profilePayload(of: call!)
        #expect(payload["status_text"]?.count == 100)
        #expect(payload["status_expiration"] == "\(Int(fixedNow.timeIntervalSince1970) + SlackService.backupExpirationMarginSeconds)")
    }

    @Test func setStatusKeepsFutureExpiration() async {
        let fixedNow = Date(timeIntervalSince1970: 1_000_000)
        let service = makeService(now: { fixedNow })

        await service.setStatusForTest(text: "In a call", expirationTimestamp: 2_000_000)

        let payload = transport.profilePayload(of: transport.profileSetCalls().last!)
        #expect(payload["status_expiration"] == "2000000")
    }

    @Test func onlyUserTokensAreValid() {
        #expect(SlackService.isValidUserToken("xoxp-123"))
        #expect(!SlackService.isValidUserToken("xoxb-bot"))
        #expect(!SlackService.isValidUserToken("xoxs-"))
    }

    // MARK: 6.1 — save & restore

    @Test func manualStatusIsSavedAndRestoredAfterCall() async {
        let service = makeService()
        // User's own "Lunch" status before the call.
        transport.setCurrentProfile(["ok": true, "profile": [
            "status_text": "Lunch", "status_emoji": ":hamburger:", "status_expiration": 1_700_000_000
        ]])
        let saved = await saveAndWait(service)
        #expect(saved?.statusText == "Lunch")

        // Focally sets its call status.
        await service.setStatusForTest(text: "In a call", expirationTimestamp: 2_000_000)
        #expect(service.focallySetStatus?.statusText == "In a call")
        // The live profile now holds Focally's status (what setStatus actually sent).
        let focallyPayload = transport.profilePayload(of: transport.profileSetCalls().last!)
        transport.setCurrentProfile(["ok": true, "profile": focallyPayload])

        // Call ends: live profile still holds Focally's status → restore.
        let restored = await restoreAndWait(service)
        #expect(restored == .restored)
        let payload = transport.profilePayload(of: transport.profileSetCalls().last!)
        #expect(payload["status_text"] == "Lunch")
        #expect(payload["status_emoji"] == ":hamburger:")
        #expect(payload["status_expiration"] == "1700000000")
        // Success path: clearStatus is never invoked (no empty-text write).
        #expect(!transport.profileSetCalls().contains { transport.profilePayload(of: $0)["status_text"] == "" })
    }

    @Test func manualMidCallChangeIsNeverOverwritten() async {
        let service = makeService()
        transport.setCurrentProfile(["ok": true, "profile": [
            "status_text": "Lunch", "status_emoji": ":hamburger:", "status_expiration": 0
        ]])
        _ = await saveAndWait(service)

        await service.setStatusForTest(text: "In a call", expirationTimestamp: 2_000_000)

        // User manually changed their status mid-call.
        transport.setCurrentProfile(["ok": true, "profile": [
            "status_text": "Busy", "status_emoji": ":coffee:", "status_expiration": 0
        ]])

        let restored = await restoreAndWait(service)
        #expect(restored == .keptManualStatus)
        // No restore write AND no fallback clear happened after the manual change.
        #expect(transport.allCalls().last?.path.contains("users.profile.set") == false)
        #expect(!transport.profileSetCalls().contains { transport.profilePayload(of: $0)["status_text"] == "" })
    }

    // MARK: slack-clear-fallback — restore failures must never pin the call status

    @Test func restoreWithoutSnapshotFallsBackToClearStatusAndEmitsClearRequested() async {
        let service = makeService()
        var events: [CallPresenceEvent] = []
        service.callPresenceEventSink = { events.append($0) }

        // No saveCurrentStatus first — the snapshot is nil (v0.14.6 root cause:
        // the save failed silently at call start, restore used to abort quietly).
        let outcome = await restoreAndWait(service)

        #expect(outcome == .clearedAsFallback)
        #expect(await lastSetCallClearsStatus())
        #expect(await waitUntil { !events.isEmpty })
        #expect(events.contains(.slackClearRequested))
    }

    @Test func restoreWithFetchFailureTwiceRetriesThenFallsBackToClearStatus() async {
        let service = makeService(clearStatusRetryDelay: { _ in }) // zero the fetch-retry backoff
        var events: [CallPresenceEvent] = []
        service.callPresenceEventSink = { events.append($0) }

        // The user's status is saved before the failures begin.
        transport.setCurrentProfile(["ok": true, "profile": [
            "status_text": "Lunch", "status_emoji": ":hamburger:", "status_expiration": 0
        ]])
        _ = await saveAndWait(service)
        await service.setStatusForTest(text: "In a call", expirationTimestamp: 2_000_000)
        let getsBeforeRestore = transport.profileGetCalls().count

        // Both profile fetches during restore fail (one retry allowed).
        transport.profileGetFailuresRemaining = 2

        let outcome = await restoreAndWait(service)

        #expect(outcome == .clearedAsFallback)
        // Exactly one retry: two extra users.profile.get calls.
        #expect(transport.profileGetCalls().count == getsBeforeRestore + 2)
        #expect(await lastSetCallClearsStatus())
        #expect(await waitUntil { events.contains(.slackClearRequested) })
    }

    @Test func clearStatusEmitsRequestedAndFailedEventsWhenAllAttemptsFail() async {
        let service = makeService(clearStatusRetryDelay: { _ in }) // no real backoff sleep in tests
        var events: [CallPresenceEvent] = []
        service.callPresenceEventSink = { events.append($0) }
        transport.setFailuresRemaining(2, path: "/api/users.profile.set")

        service.clearStatus()
        _ = await waitUntil { transport.profileSetCalls().count == SlackService.clearStatusMaxAttempts }

        #expect(await waitUntil { events.contains(.slackClearFailed) })
        #expect(events.first == .slackClearRequested)
    }

    @Test func saveCurrentStatusFailureIsLoggedAsNilSnapshot() async {
        let service = makeService()
        transport.profileGetFailuresRemaining = 1

        // The fetch fails → snapshot is nil (asserted by outcome); the log line
        // is emitted in production (Slack category) — the nil snapshot is the
        // observable contract here.
        let saved = await saveAndWait(service)
        #expect(saved == nil)
        #expect(service.savedStatusSnapshot == nil)
    }

    // MARK: 6.3 — endSnooze prohibited as release

    @Test func disableSlackDNDDoesNotCallEndSnooze() async {
        let service = makeService()
        service.disableSlackDND()
        await waitUntil { false } // drain ticks
        #expect(transport.allCalls().isEmpty) // no network request at all
    }

    // MARK: 4.4 — clearStatus retry

    @Test func clearStatusRetriesOnceOnFailure() async {
        let service = makeService(clearStatusRetryDelay: { _ in }) // no real backoff sleep in tests
        transport.setFailuresRemaining(1, path: "/api/users.profile.set")

        service.clearStatus()
        let retried = await waitUntil { [transport] in
            transport.profileSetCalls().count >= 2
        }
        #expect(retried)
        #expect(transport.profileSetCalls().count == SlackService.clearStatusMaxAttempts)
        // The retry payload clears the status.
        let payload = transport.profilePayload(of: transport.profileSetCalls()[1])
        #expect(payload["status_text"] == "")
    }

    // MARK: helpers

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

    /// slack-clear-fallback: true once the last users.profile.set write is a
    /// clear (empty status text) — i.e. clearStatus actually ran.
    private func lastSetCallClearsStatus() async -> Bool {
        await waitUntil { [transport] in
            guard let last = transport.profileSetCalls().last else { return false }
            return transport.profilePayload(of: last)["status_text"] == ""
        }
    }
}

/// Test-only bridge: `setStatus`'s completion is optional but async tests want
/// to await it. Avoids duplicating the call in every test.
extension SlackService {
    @MainActor
    func setStatusForTest(text: String, expirationTimestamp: Int) async {
        await withCheckedContinuation { continuation in
            setStatus(text: text, expirationTimestamp: expirationTimestamp) { _ in
                continuation.resume()
            }
        }
    }
}
