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
        service.saveCurrentStatus { _ in } // no snapshot → restore no-ops later, irrelevant here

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

    // MARK: fix-presence-slack-state-loss — first write chains to the protocol capture

    @Test func firstStatusWriteWaitsForProtocolFetchAndDiscardsWhenPresenceEnds() async {
        // Task 3: with the REAL SlackService behind `PresenceSlackServicing`
        // (the empty protocol default that silently skipped the capture is
        // gone), the FIRST status write of a presence (1) is not issued until
        // the capture fetch's completion arrives, and (2) is discarded when
        // the presence ended before that completion.
        let transport = FakeSlackTransport()
        transport.setCurrentProfile(["ok": true, "profile": [
            "status_text": "Lunch", "status_emoji": ":hamburger:", "status_expiration": 1_700_000_000
        ]])
        var heldProfileGets: [(Data?, URLResponse?, Error?) -> Void] = []
        let service = SlackService(
            tokenForTesting: "xoxp-test",
            enabled: true,
            enabledDefaults: defaults,
            requestPerformer: { request, completion in
                // Fetch retrasado: users.profile.get completions are held
                // until the test releases them.
                if (request.url?.path ?? "").contains("users.profile.get") {
                    heldProfileGets.append(completion)
                } else {
                    transport.perform(request, completion: completion)
                }
            }
        )
        let coordinator = DefaultPresenceCoordinator(
            slackService: service, // the real service behind the protocol
            dndService: SlackRestoreDNDStub()
        )

        // --- Order: capture first, write only after its completion. ---
        coordinator.calendarSettingsUpdated(SlackCalendarSettings(
            showCalendarInSlack: true, titleDisplay: .showFullTitle,
            useEventEmojisForStatus: false, activateDNDForVideoCalls: false
        ))
        // The settings update alone runs an idle transition → clearStatus
        // (pre-existing semantics) — baseline the write count after it.
        let setsAfterSettingsUpdate = transport.profileSetCalls().count
        coordinator.calendarMeetingUpdated(makeMeeting(title: "Planning"))

        #expect(heldProfileGets.count == 1) // the capture fetch ran via the protocol
        #expect(transport.profileSetCalls().count == setsAfterSettingsUpdate) // the write must NOT race the fetch

        heldProfileGets[0](Self.profileGetPayloadData, Self.okResponse, nil)
        let wrote = await waitUntil { transport.profileSetCalls().count > setsAfterSettingsUpdate }
        #expect(wrote) // the write runs only once the completion arrives
        #expect(transport.profilePayload(of: transport.profileSetCalls().last!)["status_text"] == "Planning")

        // --- Discard: the presence ended before the completion arrived. ---
        coordinator.calendarMeetingUpdated(makeMeeting(id: "second", title: "Standup"))
        #expect(heldProfileGets.count == 2) // a new capture for the new presence
        let setsBeforeEnd = transport.profileSetCalls().count
        coordinator.calendarMeetingUpdated(nil) // presence ends while the fetch is still held
        await waitUntil { false } // drain ticks

        // fix review finding 1: idle with a pending capture — no snapshot was
        // captured and no overwrite happened, so applyIdle performs NO write
        // (neither the restore's clear fallback nor a direct clearStatus).
        #expect(transport.profileSetCalls().count == setsBeforeEnd)
        #expect(transport.profilePayload(of: transport.profileSetCalls().last!)["status_text"] == "Planning")

        heldProfileGets[1](Self.profileGetPayloadData, Self.okResponse, nil) // stale completion lands
        await waitUntil { false } // drain ticks

        // The stale write is discarded: the only NEW writes are the first
        // presence's write and the idle clear — "Standup" never lands.
        #expect(transport.profileSetCalls().count == setsBeforeEnd)
        #expect(!transport.profileSetCalls().contains { transport.profilePayload(of: $0)["status_text"] == "Standup" })
    }

    // MARK: fix review findings 1-4 — delta scenarios (capture races)

    @Test func callEndWhileFirstCapturePendingLeavesUserStatusIntact() async {
        // Delta scenario "Llamada termina mientras la primera captura sigue
        // pendiente": (1) applyIdle() does NOT clearStatus() (no snapshot
        // captured, no overwrite done), (2) the late capture response is
        // discarded, (3) the user's manual "Almuerzo" stays intact.
        let heldTransport = HeldGetTransport()
        let service = SlackService(
            tokenForTesting: "xoxp-test",
            enabled: true,
            enabledDefaults: defaults,
            requestPerformer: { heldTransport.perform($0, completion: $1) }
        )
        let coordinator = DefaultPresenceCoordinator(
            slackService: service,
            dndService: SlackRestoreDNDStub(),
            callSettingsProvider: {
                CallDetectionSettings(
                    callStatusEnabled: true,
                    callStatusMessage: "In a call",
                    enableDNDDuringCalls: false,
                    pauseFocusDuringCalls: false,
                    uncorroboratedBrowserCapture: .call
                )
            }
        )
        let zoom = CallClient(bundlePrefix: "us.zoom.xos", displayName: "Zoom", emoji: ":zoom:")

        // A call starts with the user's manual "Almuerzo" live; the capture
        // (users.profile.get) is issued and HELD — it has not responded.
        coordinator.callStarted(zoom)
        #expect(heldTransport.held.count == 1)

        // The call ends while the capture is still pending.
        coordinator.callEnded()
        await waitUntil { false } // drain ticks

        // (1) applyIdle() performed NO clear — no snapshot, no overwrite.
        #expect(heldTransport.slack.profileSetCalls().isEmpty)

        // (2) The late capture responds — discarded, nothing is written.
        heldTransport.release(0, profile: [
            "status_text": "Almuerzo", "status_emoji": ":hamburger:", "status_expiration": 1_700_000_000
        ])
        await waitUntil { false } // drain ticks

        // (3) "Almuerzo" is intact: no profile write ever landed.
        #expect(heldTransport.slack.profileSetCalls().isEmpty)
    }

    @Test func reapplyDuringFirstCaptureDoesNotPauseSyncAndChainsFirstWrite() async {
        // Delta scenario "Reaplicación durante la primera captura": (1) no
        // manual override is declared comparing against the empty baseline,
        // (2) the FIRST write happens after the original capture responds,
        // (3) the re-apply callback checks generation and discards the write
        // when the presence already ended.
        let heldTransport = HeldGetTransport()
        let service = SlackService(
            tokenForTesting: "xoxp-test",
            enabled: true,
            enabledDefaults: defaults,
            requestPerformer: { heldTransport.perform($0, completion: $1) }
        )
        let coordinator = DefaultPresenceCoordinator(
            slackService: service,
            dndService: SlackRestoreDNDStub()
        )
        coordinator.calendarSettingsUpdated(SlackCalendarSettings(
            showCalendarInSlack: true, titleDisplay: .showFullTitle,
            useEventEmojisForStatus: false, activateDNDForVideoCalls: false
        ))
        let setsAfterSettingsUpdate = heldTransport.slack.profileSetCalls().count
        coordinator.calendarMeetingUpdated(makeMeeting(title: "Planning"))
        #expect(heldTransport.held.count == 1) // the first capture is pending

        // (1) reapplyActivePresence() while the capture is pending: no
        // confirmation query against the empty baseline, no write.
        coordinator.reapplyActivePresence()
        #expect(heldTransport.held.count == 1)
        #expect(heldTransport.slack.profileSetCalls().count == setsAfterSettingsUpdate)

        // (2) The first write lands only after the ORIGINAL capture responds.
        heldTransport.release(0, profile: [
            "status_text": "Almuerzo", "status_emoji": ":hamburger:", "status_expiration": 1_700_000_000
        ])
        let wrote = await waitUntil { heldTransport.slack.profileSetCalls().count > setsAfterSettingsUpdate }
        #expect(wrote)
        let planningPayload = heldTransport.slack.profilePayload(of: heldTransport.slack.profileSetCalls().last!)
        #expect(planningPayload["status_text"] == "Planning")

        // A second re-apply (the write is real now) issues the confirmation
        // query, which is held.
        coordinator.reapplyActivePresence()
        #expect(heldTransport.held.count == 2)

        // (3) The presence ends while the confirmation query is in flight
        // (the restore path's fetch is held too, as GET #3). Releasing the
        // confirmation with a LIVE match must NOT re-write "Planning".
        coordinator.calendarMeetingUpdated(nil)
        #expect(heldTransport.held.count == 3) // the restore fetch
        heldTransport.release(1, profile: planningPayload)
        await waitUntil { false } // drain ticks
        let planningWrites = heldTransport.slack.profileSetCalls().filter {
            heldTransport.slack.profilePayload(of: $0)["status_text"] == "Planning"
        }
        #expect(planningWrites.count == 1) // the stale re-apply write was discarded

        // The restore then puts the user's "Almuerzo" back.
        heldTransport.release(2, profile: planningPayload)
        let restored = await waitUntil {
            guard let last = heldTransport.slack.profileSetCalls().last else { return false }
            return heldTransport.slack.profilePayload(of: last)["status_text"] == "Almuerzo"
        }
        #expect(restored)
    }

    @Test func lateCaptureOfEndedPresenceDoesNotOverwriteNewPresenceSnapshot() async {
        // Delta scenario "Capturas de dos presencias consecutivas responden
        // en orden invertido": A's late response must NOT overwrite the
        // snapshots saved by B; ending B restores B's snapshot, not A's.
        let heldTransport = HeldGetTransport()
        let service = SlackService(
            tokenForTesting: "xoxp-test",
            enabled: true,
            enabledDefaults: defaults,
            requestPerformer: { heldTransport.perform($0, completion: $1) }
        )
        let coordinator = DefaultPresenceCoordinator(
            slackService: service,
            dndService: SlackRestoreDNDStub()
        )
        coordinator.calendarSettingsUpdated(SlackCalendarSettings(
            showCalendarInSlack: true, titleDisplay: .showFullTitle,
            useEventEmojisForStatus: false, activateDNDForVideoCalls: false
        ))
        let setsAfterSettingsUpdate = heldTransport.slack.profileSetCalls().count

        // Presence A starts; its capture (GET #1) is issued and held.
        coordinator.calendarMeetingUpdated(makeMeeting(id: "a", title: "Planning"))
        #expect(heldTransport.held.count == 1)

        // A ends before its capture lands → nothing written.
        coordinator.calendarMeetingUpdated(nil)

        // Presence B starts; its capture (GET #2) is also held.
        coordinator.calendarMeetingUpdated(makeMeeting(id: "b", title: "Standup"))
        #expect(heldTransport.held.count == 2)

        // B's capture responds FIRST (the profile still holds the user's
        // pre-B status — no write ever landed): B's snapshot is saved and
        // B's write lands.
        heldTransport.release(1, profile: [
            "status_text": "UserStatusB", "status_emoji": ":b:", "status_expiration": 1_700_000_001
        ])
        let wrote = await waitUntil { heldTransport.slack.profileSetCalls().count > setsAfterSettingsUpdate }
        #expect(wrote)
        let standupPayload = heldTransport.slack.profilePayload(of: heldTransport.slack.profileSetCalls().last!)
        #expect(standupPayload["status_text"] == "Standup")

        // A's capture responds LATE (inverted order) — the generation check
        // runs BEFORE storing, so B's snapshots survive untouched.
        heldTransport.release(0, profile: [
            "status_text": "UserStatusA", "status_emoji": ":a:", "status_expiration": 1_700_000_000
        ])
        await waitUntil { false } // drain ticks

        // B ends → the live profile holds B's write → the restore fetch (GET #3).
        coordinator.calendarMeetingUpdated(nil)
        #expect(heldTransport.held.count == 3)
        heldTransport.release(2, profile: standupPayload)

        // B's snapshot is restored — NOT A's.
        let restored = await waitUntil {
            guard let last = heldTransport.slack.profileSetCalls().last else { return false }
            return heldTransport.slack.profilePayload(of: last)["status_text"] == "UserStatusB"
        }
        #expect(restored)
        #expect(!heldTransport.slack.profileSetCalls().contains {
            heldTransport.slack.profilePayload(of: $0)["status_text"] == "UserStatusA"
        })
    }

    @Test func calendarEndWithManualOverrideKeepsUserStatusIntact() async {
        // Delta scenario "Reunión de calendario termina con override manual
        // detectado": calendarMeetingUpdated(nil) must NOT reset the pause
        // indicator before applyIdle() runs — clearStatus() must not execute;
        // the user's manual status stays intact.
        let service = makeService()
        let coordinator = DefaultPresenceCoordinator(
            slackService: service,
            dndService: SlackRestoreDNDStub()
        )
        // The user's manual status before the meeting.
        transport.setCurrentProfile(["ok": true, "profile": [
            "status_text": "Almuerzo", "status_emoji": ":hamburger:", "status_expiration": 1_700_000_000
        ]])
        coordinator.calendarSettingsUpdated(SlackCalendarSettings(
            showCalendarInSlack: true, titleDisplay: .showFullTitle,
            useEventEmojisForStatus: false, activateDNDForVideoCalls: false
        ))
        let setsAfterSettingsUpdate = transport.profileSetCalls().count
        coordinator.calendarMeetingUpdated(makeMeeting(title: "Planning"))
        // The capture and the first write complete (pass-through transport).
        let wrote = await waitUntil { transport.profileSetCalls().count > setsAfterSettingsUpdate }
        #expect(wrote)
        #expect(transport.profilePayload(of: transport.profileSetCalls().last!)["status_text"] == "Planning")
        // The live profile now holds Focally's write.
        transport.setCurrentProfile([
            "ok": true, "profile": transport.profilePayload(of: transport.profileSetCalls().last!)
        ])

        // The user manually changes the status mid-meeting; a re-apply
        // detects the mismatch and pauses the sync.
        transport.setCurrentProfile(["ok": true, "profile": [
            "status_text": "Vacaciones", "status_emoji": ":palm_tree:", "status_expiration": 0
        ]])
        let getsBeforeReapply = transport.profileGetCalls().count
        coordinator.reapplyActivePresence()
        let confirmed = await waitUntil { transport.profileGetCalls().count > getsBeforeReapply }
        #expect(confirmed)
        await waitUntil { false } // drain: the mismatch → the pause lands

        // From here on (manual override detected) Slack must never be
        // written again — not on meeting end, not at all. The pre-write
        // clear during the first overwrite (capture → clear → set, snapshot
        // already saved) predates the override and is out of scope.
        let setsAfterOverride = transport.profileSetCalls().count

        // The meeting ends: the pause indicator survives INTO applyIdle —
        // no clear, no restore, the manual status stays.
        let setsBeforeEnd = transport.profileSetCalls().count
        coordinator.calendarMeetingUpdated(nil)
        await waitUntil { false }
        #expect(transport.profileSetCalls().count == setsBeforeEnd)
        #expect(!transport.profileSetCalls().dropFirst(setsAfterOverride).contains {
            transport.profilePayload(of: $0)["status_text"] == "" // clearStatus never ran
        })
    }

    // MARK: helpers

    private func makeMeeting(id: String = "meeting", title: String = "Planning") -> CalendarMeeting {
        CalendarMeeting(
            id: id,
            title: title,
            startTime: Date().addingTimeInterval(-300),
            endTime: Date().addingTimeInterval(3_600),
            isAllDay: false,
            hasVideoCall: false
        )
    }

    private static let profileGetURL = URL(string: "https://slack.com/api/users.profile.get")!

    private static var profileGetPayloadData: Data {
        let json: [String: Any] = ["ok": true, "profile": [
            "status_text": "Lunch", "status_emoji": ":hamburger:", "status_expiration": 1_700_000_000
        ]]
        return (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
    }

    private static var okResponse: HTTPURLResponse {
        HTTPURLResponse(url: profileGetURL, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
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

/// fix review findings 1-3 tests: transport whose `users.profile.get`
/// completions are HELD until the test releases them — deterministic capture
/// races (pending captures, late responses, inverted response order).
/// users.profile.set and every other path pass through to the real fake
/// transport.
private final class HeldGetTransport {
    let slack = FakeSlackTransport()
    private(set) var held: [(Data?, URLResponse?, Error?) -> Void] = []

    func perform(_ request: URLRequest, completion: @escaping (Data?, URLResponse?, Error?) -> Void) {
        if (request.url?.path ?? "").contains("users.profile.get") {
            held.append(completion)
        } else {
            slack.perform(request, completion: completion)
        }
    }

    /// Releases the n-th held users.profile.get with an `ok: true` response
    /// carrying the given profile.
    func release(_ index: Int, profile: [String: Any]) {
        var json: [String: Any] = ["ok": true]
        json["profile"] = profile
        let data = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
        let response = HTTPURLResponse(
            url: URL(string: "https://slack.com/api/users.profile.get")!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
        held[index](data, response, nil)
    }
}

/// fix-presence-slack-state-loss: minimal DND double for driving the real
/// SlackService through `DefaultPresenceCoordinator`'s protocol seam.
@MainActor
private final class SlackRestoreDNDStub: PresenceDNDServicing {
    var isDNDActive = false
    func activateDND() { isDNDActive = true }
    func deactivateDND() { isDNDActive = false }
}
