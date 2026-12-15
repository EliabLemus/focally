# Propuesta: cierre de calendar-slack-enhancements

**Fecha:** 2026-12-14
**Estado:** docs-only — reconciliación. El feature ya está implementado y shipped; no se escribe ni ejecuta código.

## Intent

El change `tasks/focally-calendar-slack-enhancements.yaml` (v0.9.4, prioridad high) quedó huérfano en `tasks/` mientras el feature se implementó y envió por rutas posteriores (v0.15.0 multi-workspace, roadmap "calendar-first shipped" en README). Este change lo absorbe formalmente a OpenSpec como archivado, con trazabilidad spec → símbolos reales, para que ningún worker lo re-implemente.

## What Changes

- Sin cambios de código. docs-only.
- Se archiva el alcance original con evidencia de implementación (archivo:símbolo).
- Se documentan las 2 "Questions remaining" del yaml original con la respuesta del código real.

## Impact

- Blast radius verificado con graphify (graph.json 3,100 nodos): `CalendarSlackIntegrationService` es consumido por `AppDelegate` (OnItFocusApp.swift:48) y tests; sin llamantes de producción adicionales.
- Archivos tocados: solo este change y el movimiento del yaml fuente.

## Evidencia de implementación (spec original → código real)

| Requisito original | Implementado en |
|---|---|
| Enum `CalendarTitleDisplay` (showFullTitle/showVideoCallOnly/hideTitle) | `Sources/Focally/Models/SlackCalendarSettings.swift:11` |
| Modelo `SlackCalendarSettings` (3 flags, defaults false) | `Sources/Focally/Models/SlackCalendarSettings.swift:4` |
| Servicio `CalendarEventAnalyzer` (detección video call) | `Sources/Focally/Services/CalendarEventAnalyzer.swift` + `Tests/FocallyTests/CalendarEventAnalyzerTests.swift` |
| Servicio `EmojiExtractor` (emojis Unicode, orden de aparición) | `Sources/Focally/Services/EmojiExtractor.swift` + `Tests/FocallyTests/SlackServiceEmojiTests.swift` |
| UI de settings (Picker título + toggles DND/emojis) | `Sources/Focally/Views/Settings/IntegrationsSettingsView.swift:72-92` (nota: no en `SlackSettingsView.swift` como decía el yaml — vive en Integrations settings) |
| i18n EN/ES/PT | `Sources/Focally/Resources/{en,es,pt}.lproj/Localizable.strings` (en:309-313: `calendar_title_display`, `use_event_emojis`, `use_event_emojis_help`, `activate_dnd_video_calls`, `calendar_in_video_call`) |
| DND para video calls | `Sources/Focally/Services/CalendarSlackIntegrationService.swift` (`calendarSettings`/`titleDisplay` en :108/:120; activación vía DND del sistema) |

Nota: default de `titleDisplay` es `.hideTitle` (SlackCalendarSettings.swift:6) — coincide con el yaml ("sin título" por defecto). El yaml decía "Mostrar titulo del evento" como toggle bool; el código lo implementó como enum de 3 casos, superior en expresividad. Se absorbe la forma del código.

## Questions remaining del yaml — resueltas por el código

1. **¿DND de macOS también o solo Slack?** → Ambos: `PresenceCoordinator.swift:568` activa DND del sistema (`applySystemDND`, con ownership ledger) **y** DND de Slack (`applySlackDND` con `SlackDNDRequest(minutes:)` por la duración restante del evento). La respuesta correcta del código es "system + Slack DND".
2. **¿Múltiples eventos superpuestos?** → `CalendarSlackIntegrationService.activeMeeting(at:in:)` (CalendarSlackIntegrationService.swift:430) toma `events.first` que cubra la fecha — el orden es el de EventKit, sin regla de prioridad explícita. Best-effort, tal como declaraba el yaml.

## Capabilities

- Ninguna nueva ni modificada — feature ya viva.

## Tasks

- [x] Verificar en código que el feature existe (grep + graphify, arriba)
- [x] Escribir evidencia archivo:símbolo
- [ ] Mover `tasks/focally-calendar-slack-enhancements.yaml` a este change como fuente histórica
- [ ] Archivar en `openspec/changes/archive/2026-12-14-calendar-slack-enhancements/`
