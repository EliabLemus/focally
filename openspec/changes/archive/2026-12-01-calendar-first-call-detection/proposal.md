# Proposal: calendar-first-call-detection

## Why

La detección de llamadas actual decide "llamada" por **qué proceso captura el micrófono** (atribución por bundle). Esto falla en tres frentes verificados:

1. **Falsos negativos por navegador**: `CallClient.excludedPrefix = "com.apple."` (CallClient.swift:36) descarta cualquier proceso de Apple; navegadores no en la lista known (`CallClient.knownClients`, CallClient.swift:21-29) quedan como `unknown` y el comportamiento depende de configuración. El owner no usa Chrome ni Safari ni Firefox — el mecanismo por-bundle no escala a navegadores nuevos ni PWAs ni WebViews.
2. **Falsos positivos**: cualquier captura de mic por un browser (búsqueda por voz, grabadora web, test de mic) dispara "llamada" con DND y presencia completa en Slack.
3. **Mute + sin cámara**: una reunión en curso sin mic ni cámara es invisible para el detector, aunque Focally debía reflejarla.

Además, la auditoría del ciclo de vida (2026-11-12, deleg_dcd489c9) confirmó 5 bugs de estado pegado (DND huérfano permanente, cleanup-on-quit async muerto, clear de Slack sin reintento, fin de llamada espurio por query vacía transitoria, DND externo nunca apropiado).

Evidencia recolectada en la Mac del owner (no en nexus): coreaudiod mantiene procesos de audio zombies (`com.google.Chrome.helper` ×2 sin captura activa) — la lista de procesos no es una señal de "llamada".

## Owner decisions (2026-11-13, delegadas al agente)

1. Modo aviso default: **`.notice`** (mejor UX — captura de browser sin reunión no activa DND).
2. Reunión activa ⇒ presencia + DND completos, incluso mute/sin cámara (objetivo declarado del owner).
3. Reuniones sin link ⇒ presencia `.calendarMeeting` genérica.

Spec aprobado → ejecutar hasta cierre (multiagent.md).

## What Changes

- **Calendario = fuente de verdad de la decisión de llamada** (BREAKING en comportamiento del gate): reunión activa con conferencia (`hasVideoCall`) ⇒ presencia de llamada activa, independientemente de mic/cámara/navegador.
- **Detector de dispositivos pasa a corroborante**: ya no decide por bundle. Su salida se reduce a un booleano "algún proceso captura input" (+ identidad solo cosmética cuando el bundle matchea una app nativa confiable). La lista de bundles conocidos deja de usarse para decidir; sobrevive solo como naming.
- **Captura sin reunión**: apps nativas confiables (Zoom/Teams/Slack) ⇒ llamada directa; cualquier otro proceso ⇒ modo "aviso" (nuevo setting `uncorroboratedBrowserCapture: .call | .notice`, default `.notice`).
- **Naming desde el evento**: el nombre/emoji de la plataforma viene del link de conferencia del evento (`conferenceUrl`, `structuredLocation`, URL/notes contra hosts conocidos); fallback `:phone:`. Elimina el guess "Google Meet (Chrome)".
- **Fixes de confiabilidad** (auditoría deleg_dcd489c9): reintento de escalada DND en release, cleanup síncrono en terminate durante llamada activa, reintento+reconciliación de clearStatus, tratamiento de query vacía transitoria como error con fallback, ownership de DND externo al callStart, `com.apple.Safari` fuera de la exclusión (corroboración universal la vuelve innecesaria como caso especial).
- **Fix de fetch overnight**: predicate de eventos extendido 24h atrás (una línea, CalendarSlackIntegrationService.swift:310).

## Capabilities

### Modified
- `call-detection`: el gate de decisión pasa de "bundle capturando" a "reunión de calendario activa; captura universal como corroborante".

### Added
- `call-reliability`: invariantes de no-estado-pérdido para DND/presencia al terminar llamadas y al salir de la app.

## Impact

- `Sources/Focally/Services/MediaDeviceCallDetector.swift` — evaluate/confirm* refactor a señal booleana + fix query vacía (línea 463).
- `Sources/Focally/Services/PresenceCoordinator.swift` — gate calendar-first + modo aviso (callStarted, ~10 líneas) + reconciliación de clearStatus.
- `Sources/Focally/Services/CalendarEventAnalyzer.swift` — `isVideoCall` suma `conferenceUrl` + `structuredLocation` (~5 líneas).
- `Sources/Focally/Services/CalendarSlackIntegrationService.swift` — predicate −24h; `CalendarMeeting` gana campo `conferencePlatform: String?`.
- `Sources/Focally/Services/DNDReliabilityService.swift` — reintento de escalada en release + ownership externo.
- `Sources/Focally/OnItFocusApp.swift` — cleanup-on-terminate síncrono (skill focally-dnd-cleanup-on-terminate exige revisión de superficies UI).
- `Sources/Focally/Models/CallClient.swift` — `knownClients` baja a rol de naming; exclusión queda en PID propio + procesos de dictación.
- Tests: `Tests/FocallyTests/MediaDeviceCallDetectorTests.swift`, `CallPresenceCoordinatorTests.swift` + nuevos para el gate y los 5 fixes.

Not-Breaking hacia fuera: sin cambios de API pública ni de persistencia existente; el setting nuevo tiene default que preserva llamadas nativas directas.
