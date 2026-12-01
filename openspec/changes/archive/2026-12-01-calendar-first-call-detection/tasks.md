# Tasks: calendar-first-call-detection

**Estado: SHIPPED (v0.14.0 → v0.14.7) y cerrado (2026-12-01, rama `docs/spec-closure`).** Cada checkbox cita la versión que lo shipeó y el símbolo real archivo:línea. Historia multi-lane: `multiagent.md`.

Verificación canónica: `xcodegen generate` tras crear/borrar archivos, luego `xcodebuild build -scheme Focally -destination 'platform=macOS'` y `xcodebuild test -scheme Focally -destination 'platform=macOS'`. Sin `-quiet` (con -quiet un build exitoso no imprime nada).

## 1. Calendario como fuente de verdad

- [x] 1.1 (v0.14.0) `CalendarEventAnalyzer.searchableText` + `isVideoCall` — `CalendarEventAnalyzer.swift:26-49`. **Corrección (reconciliación 2026-12-01): `EKEvent.conferenceUrl` es iOS-only** (no existe en el SDK de macOS — verificado); la señal real en macOS es `structuredLocation?.title` + `event.url` + `location` + `notes` (así lo implementa `searchableText`). Tests: `CalendarEventAnalyzerTests`.
- [x] 1.2 (v0.14.0) `CalendarEventAnalyzer.conferencePlatform(for:)` con `platformByHost` (Meet/Zoom/Teams/Webex; nil → `:phone:`) — `CalendarEventAnalyzer.swift:17-22, 55-69`. Tests de derivación por host incl. caso nil.
- [x] 1.3 (v0.14.0) `CalendarEventAnalyzer.fetchWindow` extiende −24 h — `CalendarEventAnalyzer.swift:71-78`, consumido por `CalendarSlackIntegrationService.fetchTodayEvents` — `CalendarSlackIntegrationService.swift:310-315`.
- [x] 1.4 (v0.14.0) gate calendario: `PresenceCoordinator.calendarMeetingUpdated` → `applyWinningPresence` → `applyCalendarMeeting` (presencia + DND en videollamada SIN captura) — `PresenceCoordinator.swift:321-327, 430-444, 538-576`. Tests: `CallPresenceCoordinatorTests`.

## 2. Detector corroborante

- [x] 2.1 (v0.14.0) decisión booleana: `CaptureSnapshot(anyInput/anyOutputNative/cameraRunning/clients)` — `MediaCaptureSignal.swift:6-16`; `MediaDeviceCallDetector.currentSnapshot()` — `MediaDeviceCallDetector.swift:428-440`; `CallClientCatalog` solo naming — `CallClient.swift:14-33`. Tests: `MediaDeviceCallDetectorTests`.
- [x] 2.2 (v0.14.0) exclusión explícita: `CallClientCatalog.systemCaptureHelpers` (CoreSpeech, assistantd, universalaccessd, controlcenter, audiomxd) + PID propio vía `CallProcessAttributor(ownBundleIdentifier:)` — `CallClient.swift:38-44`, `OnItFocusApp.swift:64-70`. El prefijo `com.apple.` ya no decide (Safari/FaceTime corroboran).
- [x] 2.3 (v0.14.0 + refuerzo v0.14.5 6eefcd8) lista vacía transitoria = error de query: retry 3×20 ms + `fallbackClients(queryFailed:anyInputDeviceRunning:)` — `MediaDeviceCallDetector.swift:726-748, 822-825`. **Reconciliación v0.14.5-6: el sentinela `unknown.capture` se keyed a verdad de input a nivel PROCESO** (`kAudioProcessPropertyIsRunningInput` — :750-773) y en v0.14.6 ganó cinturón de silencio VAD de 20 s (`applyingSentinelQuietBelt` — :341-361; cierre 2026-12-01: el sampleo VAD cubre TODOS los dispositivos de input, `anyInputDeviceVoiceDetected()` — :886-908).
- [x] 2.4 (v0.14.0) cancel real de `pendingEndID` en la rama else de `evaluate()` — `MediaDeviceCallDetector.swift:316-326`.
- [x] 2.5 (v0.14.0) heartbeat 4 s SOLO con `isCallActive` — `MediaDeviceCallDetector.swift:125, 399-424`; costo idle cero (sin timers). Tests: `UnknownCaptureSentinelTests` (huérfana desarmada ≤2 ciclos).
- [x] 2.6 (v0.14.0) corroborantes extra: `outputBundleProbe` → `kAudioProcessPropertyIsRunningOutput` en nativas confiables + cámara global CMIO (`anyCameraRunning`) — `MediaDeviceCallDetector.swift:431-440, 475-487`.
- [x] 2.7 (v0.14.0) ídem 2.2 — lista explícita `CallClient.swift:38-44`; FaceTime corrobora, CoreSpeech no.

## 3. Modo aviso para captura sin reunión

- [x] 3.1 (v0.14.0) `CallDetectionSettings.presenceMode(forBundlePrefix:setting:)` con `trustedNativePrefixes` siempre `.call` — `CallClient.swift:46-63`, consumido en `PresenceCoordinator.swift:346-353`.
- [x] 3.2 (v0.14.0) rama notice: presencia suave sin DND/pausa/status — `PresenceCoordinator.callStarted` — `PresenceCoordinator.swift:342-354` + `callEnded` limpia aviso — :379-389.
- [x] 3.3 (v0.14.0) picker en settings — `calls_capture_mode_notice` / `calls_capture_mode_notice_help` — `CallDetectionSettingsView.swift` + `en.lproj/Localizable.strings:352-354` (es/pt equivalentes).

