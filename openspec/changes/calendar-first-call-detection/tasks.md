# Tasks: calendar-first-call-detection

**Ejecución multi-agente**: ver `multiagent.md` — 5 lanes con archivos disjuntos, contratos fijados, OnItFocusApp exclusivo del integrador. Los tasks de abajo son el contenido; multiagent.md define QUIÉN y EN QUÉ ORDEN.

Verificación canónica: `xcodegen generate` tras crear/borrar archivos, luego `xcodebuild build -scheme Focally -destination 'platform=macOS'` y `xcodebuild test -scheme Focally -destination 'platform=macOS'`. Sin `-quiet` (con -quiet un build exitoso no imprime nada).

## 1. Calendario como fuente de verdad

- [ ] 1.1 `CalendarEventAnalyzer.isVideoCall`: sumar `EKEvent.conferenceUrl` (macOS 13+) y `event.structuredLocation?.locationTitle` a las señales existentes. Verificación: unit test con evento que SOLO tiene conferenceUrl de meet.google.com → `hasVideoCall == true`.
- [ ] 1.2 `CalendarMeeting`: agregar `conferencePlatform: String?` (Meet/Zoom/Teams/Webex derivado del host; nil → `:phone:`). Verificación: unit test de derivación por host, incl. caso nil.
- [ ] 1.3 `CalendarSlackIntegrationService.fetchTodayEvents`: extender predicate −24 h (línea ~310). Verificación: test con evento overnight (ayer 22:00 → hoy 02:00) presente en el fetch a las 01:00.
- [ ] 1.4 PresenceCoordinator gate: reunión activa con `hasVideoCall` ⇒ presencia de llamada sin requerir captura (escenario mute+sin cámara). Verificación: test en CallPresenceCoordinatorTests con fake clock/calendar: `calendarMeetingUpdated(meeting)` → presencia activa sin evento del detector.

## 2. Detector corroborante

- [ ] 2.1 Refactor `MediaDeviceCallDetector.evaluate/confirm*`: decisión de llamada sale del gate calendario; el detector emite señal booleana de captura. `CallClient.knownClients` solo naming. Verificación: MediaDeviceCallDetectorTests actualizados — un bundle desconocido capturando durante reunión NO cambia la identidad mostrada.
- [ ] 2.2 Filtrado de ruido: excluir PID propio y procesos de dictación (`assistantd`, `CoreSpeech`) del booleano de corroboración; eliminar `excludedPrefix = "com.apple."` como regla de decisión (Safari/otros ya no se pierden). Verificación: test con proceso `com.apple.Safari` capturando → corroboración true.
- [ ] 2.3 `SystemCallProcessAttributor.capturingBundleIdentifiers()`: lista vacía transitoria → retry 3×20 ms + `fallbackClients(queryFailed: true, anyInputDeviceRunning:)` (línea 463). Verificación: test con size>0-lista-vacía + device running → `unknown.capture` (no `[]`).
- [ ] 2.4 Cancel real en producción para `MediaDeviceCallDetector` (o cancelar `pendingEndID` en la rama else de evaluate). Verificación: test de handoff mid-call: blip vacío + restauración antes de end-grace → sin `onCallEnded`.
- [ ] 2.5 Heartbeat ligero (2–5 s) SOLO mientras `isCallActive == true`: re-evalúa estado real y desarma huérfanas en ≤2 ciclos; costo idle cero. Verificación: test con fake clock — evento de fin perdido → heartbeat dispara confirmCallEnd; test idle → sin timers.
- [ ] 2.6 Corroborantes adicionales: `kAudioProcessPropertyIsRunningOutput` en apps nativas confiables (muteado-escuchando) + cámara global via CMIO. Verificación: tests de los 2 scenarios (Zoom output sin input; cámara en reunión muteada).
- [ ] 2.7 Exclusión por lista explícita de helpers (`CoreSpeech`, `assistantd`, `universalaccessd`, `controlcenter`, `audiomxd`) + PID propio; eliminar `excludedPrefix = "com.apple."` como regla. Verificación: test FaceTime capturando → corroboración true; CoreSpeech → false.

