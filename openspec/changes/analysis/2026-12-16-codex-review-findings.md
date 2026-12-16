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

---

# Ronda 2 — re-review de 38de796 (2026-12-16)

Veredicto: 5 PASS, 5 sub-casos P1 residuales. Estático, solo lectura.

## R1 · Llamada corta / cadena de presencias
- a) Captura tardía todavía se guarda si no ha empezado otra captura (aunque la presencia terminó). PresenceCoordinator.swift:405 · SlackService.swift:590.
- b) Si A escribió "Planning" y B la sustituye con su GET pendiente, el reset pierde el registro de escritura de A → al reposo queda "Planning" y no se restaura el original. El test actual EXIGE el comportamiento incorrecto (SlackStatusRestoreTests.swift:381). Requerido: al volver a reposo se restaura el estado ORIGINAL del usuario (pre-racha de presencias), no un intermedio — encadenar/reutilizar la captura de inicio de racha.

## R2 · Reaplicación durante la primera escritura
- `didWriteStatusForPresence` pasa a true ANTES de completar el SET; referencia por workspace se actualiza al terminar → reaplicación en ese intervalo lee el perfil previo y declara falso cambio manual; al llegar el SET la llamada termina sin restaurar. Además un GET de confirmación fallido pausa el resto de la presencia. PresenceCoordinator.swift:313,325 · SlackService.swift:402,778 · SlackStatusRestoreTests.swift:705. Requerido: marcar written solo tras SET completo; GET fallido no pausa definitivo.

## R3 · Restauración de A sobre B
- A termina con su GET de restauración pendiente; B captura y escribe; el GET de A observa el estado de B y la comparación contra la referencia ACTUAL (de B) pasa → A sobrescribe B. SlackService.swift:682,721,738. Requerido: comparar contra la referencia vigente AL INICIAR la restauración de A (capturada en su cierre), o descartar la restauración de A si la presencia cambió (generación).

## R4 · Cambio de meeting ID con llamada ya ganadora
- Llamada ganadora con sync pausado por cambio manual: aparecer/desaparecer reunión ejecuta reset completo y re-captura → sobrescribe el estado manual sin cambio de presencia ganadora. PresenceCoordinator.swift:405,511. Requerido: reset completo solo si cambia el TIPO de presencia ganadora; test debe asertar también ausencia de GET/restore.

## R6 · Gate de reintentos DND
- El defer libera isRetryingDeactivation cuando SALE la tarea cancelada; si sigue suspendida y una segunda liberación falla antes, el guard descarta sus reintentos y nadie los reprograma → Focus puede quedar encendido. Requerido: reemplazar boolean+defer por contador de época/generación; la segunda liberación programa reintentos propios. Test debe forzar el orden adverso (segunda liberación ANTES de que salga la primera tarea).