## 4. Confiabilidad (call-reliability)

- [x] 4.0 (movida a slack-presence-sync: tasks 6.1–6.6 — ver abajo)
- [x] 4.1 (v0.14.0) `DNDReliabilityService` backoff [5, 10, 20] s en release fallido; `ownsSystemDND` retenido hasta verificación positiva — `DNDReliabilityService.swift:53-54, 160-198`. Test: `failedDeactivationRetriesWithBackoffUntilVerified`. **Cierre 2026-12-01: release silencioso sin efecto (shortcut exit-0 pero Focus sigue ON) también agenda los reintentos** (`verify()` mismatch guard — :300-325).
- [x] 4.2 (v0.14.0) ledger de ownership: externo registrado y jamás liberado, huérfano propio reutilizado — `DNDReliabilityService.swift:208-229`, `PresenceCoordinator.applySystemDND` — `PresenceCoordinator.swift:578-603`. Tests: `externalDNDIsNeverReleasedOrClaimed`, `orphanedOwnershipIsReusedNotDuplicated`.
- [x] 4.3 (v0.14.0) cleanup síncrono ≤3 s/op en terminate durante llamada — `DNDReliabilityService.performSynchronousDeactivationCleanup` :231-253, `PresenceCoordinator.callDetectionCleanupOnTerminate` — `PresenceCoordinator.swift:407-419`, `OnItFocusApp.applicationWillTerminate` — `OnItFocusApp.swift:706-719`.
- [x] 4.4 (v0.14.0 + fallback v0.14.7) `clearStatus()` reintenta (2 intentos, backoff 2 s) — `SlackService.swift:264-340`; `reapplyActivePresence()` en reconexión mid-session y launch — `OnItFocusApp.swift:114-118`, `PresenceCoordinator.swift:335-338`.

## 5. E2E única y reutilizable

- [x] 5.1 (cierre 2026-12-01, esta rama) checklist reutilizable en `scripts/e2e-call-presence.md` — evento de calendario +2 min con link meet.google.com, mute y sin cámara → presencia de reunión; captura de navegador → corroboración sin cambio de nombre; fin → DND liberado + `slack.clear:requested` en diagnóstico in-app; incluye el comando `log show` exacto. E2E del owner 2026-12-01 (v0.14.5–0.14.7) validó la ruta real.
- [x] 5.2 lanes mergeadas vía `feat/calendar-first-call-detection` → release `v0.14.0` (98e6d2b). Sin push del cierre (rama `docs/spec-closure` local).

## 6. Slack presence sync (slack-presence-sync)

- [x] 6.1 (v0.14.0 + v0.14.7) restore verificado: `saveCurrentStatus` (users.profile.get) antes de sobrescribir, restore solo si el vigente sigue siendo propio — `SlackService.swift:373-494`; override manual a mitad de llamada se respeta (`confirmFocallyStatusStillLive`, mismatch → `keptManualStatus`). **Reconciliación v0.14.7 (c0651f0): toda salida no-mismatch del restore cae a `clearStatus()`** (`SlackStatusRestoreOutcome` — `PresenceCoordinator.swift:94-106`); un status "En llamada" clavado es el peor fallo. Tests: `SlackStatusRestoreTests`.
- [x] 6.2 (v0.14.0) override manual pausa el sync hasta la siguiente transición — `PresenceCoordinator.pauseSlackStatusSyncForPresence`/`overwriteSlackStatus` — `PresenceCoordinator.swift:240-263`.
- [x] 6.3 (v0.14.0) snooze con expiración NATURAL; `dnd.endSnooze` PROHIBIDO como release — `SlackService.swift:104-107` (doc de invariantes), `requestSlackDNDSnooze` — `PresenceCoordinator.swift:157-171`.
- [x] 6.4 (wake: v0.14.0; launch: cierre 2026-12-01, esta rama) **wake**: `OnItFocusApp.swift:86-89` → `calendarService.reconcileAfterWake()` (`CalendarSlackIntegrationService.swift:346-359`) → `calendarMeetingUpdated` → liberación del DND propio si la reunión terminó durante el sleep. **launch**: GAP real encontrado y cerrado — el ownership era solo en memoria (un crash durante llamada dejaba el DND propio huérfano sin scan al relanzar). Cierre: marcador persistido `FocallyOwnedSystemDND` + `DNDReliabilityService.reconcileOwnedSystemDNDAtLaunch(hasActiveRestoredSession:)` — `DNDReliabilityService.swift:244-263`, cableado en `OnItFocusApp.swift:103-107`; el Focus manual del usuario jamás setea el marcador y queda intacto. Tests: `launchReconcile*` en `DNDReliabilityTests.swift`.
- [x] 6.5 (v0.14.0) límites: `statusTextLimit` 100 + `truncatedStatusText`, margen de expiration 300 s, token `xoxp-` (`isValidUserToken`) — `SlackService.swift:350-363`.
- [x] 6.6 (v0.14.0) nota Time Sensitive en settings de llamadas — `CallDetectionSettingsView.swift:82`, `en.lproj/Localizable.strings:355` (es :354, pt :355).
