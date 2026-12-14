# Multi-agent execution plan — calendar-first-call-detection

Reglas globales (del skill focally-macos-app-dev): cada agente trabaja SOLO en su lista de archivos; `xcodegen generate` antes de build si creó archivos; el repo es UNO (`~/Projects/focally`, rama `feat/calendar-first-call-detection` compartida SOLO por el integrador — cada lane trabaja en su propio worktree y entrega branch `lane/<nombre>`).

## Lanes paralelas (archivos disjuntos — verificada la partición contra el código real)

### Lane A — detector corroborante (`lane/detector`)
Archivos permitidos (SOLOS dueños):
- `Sources/Focally/Services/MediaDeviceCallDetector.swift` (incluye SystemCallProcessAttributor)
- `Sources/Focally/Models/CallClient.swift`
- `Tests/FocallyTests/MediaDeviceCallDetectorTests.swift`
- NUEVO: `Sources/Focally/Services/MediaCaptureSignal.swift` (protocolo de señal booleana + heartbeat)
Prohibido tocar: PresenceCoordinator, OnItFocusApp, Calendar*, DND*, Slack*.
Entrega: tareas 2.1–2.7. Contrato de salida (LO QUE EL INTEGRADOR CONSUME):
```swift
// MediaCaptureSignal.swift (protocolo nuevo, single source of truth)
struct CaptureSnapshot { let anyInput: Bool; let anyOutputNative: Bool; let cameraRunning: Bool; let clients: [CallClient] }
protocol CaptureSignaling: AnyObject { func currentSnapshot() -> CaptureSnapshot }
```
El detector expone `CaptureSignaling` y DEPRECATE su `onCallStarted/onCallEnded` para decisiones (se mantiene por compat de tests).

### Lane B — calendario fuente de verdad (`lane/calendar`)
Archivos permitidos:
- `Sources/Focally/Services/CalendarEventAnalyzer.swift`
- `Sources/Focally/Services/CalendarSlackIntegrationService.swift`
- NUEVO: `Tests/FocallyTests/CalendarEventAnalyzerTests.swift` (si no existe; verificar antes)
Prohibido tocar: PresenceCoordinator (consume `CalendarMeeting` existente SIN cambiar su init público más que agregando `conferencePlatform` con default nil para no romper otros constructores).
Entrega: tareas 1.1–1.3. Contrato: `CalendarMeeting` gana `let conferencePlatform: String?` con default `nil` en el init existente (call-site compatible).

### Lane C — confiabilidad (`lane/reliability`)
Archivos permitidos:
- `Sources/Focally/Services/DNDReliabilityService.swift`
- `Sources/Focally/Services/SlackService.swift` (SOLO restore de status + truncado 100 chars + expiration respaldo; el gate de CUÁNDO llamarlo vive en Lane D)
- `Tests/FocallyTests/DNDReliabilityServiceTests.swift` + NUEVO `Tests/FocallyTests/SlackStatusRestoreTests.swift`
Prohibido tocar: PresenceCoordinator, OnItFocusApp.
Entrega: tareas 4.1–4.4, 6.1, 6.3, 6.5. Contrato: `SlackService.saveCurrentStatus() -> SlackStatusSnapshot?`, `restoreStatus(_:)`, sin cambiar la firma pública de `setStatus/clearStatus`.

### Lane D — presencia y gate (`lane/presence`) — VA SEGUNDO (depende de A+B+C)
Archivos permitidos:
- `Sources/Focally/Services/PresenceCoordinator.swift`
- `Sources/Focally/Models/CallDetectionSettings.swift`
- `Tests/FocallyTests/CallPresenceCoordinatorTests.swift`
Entrega: tareas 1.4, 3.1–3.2, 4.2, 6.2. Consume los contratos de A (`CaptureSignaling`), B (`CalendarMeeting.conferencePlatform`) y C (`SlackStatusSnapshot`) — definidos ARRIBA antes de dispatch, no negociados en implementación.

## Orden de ejecución

1. **Ola 1 (paralela)**: Lanes A, B, C — 3 subagentes simultáneos, worktrees separados (`git worktree add ~/.worktrees/lane-X`), cada uno con build+tests VERDES de su scope en su branch `lane/<nombre>`.
2. **Integración (parent/integrador único — yo)**: merge A→B→C en `feat/calendar-first-call-detection`, `xcodegen generate`, build completo, suite completa. Resolución de conflictos: hacia el lado del contrato; ningún lane re-trabaja.
3. **Ola 2 (paralela tras integración)**: Lane D (gate/presencia) + Lane E (UI) pueden correr juntas — E no toca nada de D.
   - Lane E — UI (`lane/ui`): `Sources/Focally/Views/**` (picker modo aviso + texto Time Sensitive). Tareas 3.3, 6.6.
4. **Cierre**: integrador final: wiring en `OnItFocusApp.swift` (task dedicada del integrador: conectar CaptureSignaling + gate + cleanup síncrono 4.3 + recovery 6.4 — OnItFocusApp es punto de choque de todos los lanes, SOLO el integrador lo toca), suite completa verde, tasks 5.1–5.2.

## Gates de aceptación por lane (el Judge del integrador verifica, no el worker)

- A: suite MediaDeviceCallDetectorTests verde; grep confirma que `excludedPrefix` ya no participa en decisión.
- B: evento solo-con-conferenceUrl → hasVideoCall true; overnight cubierto.
- C: suite DND/Slack verde; grep sin `endSnooze` en paths de release.
- D: mute+sin-cámara activa presencia; notice sin DND.
- Integrador: `xcodebuild test -scheme Focally -destination 'platform=macOS'` completo verde + e2e 5.1.

## Anti-conflictos (regla dura)

- Dos agentes NUNCA editan el mismo archivo. Excepción única: `OnItFocusApp.swift` es EXCLUSIVO del integrador.
- Cada dispatch de lane incluye: esta sección de su lane + los scenarios de SU capability en specs/ + la regla de que NO crea otro worktree (usa el path asignado).
- Si un lane necesita un cambio fuera de sus archivos: reporta al integrador como hallazgo, no lo edite.
