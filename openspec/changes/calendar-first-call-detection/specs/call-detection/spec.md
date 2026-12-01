# Delta Spec: call-detection (MODIFIED — capability nueva en specs/; primera formalización)

## ADDED Requirements

### Requirement: El calendario gobierna la decisión de llamada

El sistema SHALL tratar una reunión activa con conferencia (`CalendarMeeting.hasVideoCall == true`, derivado de `CalendarEventAnalyzer.isVideoCall` sobre el evento EventKit) como llamada en curso, sin requerir captura de micrófono ni cámara.

#### Scenario: Reunión activa en mute y sin cámara
- WHEN comienza el horario de un evento con `hasVideoCall == true` y ningún proceso captura micrófono ni cámara
- THEN PresenceCoordinator aplica presencia de llamada activa (DND y Slack status según configuración vigente) dentro del debounce de cambios de calendario (2 s) más la latencia de CalDAV, sin evento del detector de dispositivos

#### Scenario: Reunión activa con captura posterior
- WHEN una reunión con `hasVideoCall == true` está activa y el usuario habilita su micrófono en cualquier aplicación (incluidos navegadores no listados y PWAs)
- THEN la presencia de llamada permanece activa y la identidad mostrada NO cambia al nombre derivado del bundle del proceso capturante

### Requirement: Output y cámara como corroborantes adicionales

El detector SHALL sumar dos señales de corroboración además del micrófono: (1) `kAudioProcessPropertyIsRunningOutput` sobre apps nativas de conferencia confiables (cubre "muteado pero escuchando" — sixty/ghostie); los navegadores quedan excluidos de esta señal porque también reproducen video/música; (2) cámara en uso vía `kCMIODevicePropertyDeviceIsRunningSomewhere` (CoreMediaIO no da atribución por proceso — solo el booleano global).

#### Scenario: Muteado pero escuchando en Zoom nativo
- WHEN `com.zoom` tiene output activo e input inactivo (usuario muteado), sin reunión de calendario
- THEN cuenta como captura corroborante para el modo configurado (`.call` para nativas)

#### Scenario: Cámara encendida en reunión muteada
- WHEN la cámara está en uso y el evento de calendario está activo
- THEN la llamada se mantiene activa (corroboración por cámara)

### Requirement: Exclusión por lista de helpers del sistema, no por prefijo Apple

La exclusión de ruido SHALL ser una lista explícita de procesos del sistema que capturan sin llamada (`com.apple.CoreSpeech`, `com.apple.assistantd`, `com.apple.universalaccessd`, `com.apple.controlcenter`, `com.apple.audiomxd`) más el PID propio. Queda PROHIBIDO excluir por prefijo `com.apple.` completo: FaceTime y Safari son apps de llamada legítimas (lección de corti-coreaudio, que cortaba llamadas de FaceTime por filtrarlas como helpers).

#### Scenario: FaceTime sosteniendo el mic
- WHEN `com.apple.FaceTime` captura micrófono durante una reunión
- THEN cuenta como corroboración (no se descarta por prefijo)

#### Scenario: Dictación durante reunión
- WHEN `com.apple.CoreSpeech` (dictación) captura micrófono
- THEN no cuenta como corroboración de llamada

### Requirement: El detector de dispositivos es corroborante, no decisor

`MediaDeviceCallDetector` SHALL exponer la captura como señal booleana ("alguno de los procesos registrados captura input") y SHALL NOT usar el bundle del proceso como criterio de decisión de llamada. La lista `CallClient.knownClients` SHALL usarse únicamente para naming cosmético de apps nativas de conferencia.

#### Scenario: Captura por navegador desconocido durante reunión
- WHEN un proceso cuyo bundle no está en `knownClients` captura micrófono durante una reunión activa
- THEN el estado de llamada no depende de ese bundle: la reunión ya activa la presencia y la captura solo refuerza la corroboración interna

#### Scenario: Procesos zombies de coreaudiod
- WHEN coreaudiod reporta procesos de audio registrados sin captura activa (p. ej. `*.helper` con `IsRunningInput == 0`)
- THEN no generan corroboración ni transición de llamada

### Requirement: Captura sin reunión según modo configurable

Cuando NO hay reunión de calendario activa y algún proceso captura input, el sistema SHALL decidir según `CallDetectionSettings.uncorroboratedBrowserCapture`:
- `.call` (para apps nativas confiables: prefijos `com.zoom`, `us.zoom`, `com.microsoft.teams`, `com.tinyspeck.slackmacgap`) → presencia de llamada completa, comportamiento actual.
- `.notice` (default para capturas de cualquier otro proceso) → presencia de aviso: SIN DND, SIN pausa de sesión de foco, SIN status "en llamada" en Slack.

#### Scenario: Captura de browser sin reunión en modo notice
- WHEN un proceso no nativo captura micrófono, `rememberedMeeting == nil` y el setting está en `.notice`
- THEN no se activa DND, no se pausa la sesión de foco, y no se publica status de llamada en Slack

