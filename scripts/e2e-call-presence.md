# E2E — Call presence on the owner's Mac

Reusable acceptance checklist for the call-presence pipeline (calendar gate →
corroboration → DND/Slack/focus effects → cleanup). **Run on the owner's Mac
only** — a real calendar event, real browser, real Slack workspace. Re-run
only when detector/presence code changed or a run failed.

## Preconditions (2 min)

1. Focally running, correct build: `pgrep -x Focally | xargs -I{} ps -p {} -o command=`
   and confirm `CFBundleShortVersionString`/`CFBundleVersion` of the RUNNING app
   match the build under test.
2. Slack connected (Settings → Integrations), Calendar access granted, Calls
   settings at defaults (`uncorroboratedBrowserCapture` unset → `.notice`).
3. Terminal ready with the trace command (run it BEFORE step 4; it is the
   exact triage command — non-secret codes only):

```bash
log show --last 15m --predicate 'subsystem CONTAINS[c] "focally"' --style compact | grep -iE 'call|presence|slack|dnd|capture'
```

## The run (~10 min)

**Step 1 — meeting presence with NO mic and NO camera.** Create a calendar
event titled `Focally E2E` starting **+2 min**, location or notes containing
`https://meet.google.com/...`. Do NOT join with mic or camera — stay muted
with camera off (or don't join at all).

- PASS: when the event starts, Focally applies meeting presence: Slack status
  set from the event, DND active (step 2 check). Trace shows `call.started`
  (or the calendar transition) + `slack.status:requested` + `dnd.activate:requested`.
- FAIL signature: nothing in trace → detector/calendar wiring; `slack.skipped:not_connected`
  → Slack auth.

**Step 2 — DND flag check (calendar meeting live).**

```bash
defaults read com.apple.controlcenter "NSStatusItem Visible FocusModes"
```

- PASS: prints `1`. (Key absent = no Focus active = FAIL.)

**Step 3 — corroboration from any browser.** Enable the mic from an arbitrary
browser/app on the Google Meet page (still in the same meeting).

- PASS: presence stays active and the displayed identity does NOT change to a
  bundle-derived name (calendar naming wins). No spurious `call.ended`.

**Step 4 — end the call and verify cleanup.** Let the event end (or end it
manually) and hang up. Within ~10 s:

- `defaults read com.apple.controlcenter "NSStatusItem Visible FocusModes"`
  → PASS: `0` (or key absent).
- In-app diagnostics: Settings → Calls shows `slack.clear:requested` (and
  `slack.status:requested` from the start). `slack.clear:failed` = FAIL
  (Slack side did not clear after retries).
- Trace from the command above: `call.ended`, restore/clear lines, no
  `sentinel.expired:quiet_window` while you were talking.

## Variant — full call mode without calendar (optional)

`defaults write app.focally.Focally uncorroboratedBrowserCapture -string call`
(then restart Focally for next-call config). Join a browser call with mic on,
no calendar event: expect full presence; hang up: expect the same cleanup as
step 4. Reset with `defaults delete app.focally.Focally uncorroboratedBrowserCapture`.

## Known-good notes

- Muted browser calls drop mic input entirely — that is why the calendar gate
  (step 1) exists; do not file a bug for step 3 detection while muted.
- Do not run `log show` over SSH to another Mac — it returns empty; run it
  locally on the machine running Focally.
- Diagnostics history is memory-only and bounded (50): read it during the run.
