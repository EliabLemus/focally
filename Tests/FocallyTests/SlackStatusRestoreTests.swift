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
        await waitUntil { false } // round-2 R2: drain so the first SET settles

        // --- B replaces A (same streak): confirmation path, NO re-capture. ---
        coordinator.calendarMeetingUpdated(makeMeeting(id: "second", title: "Standup"))
        #expect(heldProfileGets.count == 2) // the re-apply confirmation, not a new capture
        let setsBeforeEnd = transport.profileSetCalls().count
        // round-2 R1b: real rest while the confirmation is in flight — the
        // stale confirmation is discarded when it lands, and the streak's
        // single restore is issued (its fetch is held as GET #3).
        coordinator.calendarMeetingUpdated(nil)
        #expect(heldProfileGets.count == 3) // the streak's restore fetch
        #expect(transport.profileSetCalls().count == setsBeforeEnd) // idle wrote nothing yet
        #expect(transport.profilePayload(of: transport.profileSetCalls().last!)["status_text"] == "Planning")

        heldProfileGets[1](Self.profileGetPayloadData, Self.okResponse, nil) // stale confirmation lands
        await waitUntil { false } // drain ticks

        // The stale re-apply write is discarded — "Standup" never lands.
        #expect(transport.profileSetCalls().count == setsBeforeEnd)
        #expect(!transport.profileSetCalls().contains { transport.profilePayload(of: $0)["status_text"] == "Standup" })

        // round-2 R1b: releasing the restore fetch with the LIVE "Planning"
        // write restores the user's ORIGINAL "Lunch" — the pre-STREAK
        // status, never an intermediate one.
        let planningPayload = transport.profilePayload(of: transport.profileSetCalls().last!)
        heldProfileGets[2](Self.profileGetData(profile: planningPayload), Self.okResponse, nil)
        let restored = await waitUntil {
            guard let last = transport.profileSetCalls().last else { return false }
            return transport.profilePayload(of: last)["status_text"] == "Lunch"
        }
        #expect(restored)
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
        await waitUntil { false } // round-2 R2: drain so the first SET settles before the re-apply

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
        await waitUntil { false } // round-2 R2: drain so the first SET settles before the re-apply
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

    // MARK: round-2 — residual P1 sub-cases (R1a/R1b/R2/R3/R4)

    @Test func lateCaptureAfterStreakEndIsDiscardedBeforeStoring() async {
        // round-2 R1a: a capture whose requesting streak ended before the
        // response landed is discarded BEFORE storing — no snapshot is
        // saved, no write runs. The next streak captures normally.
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

        // Streak 1: the capture (GET #1) is issued and held; the streak ends
        // before it responds (no write ever ran).
        coordinator.calendarMeetingUpdated(makeMeeting(title: "Planning"))
        #expect(heldTransport.held.count == 1)
        coordinator.calendarMeetingUpdated(nil) // real rest, capture pending
        await waitUntil { false } // drain ticks

        // The late capture response lands — discarded: the requesting
        // streak is gone (generation at REQUEST time, not only "no newer
        // capture started").
        heldTransport.release(0, profile: [
            "status_text": "Almuerzo", "status_emoji": ":hamburger:", "status_expiration": 1_700_000_000
        ])
        await waitUntil { false } // drain ticks
        #expect(heldTransport.slack.profileSetCalls().count == setsAfterSettingsUpdate) // no write
        #expect(service.savedStatusSnapshot == nil) // round-2 R1a: NOT stored

        // Full sequence: the next streak captures and restores normally.
        coordinator.calendarMeetingUpdated(makeMeeting(id: "next", title: "Standup"))
        #expect(heldTransport.held.count == 2)
        heldTransport.release(1, profile: [
            "status_text": "UserOriginal", "status_emoji": ":u:", "status_expiration": 1_700_000_002
        ])
        let wrote = await waitUntil { heldTransport.slack.profileSetCalls().count > setsAfterSettingsUpdate }
        #expect(wrote)
        #expect(heldTransport.slack.profilePayload(of: heldTransport.slack.profileSetCalls().last!)["status_text"] == "Standup")
        await waitUntil { false } // drain: the SET settles
        let standupPayload = heldTransport.slack.profilePayload(of: heldTransport.slack.profileSetCalls().last!)
        coordinator.calendarMeetingUpdated(nil) // real rest
        #expect(heldTransport.held.count == 3) // the restore fetch
        heldTransport.release(2, profile: standupPayload)
        let restored = await waitUntil {
            guard let last = heldTransport.slack.profileSetCalls().last else { return false }
            return heldTransport.slack.profilePayload(of: last)["status_text"] == "UserOriginal"
        }
        #expect(restored)
    }

    @Test func consecutivePresencesReuseTheStreakStartSnapshotAtRealRest() async {
        // round-2 R1b: A writes "Planning", B replaces A inside the SAME
        // streak (calendar→calendar). At real rest the ORIGINAL user status
        // ("Lunch") is restored — not an intermediate. No re-capture happens
        // between A and B: the streak-start capture is reused.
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

        // Streak start: capture (GET #1) → the user's "Lunch"; A writes.
        coordinator.calendarMeetingUpdated(makeMeeting(id: "a", title: "Planning"))
        #expect(heldTransport.held.count == 1)
        heldTransport.release(0, profile: [
            "status_text": "Lunch", "status_emoji": ":hamburger:", "status_expiration": 1_700_000_000
        ])
        let wrote = await waitUntil { heldTransport.slack.profileSetCalls().count > setsAfterSettingsUpdate }
        #expect(wrote)
        await waitUntil { false } // drain: the SET settles
        let planningPayload = heldTransport.slack.profilePayload(of: heldTransport.slack.profileSetCalls().last!)
        #expect(planningPayload["status_text"] == "Planning")

        // B replaces A: confirmation path — NO new capture (GET #2 is the
        // confirm; the live profile still holds A's write).
        coordinator.calendarMeetingUpdated(makeMeeting(id: "b", title: "Standup"))
        #expect(heldTransport.held.count == 2)
        heldTransport.release(1, profile: planningPayload)
        let wroteB = await waitUntil { heldTransport.slack.profileSetCalls().count > setsAfterSettingsUpdate + 1 }
        #expect(wroteB)
        await waitUntil { false } // drain: B's SET settles (the reference becomes B's write)
        let standupPayload = heldTransport.slack.profilePayload(of: heldTransport.slack.profileSetCalls().last!)
        #expect(standupPayload["status_text"] == "Standup")

        // Real rest: ONE restore, of the streak-START snapshot ("Lunch").
        coordinator.calendarMeetingUpdated(nil)
        #expect(heldTransport.held.count == 3)
        heldTransport.release(2, profile: standupPayload)
        let restored = await waitUntil {
            guard let last = heldTransport.slack.profileSetCalls().last else { return false }
            return heldTransport.slack.profilePayload(of: last)["status_text"] == "Lunch"
        }
        #expect(restored)
    }

    @Test func reapplyDuringFirstSetDoesNotConfirmAndFailedConfirmDoesNotPause() async {
        // round-2 R2: (1) a re-apply while the streak's FIRST SET is in
        // flight issues NO confirmation (the pre-write profile would declare
        // a false manual override) — the write is queued and runs once the
        // SET settles. (2) A FAILED confirmation GET does NOT pause the
        // sync — the next re-apply retries it. (3) At rest the streak-start
        // snapshot is restored (a false pause would leave it pinned).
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
        // Enable SET-holding AFTER the idle clear ran (it must pass through,
        // or the held indices would count the clear as the first SET).
        heldTransport.holdSets = true // keep the first status SET in flight

        // Streak start: capture → "Lunch"; the first write's SET is HELD.
        coordinator.calendarMeetingUpdated(makeMeeting(title: "Planning"))
        #expect(heldTransport.held.count == 1)
        heldTransport.release(0, profile: [
            "status_text": "Lunch", "status_emoji": ":hamburger:", "status_expiration": 1_700_000_000
        ])
        let setInFlight = await waitUntil { heldTransport.heldSets.count == 1 }
        #expect(setInFlight)
        let setsWhileInFlight = heldTransport.slack.profileSetCalls().count

        // (1) re-apply while the SET is in flight: NO confirmation fetch,
        // no second write — the write is queued for after the SET settles.
        coordinator.reapplyActivePresence()
        await waitUntil { false } // drain ticks
        #expect(heldTransport.held.count == 1)
        #expect(heldTransport.slack.profileSetCalls().count == setsWhileInFlight)

        // The SET settles → the queued re-apply write runs.
        heldTransport.holdSets = false // later SETs pass through
        heldTransport.releaseSet(0)
        let queuedRan = await waitUntil { heldTransport.slack.profileSetCalls().count > setsWhileInFlight }
        #expect(queuedRan)
        await waitUntil { false } // drain: the queued write's SET settles
        let planningPayload = heldTransport.slack.profilePayload(of: heldTransport.slack.profileSetCalls().last!)
        #expect(planningPayload["status_text"] == "Planning")

        // (2) the next re-apply confirms; the GET FAILS (ok: false) →
        // unverified: no write, NO pause.
        coordinator.reapplyActivePresence()
        #expect(heldTransport.held.count == 2)
        let setsBeforeFailedConfirm = heldTransport.slack.profileSetCalls().count
        heldTransport.releaseFailure(1)
        await waitUntil { false } // drain: the unverified result lands
        #expect(heldTransport.slack.profileSetCalls().count == setsBeforeFailedConfirm)

        // (3) NOT paused: a re-apply confirms AGAIN and (live match) writes.
        coordinator.reapplyActivePresence()
        #expect(heldTransport.held.count == 3)
        heldTransport.release(2, profile: planningPayload)
        let rewrote = await waitUntil { heldTransport.slack.profileSetCalls().count > setsBeforeFailedConfirm }
        #expect(rewrote)

        // (4) real rest: the ORIGINAL "Lunch" is restored (a pause from the
        // failed confirmation would have left "Planning" pinned).
        coordinator.calendarMeetingUpdated(nil)
        #expect(heldTransport.held.count == 4)
        heldTransport.release(3, profile: planningPayload)
        let restored = await waitUntil {
            guard let last = heldTransport.slack.profileSetCalls().last else { return false }
            return heldTransport.slack.profilePayload(of: last)["status_text"] == "Lunch"
        }
        #expect(restored)
    }

    @Test func staleRestoreFetchDoesNotOverwriteNewerPresenceWrite() async {
        // round-2 R3: streak 1 ends with its restore fetch PENDING; streak 2
        // starts, captures and writes. The stale fetch responds LAST,
        // observing streak 2's status — the comparison runs against the
        // reference captured at restore START (streak 1's write), so the
        // restore is discarded and streak 2's status survives untouched.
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
        coordinator.calendarSettingsUpdated(SlackCalendarSettings(
            showCalendarInSlack: true, titleDisplay: .showFullTitle,
            useEventEmojisForStatus: false, activateDNDForVideoCalls: false
        ))
        let setsAfterSettingsUpdate = heldTransport.slack.profileSetCalls().count

        // Streak 1 (a call): capture "Lunch" → write "In a call".
        coordinator.callStarted(zoom)
        #expect(heldTransport.held.count == 1)
        heldTransport.release(0, profile: [
            "status_text": "Lunch", "status_emoji": ":hamburger:", "status_expiration": 1_700_000_000
        ])
        let wrote = await waitUntil { heldTransport.slack.profileSetCalls().count > setsAfterSettingsUpdate }
        #expect(wrote)
        await waitUntil { false } // drain: the SET settles
        let callPayload = heldTransport.slack.profilePayload(of: heldTransport.slack.profileSetCalls().last!)
        #expect(callPayload["status_text"] == "In a call")

        // Streak 1 ends — the restore fetch (GET #2) is issued and HELD.
        coordinator.callEnded()
        #expect(heldTransport.held.count == 2)

        // Streak 2 (a meeting) starts while that restore is pending:
        // capture (GET #3) → "UserOriginalB"; write "Standup".
        coordinator.calendarMeetingUpdated(makeMeeting(title: "Standup"))
        #expect(heldTransport.held.count == 3)
        heldTransport.release(2, profile: [
            "status_text": "UserOriginalB", "status_emoji": ":b:", "status_expiration": 1_700_000_001
        ])
        let wrote2 = await waitUntil { heldTransport.slack.profileSetCalls().count > setsAfterSettingsUpdate + 1 }
        #expect(wrote2)
        await waitUntil { false } // drain: the SET settles
        let standupPayload = heldTransport.slack.profilePayload(of: heldTransport.slack.profileSetCalls().last!)
        #expect(standupPayload["status_text"] == "Standup")
        let setsAfterStreak2Write = heldTransport.slack.profileSetCalls().count

        // The STALE restore fetch of streak 1 responds LAST, observing
        // streak 2's live status. OLD code compared against the CURRENT
        // reference (streak 2's write) → match → the restore overwrote
        // streak 2. round-2 R3: the reference was captured at restore start
        // (streak 1's "In a call") → mismatch → keep streak 2's status.
        heldTransport.release(1, profile: standupPayload)
        await waitUntil { false } // drain: the stale outcome lands
        #expect(heldTransport.slack.profileSetCalls().count == setsAfterStreak2Write) // NO write

        // Full sequence: streak 2 ends and restores ITS streak-start
        // snapshot ("UserOriginalB").
        coordinator.calendarMeetingUpdated(nil)
        #expect(heldTransport.held.count == 4)
        heldTransport.release(3, profile: standupPayload)
        let restored = await waitUntil {
            guard let last = heldTransport.slack.profileSetCalls().last else { return false }
            return heldTransport.slack.profilePayload(of: last)["status_text"] == "UserOriginalB"
        }
        #expect(restored)
    }

    @Test func meetingIDChangeUnderWinningCallDoesNotRecaptureOrRestore() async {
        // round-2 R4: a winning call with the sync PAUSED (manual change
        // detected). A meeting appearing/disappearing must NOT reset the
        // streak state: no re-capture (no GET), no restore, no write — the
        // manual status survives.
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

        // The call: capture "Lunch" → write "In a call".
        coordinator.callStarted(zoom)
        #expect(heldTransport.held.count == 1)
        heldTransport.release(0, profile: [
            "status_text": "Lunch", "status_emoji": ":hamburger:", "status_expiration": 1_700_000_000
        ])
        let wrote = await waitUntil { !heldTransport.slack.profileSetCalls().isEmpty }
        #expect(wrote)
        await waitUntil { false } // drain: the SET settles

        // The user sets a manual status; a re-apply detects the mismatch
        // and pauses the sync.
        coordinator.reapplyActivePresence()
        #expect(heldTransport.held.count == 2) // the confirmation GET
        heldTransport.release(1, profile: [
            "status_text": "Busy", "status_emoji": ":coffee:", "status_expiration": 0
        ])
        await waitUntil { false } // drain: the pause lands

        let getsBeforeMeetingChurn = heldTransport.held.count
        let setsBeforeMeetingChurn = heldTransport.slack.profileSetCalls().count

        // A meeting appears while the SAME call keeps winning: no reset, no
        // re-capture, no confirmation, no write.
        coordinator.calendarMeetingUpdated(makeMeeting(title: "Planning"))
        #expect(heldTransport.held.count == getsBeforeMeetingChurn) // absence of GET
        #expect(heldTransport.slack.profileSetCalls().count == setsBeforeMeetingChurn) // absence of write

        // ...and disappears.
        coordinator.calendarMeetingUpdated(nil)
        #expect(heldTransport.held.count == getsBeforeMeetingChurn)
        #expect(heldTransport.slack.profileSetCalls().count == setsBeforeMeetingChurn)

        // The call ends with the pause still active: no restore fetch, no
        // write — the manual status stays.
        coordinator.callEnded()
        await waitUntil { false } // drain
        #expect(heldTransport.held.count == getsBeforeMeetingChurn) // absence of restore GET
        #expect(heldTransport.slack.profileSetCalls().count == setsBeforeMeetingChurn) // absence of write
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

    /// round-2: GET response mirroring a profile.set payload (the live
    /// profile holds exactly what Focally wrote).
    private static func profileGetData(profile: [String: String]) -> Data {
        let json: [String: Any] = ["ok": true, "profile": profile]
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
    /// round-2 R2: optionally hold users.profile.set completions too, so a
    /// status SET can be kept deterministically in flight.
    var holdSets = false
    private(set) var heldSets: [(Data?, URLResponse?, Error?) -> Void] = []

    func perform(_ request: URLRequest, completion: @escaping (Data?, URLResponse?, Error?) -> Void) {
        let path = request.url?.path ?? ""
        if path.contains("users.profile.get") {
            held.append(completion)
        } else if holdSets, path.contains("users.profile.set") {
            heldSets.append(completion)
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
        held[index](data, Self.okResponse, nil)
    }

    /// round-2 R2: releases the n-th held users.profile.get with `ok: false`
    /// — the fetch fails (nil snapshot / unverified liveness).
    func releaseFailure(_ index: Int) {
        let json: [String: Any] = ["ok": false, "error": "fetch_error"]
        let data = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
        held[index](data, Self.okResponse, nil)
    }

    /// round-2 R2: releases the n-th held users.profile.set with `ok: true`.
    func releaseSet(_ index: Int) {
        let data = (try? JSONSerialization.data(withJSONObject: ["ok": true])) ?? Data()
        heldSets[index](data, Self.okResponse, nil)
    }

    private static var okResponse: HTTPURLResponse {
        HTTPURLResponse(
            url: URL(string: "https://slack.com/api/users.profile.get")!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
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
