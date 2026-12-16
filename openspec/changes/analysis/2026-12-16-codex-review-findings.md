# Review Codex challenger — diff cae0f06..c33b1cc (2026-12-16)

Veredicto: hallazgos. Estático, solo lectura. Traducido a deltas de escenario en los dos specs.

## P1 (blockers de release)
1. **Llamada corta borra estado no capturado:** GET pendiente al terminar → `didOverrideStatusForPresence=true` ya marcado, `restoreSavedStatus` sin snapshot ejecuta `clearStatus()` y borra "Almuerzo". PresenceCoordinator.swift:291 · SlackService.swift:606 · SlackStatusRestoreTests.swift:388.
2. **Reaplicación durante la primera captura:** segunda consulta devuelve antes, compara contra marca vacía → falso override manual; captura original llega y se descarta; `current==nil` aceptado como live; callback de reaplicación sin check de generación. PresenceCoordinator.swift:285 · SlackService.swift:760.
3. **Captura obsoleta contamina la siguiente presencia:** snapshots por workspace se sustituyen antes del check de generación → A llega tarde y sobrescribe lo guardado por B. SlackService.swift:574 · PresenceCoordinator.swift:295.
4. **Calendario pierde override manual:** `calendarMeetingUpdated(nil)` resetea pausa y `didOverrideStatusForPresence` antes de `applyIdle()` → `clearStatus()`. PresenceCoordinator.swift:361, :561.
5. **Reconciliación de arranque borra marca DND antes de verificar** (`hasActiveRestoredSession` consultado tarde; sin sesión también borra antes de reparar). OnItFocusApp.swift:104 · DNDReliabilityService.swift:274 · DNDReliabilityTests.swift:549,574,713.
6. **Reactivar DND durante reintento inutiliza reintentos siguientes:** activación cancela `pendingVerificationTask`; tarea cancelada retorna sin resetear `isRetryingDeactivation`; `guard !isRetryingDeactivation` bloquea futuros reintentos → Focus puede quedar encendido. DNDReliabilityService.swift:319,189,197.

## P2 (no blockers)
7. DND externo solo protegido si ya clasificado — limitación preexistente del detector (isDNDActive arranca false en macOS 14+). Anotar, no bloquea.
8. Rango de diff incluye commits previos del chore branch — artefacto del merge-base, no hallazgo real.

## Gaps de test señalados
- Sin test negativo de compilación con conformante incompleto (scenario 2 del spec 1).
- Sin test de pausa de sync ANTES de entregar la primera captura.
