# Adversarial review — frozen diffs v0.14.5 / v0.14.6 / v0.14.7

Challenger read of the shipped fixes, 2026-12-01, branch `docs/spec-closure`
(base main cd0efcc). Scope — the release diffs and their fix commits:

- v0.14.5 (3228466): 9298f90 unknown-capture fallback only considers input
  devices; 805779e running-state queried in input scope for duplex devices;
  6eefcd8 sentinel keyed on process-level input truth; d731645 DND shortcut
  fallback.
- v0.14.6 (ef4362c): 28a2038 sentinel keyed on input truth (VAD) + quiet
  window.
- v0.14.7 (153466c): c0651f0 restore falls back to clear, all exits logged.

Every claim re-derived from the current code, not from commit messages.

## Attack 1 — sentinel VAD rekey (28a2038): FINDING, FIXED (d749349)

The quiet belt (`applyingSentinelQuietBelt`, MediaDeviceCallDetector.swift:341-361)
keys the sentinel's expiry on a voice-activity probe whose default
(`firstInputDeviceVoiceDetected`, pre-fix) sampled **only the first input
device**. With attribution blocked (sentinel-only — e.g. TCC-blocked bundle
extraction) and the live capture on a second input device (headset while the
built-in mic stays silent), the probe reports "quiet" and the belt expires a
**live call after 20 s** → spurious `call.ended`, DND released, status
restored mid-call. Process-level input truth (`kAudioProcessPropertyIsRunningInput`)
is device-agnostic, so it cannot catch the wrong-device sample.

**Fix (same branch, d749349):** `anyInputDeviceVoiceDetected()` samples VAD
across ALL input devices (`true` = voice anywhere; `false` = at least one
VAD-capable device, none with voice; `nil` = belt skipped). Regression tests:
voice-on-second-device / quiet / unavailable in `UnknownCaptureSentinelTests`.

## Attack 2 — input-scope filtering (805779e, 9298f90): PASS

- `audioDeviceIDs()` keeps only devices with ≥1 input stream
  (MediaDeviceCallDetector.swift:608-618).
- `anyInputDeviceRunning()`: input-streams filter first, per-stream `'gone'`
  truth when the HAL supports it, and the device-level flag (scope-ignored on
  macOS 26) only counts with positive VAD (:838-865).
- Process loop trusts `kAudioProcessPropertyIsRunningInput` only (:750-773).
Output-only playback can no longer re-pin the sentinel — matches the
owner-confirmed v0.14.5 failure mode the fixes targeted.

## Attack 3 — nested retry stacks, bounded worst-case wait: PASS

The end-of-call stack can nest three retry layers; worst case is bounded and
there is no retry amplification:

- `SlackStatusService.postForm` → `SlackAPIClient.perform` is the **callback
  gateway**: a 429-blocked method fails FAST with `rateLimited` (no sleep —
  SlackAPIClient.swift:114-119). Sleeping only exists in `performAsync`
  (≤ one automatic retry, :143-163), which no production status path uses.
- `restoreSavedStatus`: 1 profile-fetch retry after 2 s
  (`restoreFetchRetryDelaySeconds`, SlackService.swift:388-437), then falls
  back to clear.
- `clearStatus`: 2 attempts, 2 s backoff (SlackService.swift:264-340).

Worst case (total network black hole): 2 s + 2 s + 4 sequential HTTP requests
bounded by URLSession's 60 s default timeout ≈ **~4 minutes**, then
`slack.clear:failed` — a hard terminal state, no loop. DND release retries are
bounded by the fixed schedule [5, 10, 20] s (DNDReliabilityService.swift:54).

## Attack 4 — fallback-to-clear exits (c0651f0): PASS (+ FINDING, FIXED)

All restore exits are logged and non-mismatch failures fall back to clear
(SlackService.swift:400-483): no snapshot → clear; fetch failed twice → clear;
restore write failed → clear; manual mismatch → keep (never cleared); no
token → `unavailable` (status self-cleans via `status_expiration`, 6.5).
`clearStatus` emits `slack.clear:requested` on attempt 1 and
`slack.clear:failed` after attempts exhaust.

**Finding F-2 (DND side, FIXED 2256196):** `verify()`'s
`didEscalateCurrentTransition` guard silently returned when the shortcut-first
release "succeeded" (exit 0) while the Control Center still showed Focus
active — a no-op shortcut orphaned owned DND with **zero retries**, bypassing
the 4.1 machinery that only triggered on thrown errors. The mismatch now
schedules the release-retry loop (DNDReliabilityService.swift:307-315).

**Finding F-3 (Lane C, calendar task 6.4 launch half, FIXED 2256196):**
ownership was in-memory only; a crash/kill during a call left Focally-owned
DND on with no launch scan (the "later call/launch to reconcile" promised at
DNDReliabilityService.swift:194-196 did not exist). Closed with the persisted
`FocallyOwnedSystemDND` marker + `reconcileOwnedSystemDNDAtLaunch` — the
user's manual Focus never sets the marker and is never touched.

## Info-level (no action)

- `recordRateLimit` honors the server's `Retry-After` verbatim
  (`max(1, retryAfter)`) — a hostile/garbage header can block a method for an
  arbitrary time; server-controlled and spec-mandated ("esperar los segundos
  indicados"). SlackAPIClientTests cover 429+Retry-After→single retry.
- `capturingBundleIdentifiers` retries with `usleep(20_000)` ×3 on MainActor
  (≤60 ms main-thread block per evaluation; pre-existing v0.11 behavior).
- `MediaDeviceListening.isDeviceRunning` has no production callers (leftover
  protocol surface from the pre-0.14 path).
- `clearStatus` with no token emits `slack.clear:requested` but no failure
  code (guards log only) — consistent with the documented
  "requested, never applied" convention (Logger.swift:9).
- Known residual (documented, accepted): crash during a call that paused a
  restored session whose mode has system DND disabled — the restored session
  makes the launch reconcile skip, so the call's DND residue stays until the
  next call/launch. Rarest of tails; not worth mode-aware logic.

## Judge

- Build: `xcodebuild build -scheme Focally -destination 'platform=macOS'` →
  exit 0 (after d749349 + 2256196).
- Full suite: `xcodebuild test -project Focally.xcodeproj -scheme Focally
  -destination 'platform=macOS'` → exit 0 — `** TEST SUCCEEDED **`,
  "Test run with 195 tests in 17 suites passed" (2026-12-01, 15:10 CST;
  187 baseline + 8 tests added by this closure's two fix commits).
