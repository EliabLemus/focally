# Tasks: audit-call-presence-lifecycle

**Estado: SHIPPED (v0.14.1, v0.14.3, v0.14.5–0.14.7) y cerrado (2026-12-01, rama `docs/spec-closure`).** E2E del owner 2026-12-01 validó el ciclo completo en la Mac real.

## 1. Baseline y trazabilidad

- [x] 1.1 (owner E2E 2026-12-01) llamada real validada en la Mac del owner (v0.14.5–0.14.7, contexto de release); fases/códigos no sensibles capturables con el comando `log show` canónico (ahora documentado en `scripts/e2e-call-presence.md`) y con el diagnóstico in-app (`CallPresenceDiagnostics`, v0.14.3).
- [x] 1.2 (v0.14.1) ruta mapeada con símbolos reales (ver `design.md`): `OnItFocusApp.applicationDidFinishLaunching` instala el consumidor único — `OnItFocusApp.swift:99-112`; el hallazgo "singleton sin sessionController" quedó cerrado por `attachSessionController` — `PresenceCoordinator.swift:291-306` (fix bd3b30a, v0.14.1).
- [x] 1.3 (owner E2E 2026-12-01) configuración efectiva confirmada en la Mac del owner antes de declarar fallos; los códigos `slack.skipped:not_connected` / `skipped:notice_mode` (Observability/Logger.swift:15-16) clasifican cada omisión sin exponer secretos.

## 2. Contrato y observabilidad

- [x] 2.1 (v0.14.1) `onCallStarted`/`onCallEnded` canonizados como API push, sin `deprecated`, con exactamente un consumidor productivo — `MediaDeviceCallDetector.swift:141-147`, `OnItFocusApp.swift:106-111`; `currentSnapshot()` documentado como corroborante — `MediaDeviceCallDetector.swift:426-440`.
- [x] 2.1a (v0.14.1, bd3b30a) attach de `FocusTimerService` al singleton ya construido — `OnItFocusApp.swift:103-105`, `PresenceCoordinator.attachSessionController` — `PresenceCoordinator.swift:291-306` (idempotente, reemplazo rechazado).
- [x] 2.2 (v0.14.1) eventos `CallPresenceEvent` legibles con `log stream --level info` (literales estáticos, jamás interpolados) — `Observability/Logger.swift:10-28, 101-122`.
- [x] 2.3 (v0.14.1 + v0.14.7) motivos estables. **Reconciliación 2026-12-01 — códigos reales shipeados** (`Observability/Logger.swift`): `slack.skipped:not_connected` (notConnected), `skipped:notice_mode` (noticeMode), `slack.clear:requested`/`slack.clear:failed` (requestFailed del clear, v0.14.7), `sentinel.expired:quiet_window` (v0.14.6). `externallyOwned` NO es un código de traza: lo registra el ledger de DND (`DNDReliabilityService.registerExternalSystemDND` — `DNDReliabilityService.swift:217-222`) y el release jamás lo toca (`applySystemDND` — `PresenceCoordinator.swift:578-587`); `notConfigured` se expone como el guard con log de `clearStatus` (`SlackService.swift:297-304`) y el outcome `unavailable` (`SlackStatusRestoreOutcome`).
- [x] 2.4 (v0.14.3) Diagnóstico in-app `CallPresenceDiagnostics` — almacén `@Observable` en memoria, acotado a 50, solo códigos estáticos con marca de tiempo, conserva OSLog y el sink de pruebas — `CallPresenceDiagnostics.swift`, registro en `PresenceCoordinator.emitCallPresenceEvent` — `PresenceCoordinator.swift:220-224`, UI en `CallDetectionSettingsView`. Verificación: `CallPresenceDiagnosticsTests` + suite verde.

## 3. Efectos y cleanup

- [x] 3.1 (v0.14.7) restore/clear devuelven resultado: `SlackStatusRestoreOutcome` (restored / clearedAsFallback / keptManualStatus / unavailable) — `PresenceCoordinator.swift:94-106`, `SlackService.restoreSavedStatus` — `SlackService.swift:400-483`. El lado START mantiene la convención documentada "requested, never applied" (`Logger.swift:9`) — no hay API de resultado síncrono en `setStatus`; los fallos se loguean. Test: fake Slack fallando produce fallback/failed, nunca `applied` falso.
- [x] 3.2 (v0.14.0) ownership DND con resultado verificable: verificación por Control Center (`ControlCenterFocusVerifier` — `DNDReliabilityService.swift:338-378`), externo jamás apagado — `PresenceCoordinator.applySystemDND:578-587`. Tests: `externalDNDIsNeverReleasedOrClaimed`, `verifiedDeactivationSkipsEscalation`.
- [x] 3.3 (v0.14.1) controlador real: `attachSessionController(timerService)`; pausa solo sesión activa, reanuda solo la pausada por Focally — `PresenceCoordinator.swift:365-373, 395-403`.
- [x] 3.4 (v0.14.0 + v0.14.7) el fin alcanza los tres efectos independientemente: `callEnded` → restore/clear de Slack (con fallback) + `releaseOwnedDND` + resume de sesión, cada uno con su propio resultado — `PresenceCoordinator.swift:379-405, 489-518`. Test: Slack falla al limpiar pero DND y foco se liberan.

## 4. Notice visible

- [x] 4.1 (v0.14.1) indicador local accesible: icono de micrófono en la barra de menú mientras dura la captura — `OnItFocusApp.swift:475-485, 437-439` (reacciona a `noticePresenceDidChange` — `PresenceCoordinator.swift:225-231`).
- [x] 4.2 (v0.14.1) copy de settings describe notice como aviso local y enumera que NO cambia Slack, DND ni foco — `calls_capture_mode_notice_help` — `en.lproj/Localizable.strings:354` (es/pt equivalentes).

## 5. Pruebas y aceptación

- [x] 5.1 (v0.14.0–0.14.7) unit tests por requisito/escenario — `CallPresenceCoordinatorTests`, `MediaDeviceCallDetectorTests`, `UnknownCaptureSentinelTests`, `SlackStatusRestoreTests`, `CallPresenceDiagnosticsTests`, `DNDReliabilityTests` (suite verde, ver §5.4).
- [x] 5.2 (v0.14.7) build de producción — releases v0.14.5/6/7 (builds 93-95) construidos y publicados por CI.
- [x] 5.3 (owner E2E 2026-12-01 + cierre) E2E reutilizable: `scripts/e2e-call-presence.md` (esta rama) — llama real de navegador con evento de calendario, evidencia de las transiciones vía códigos de diagnóstico in-app + `log show`; variante `.call` documentada (setting `uncorroboratedBrowserCapture=call`).
- [x] 5.4 (cierre 2026-12-01, esta rama) revisión adversarial del diff congelado v0.14.5/6/7 — hallazgos y verificación en `review-v0.14.5-7.md` dentro de este change archivado; los dos hallazgos de código se cerraron como commits mínimos en la misma rama (multi-device VAD sampling; launch orphan-DND reconcile + silent no-effect release retries) con la suite completa verde.

## Riesgo explícito

La Mac del owner es la fuente de verdad para E2E. Nexus puede compilar y ejecutar unit tests, pero no puede afirmar funcionamiento de llamadas, DND o Slack en la M3 sin esa evidencia.