#### Scenario: Zoom nativo sin reunión
- WHEN `com.zoom` captura micrófono y `rememberedMeeting == nil`
- THEN se activa presencia de llamada completa independientemente del setting (el bundle nativo confiable no necesita corroboración)

### Requirement: Naming de plataforma desde el evento

El nombre y emoji de la plataforma mostrados SHALL derivarse del link de conferencia del evento de calendario (`structuredLocation`, `event.url`, location/notes contra hosts `meet.google.com`, `zoom.us`, `teams.microsoft.com`, `webex.com`), con fallback `:phone:`. El guess "Google Meet (Chrome)" por bundle SHALL eliminarse del path de decisión. (Corrección 2026-12-01: `EKEvent.conferenceUrl` es iOS-only — no existe en el SDK de macOS; el storage real en macOS es `event.url` + `structuredLocation` + location/notes, ver `CalendarEventAnalyzer.searchableText`.)

#### Scenario: Reunión de Meet vía navegador arbitrario
- WHEN una reunión activa tiene un link de conferencia con host `meet.google.com` y la captura proviene de un navegador sin entrada en `knownClients`
- THEN la presencia muestra "Meet" con su emoji, no un nombre derivado del bundle

### Requirement: Fetch de eventos cubre overnight

`CalendarSlackIntegrationService.fetchTodayEvents` SHALL incluir en su predicate eventos iniciados hasta 24 h antes del inicio del día local, para cubrir eventos overnight aún activos.

#### Scenario: Evento overnight activo
- WHEN un evento comenzó ayer 22:00 y termina hoy 02:00, y se ejecuta el reconcile a la 01:00
- THEN `activeMeeting(at:)` lo encuentra y la presencia de reunión se aplica

### Requirement: Detección híbrida: eventos + heartbeat durante llamada activa

El pipeline SHALL ser event-first: `EKEventStoreChanged` (debounce 2 s) + property listeners CoreAudio/CoreMediaIO + boundaryTimer one-shot. Además, MIENTRAS haya llamada activa (`isCallActive == true`), SHALL correr un heartbeat ligero (2–5 s) que re-evalue el estado real y desarme llamadas huérfanas. Justificación: las notificaciones de CoreAudio NO disparan cuando un proceso existente empieza/termina de capturar (SystemAudioKit, jumpcall, omi usan polling 2–5 s por esto) y en macOS Tahoe los listeners de `IsRunningInput` no disparan en absoluto (solo `IsRunning`). Fuera de llamada activa, costo idle SHALL seguir siendo cero (no polling).

#### Scenario: Proceso existente empieza a capturar sin evento
- WHEN una app que ya está corriendo abre el micrófono y ningún listener dispara
- THEN el heartbeat durante llamada activa (o el próximo evento de dispositivo) lo detecta dentro de un intervalo ≤5 s

#### Scenario: Llamada huérfana por evento perdido
- WHEN una llamada termina y el evento de fin se pierde (desregistro de dispositivo, listener sordo)
- THEN el heartbeat detecta captura real vacía y dispara el fin de llamada dentro de ≤2 ciclos

#### Scenario: Idle sin llamada
- WHEN no hay llamada activa ni reunión de calendario
- THEN no corre ningún timer periódico (costo idle cero)

---

## Reconciliation — shipped v0.14.0–v0.14.7 (2026-12-01)

El texto de arriba es el diseño aprobado; estas son las correcciones contra la verdad del código al archivar:

- **`EKEvent.conferenceUrl` es iOS-only** — no existe en el SDK de macOS (verificado). La señal real es `searchableText` = location + `structuredLocation?.title` + `event.url` + notes — `CalendarEventAnalyzer.swift:26-37`; la derivación de plataforma vive en `conferencePlatform(for:)` con `platformByHost` — `CalendarEventAnalyzer.swift:17-22, 55-69`.
- **Sentinela `unknown.capture` keyed a verdad de input a nivel PROCESO** (v0.14.5 6eefcd8): `kAudioProcessPropertyIsRunningInput`, jamás estado de dispositivo — en macOS 26 `DeviceIsRunningSomewhere` ignora su scope y reporta true por playback de salida (duplex). **Cinturón de silencio VAD** (v0.14.6 28a2038): con atribución solo-sentinela e input silencioso ≥20 s, el sentinela expira y el end-grace normal cierra la llamada — `applyingSentinelQuietBelt`, `MediaDeviceCallDetector.swift:341-361`; el sampleo VAD cubre TODOS los dispositivos de input (`anyInputDeviceVoiceDetected()` — cierre 2026-12-01, d749349).
- **Fetch overnight** implementado como `CalendarEventAnalyzer.fetchWindow` (−24 h) — `CalendarEventAnalyzer.swift:71-78`, consumido en `CalendarSlackIntegrationService.fetchTodayEvents` — `CalendarSlackIntegrationService.swift:310-315`.
- **Heartbeat**: intervalo shipeado 4 s — `MediaDeviceCallDetector.swift:125`; hot-plug re-registra listeners — `refreshDeviceRegistration` — :231-255; evaluación one-shot al launch para capturas preexistentes — :206-209.