## 3. Modo aviso para captura sin reunión

- [ ] 3.1 `CallDetectionSettings.uncorroboratedBrowserCapture: .call | .notice` (default `.notice` para procesos no nativos; nativos confiables siempre `.call`). Verificación: unit test de la decisión pura por tipo de bundle + setting.
- [ ] 3.2 `PresenceCoordinator.callStarted`: rama notice → presencia suave sin DND, sin pausa de sesión, sin status Slack. Verificación: test callStarted con meeting nil + browser + .notice → sin DND ni pausa.
- [ ] 3.3 UI: picker en settings de detección (solo si el modo notice se implementa). Verificación: build + captura de pantalla de la superficie de settings.

## 4. Confiabilidad (call-reliability)

- [ ] 4.0 (movida a slack-presence-sync: tasks 6.1–6.6)

- [ ] 4.1 `DNDReliabilityService`: reintento con backoff (≥3, primero ≤10 s) en `escalationFailed(targetActive: false)`; `ownsSystemDND` retenido hasta verificación positiva. Verificación: test con fake scheduler (fake sleep DEBE avanzar fake clock — regla del skill) contando intentos.
- [ ] 4.2 Ownership externo: registro de DND externo al callStart; release libera solo lo propio; reutilización de ownership huérfano retenido. Verificación: tests de los 2 scenarios del spec (DND manual + huérfano previo).
- [ ] 4.3 Cleanup-on-terminate síncrono (≤3 s/op) en llamada activa: DND bloqueante + Slack URLSession síncrono corto. Revisión de superficies UI por focally-dnd-cleanup-on-terminate. Verificación: test de terminate durante llamada que assertion-completa las dos operaciones antes de retornar.
- [ ] 4.4 `clearStatus()` con reintento (≥2, backoff) + `reapplyActivePresence()` en reconexión mid-session. Verificación: test con fake SlackService fallando 1 vez → 2 intentos; test de reconexión que dispara reconciliación.

## 5. E2E única y reutilizable

- [ ] 5.1 Verificación e2e local en la Mac del owner (NO nexus): (a) crear evento de calendario con link meet.google.com iniciando en +2 min, mute y sin cámara → Focally entra en presencia de reunión; (b) habilitar mic desde navegador arbitrario → corroboración sin cambio de nombre; (c) terminar evento → DND liberado y Slack limpio, verificando `defaults read com.apple.controlcenter "NSStatusItem Visible FocusModes"` == 0. Script reutilizable en `scripts/` o comando documentado; se re-ejecuta solo si cambió código o falló.
- [ ] 5.2 Commit(s) en rama feature; sin push ni merge sin orden del owner.

## 6. Slack presence sync (slack-presence-sync)

- [ ] 6.1 Restore de status previo: guardar status vigente (via `users.profile.get`) antes de sobrescribir; al terminar, verificar que el status actual es el propio antes de restaurar. Verificación: test con fake SlackService — manual "Lunch" → llamada → restore "Lunch"; cambio manual mid-call → intacto.
- [ ] 6.2 Override manual pausa sync hasta la siguiente transición. Verificación: test del scenario del spec.
- [ ] 6.3 Snooze Slack DND hasta fin estimado de reunión; expiración natural; PROHIBIDO endSnooze/endDnd como release. Verificación: test que assertion-llamadas no incluyen endSnooze; test de schedule preservado con fake dnd.info.
- [ ] 6.4 Recuperación de DND huérfano al launch/wake: distinguir residuo propio vs Focus manual del usuario; limpiar solo el propio y notificar. Verificación: test de launch con ownership persistido muerto → clear + notificación; Focus manual → intacto.
- [ ] 6.5 Límites Slack API: truncar status_text a 100 chars; expiration de respaldo = fin estimado + margen; validar token xoxp. Verificación: unit tests de truncado y payload.
- [ ] 6.6 UI: documentar límite Time Sensitive (puede atravesar Focus) en la superficie de configuración de DND. Verificación: build + revisión de la superficie (regla focally-dnd-cleanup-on-terminate de superficies UI).
