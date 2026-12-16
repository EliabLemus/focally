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

---

# Ronda 3 — re-review de 5e2b07a (2026-12-16)

Veredicto: R1a PASS. R1b/R2/R3 P1 de código. R4/R6 solo gaps de test.

## R1b · Cambio de ganadora con captura inicial pendiente
- Cambio de ganadora solo incrementa contador, deja `pendingStatusWrite` intacto; foco manual escribe directo. GET de A responde tras entrar foco manual → escribe `Planning` encima del foco (misma racha). Además el test de confirmación obsoleta devuelve el snapshot viejo, descartaría por mismatch sin comprobar generación. PresenceCoordinator.swift:392,636,753 · SlackStatusRestoreTests.swift:383,735-743.
- Requerido: el callback de captura verifica generación/identidad de ganadora al ejecutarse; la escritura encolada se cancela si la ganadora cambió (incl. foco manual). Test: GET de A respondiendo DESPUÉS del cambio de ganadora a foco manual — no debe escribir.

## R2 · SET encolado
- Primer callback marca `didWriteStatusForPresence=true` antes de validar su racha y lanza el segundo SET; B sustituye A con SET pendiente → restauración con referencia A puede fijar B; SET fallido también llama done(). PresenceCoordinator.swift:364,421-428,673 · SlackStatusRestoreTests.swift:802-809,1082.
- Requerido: done()/didWrite solo tras SET exitoso Y racha vigente; restauración siempre usa referencia de la ÚLTIMA escritura confirmada, no de A.

## R3 · Ambigüedad de perfil idéntico + fallback
- Si A y B escriben el mismo status, los controles de igualdad pasan y A restaura encima de B. Y si ambos GET de A fallan tras escribir B, el fallback borra B sin validar referencia. SlackService.swift:747,755-763,780.
- Requerido: referencia de restauración ligada a la racha/escritura específica (no solo igualdad de perfil); fallback clear solo si la referencia vigente sigue siendo la de A.

## R4 (test-only) · Test no cubre la rama llamada→reunión con pausa heredada
- Comportamiento actual (sync pausada hasta reposo) es seguro; añadir test que aserte ausencia de GET/SET en esa rama.

## R6 (test-only) · Test de época no verifica unicidad ni estado terminal
- Añadir: exactamente un intento 1 programado tras liberar ambas tareas; esperar estado terminal de T2 (siguiente backoff aparcado) antes de terminar el test.

---

# Ronda 4 — re-review de e6fd01c (2026-12-16)

Veredicto: R4 PASS, R6 PASS (P3 cobertura). R1b/R2/R3 siguen P1 — clases de carrera distintas tras cada parche. Diagnóstico estructural: el pipeline de estado de Slack está parcheado con tokens/generaciones ad-hoc; cada parche abre una ventana nueva. Se requiere REESTRUCTURA, no ronda 5 de parches.

## R1b (P1) · Reposo tras SET directo de foco manual no restaura
- Foco manual escribe directo dejando `didWriteStatusForPresence=false`; con `didOverrideStatusForPresence=true`, `applyIdle()` omite la restauración → usuario pierde "Lunch" aunque la captura llegó. PresenceCoordinator.swift:803,762. Test: extender winnerChangeToManualFocus con regreso a reposo.

## R2 (P1) · Restauración mezcla perfil de A con token de B; pump de racha vencida
- a) A confirmada, B escribe texto distinto, reposo antes del callback de B → restauración captura perfil de A + token de B; GET devuelve B → "cambio manual" → "Lunch" sin restaurar. Test actual usa el mismo payload para A y B (no distingue). SlackService.swift:739,811.
- b) Callback de racha vencida ejecuta `pumpPendingStatusWrite()` → puede enviar SET de la racha vieja antes del GET de la nueva y contaminar su snapshot original. PresenceCoordinator.swift:467.

## R3 (P1) · Carrera durante el reintento del borrado
- Ambos GET de A fallan → primer clearStatus falla → B escribe durante la espera → segundo clearStatus se envía sin revalidar el token y borra B. Orden inverso: SET de B (fallido) ya cambia el token → restauración pendiente de A se descarta aunque Slack aún muestre A. SlackService.swift:525,392,822 · tests:1124.

## R6 (P3, test-only) · Repetir conteo de intentos-1 al final del test.

## DECISIÓN (owner-agent): reestructurar el pipeline — serializar TODA mutación de estado de Slack (captura/write/restore/clear) en una cola única en SlackService donde cada operación lleva (streakId, snapshot) y las de rachas vencidas se descartan AL DESCOLAR; restore/clear también encolados. Preferir eliminación de complejidad (una cola) sobre más tokens. Tras esta ronda: release. Si no cae verde, release igual con estos hallazgos como known issues.

---

# Ronda 5 — review de 360e51e (2026-12-16)

Veredicto: R1b/R2a/R3-core PASS. 4 P1 nuevos concretos + 1 P3. ÚLTIMA ronda — tras esta, release.

1. **P1 · Continuación de setStatus sin reanudar:** B reemplaza a A mientras A espera captura/confirmación → callback de A descartado sin invocar (perfiles distintos); con perfiles idénticos A consume la petición de B → runSlackTest queda en .working indefinidamente. SlackService.swift:380,856 · FocusIntegrationService.swift:165. Fix: toda continuación registrada DEBE invocarse exactamente una vez (al descartar el op, invocar su callback con el resultado del descarte; keyed por identidad de op, no igualdad de contenido).
2. **P1 · Fallback clear descartado por racha nueva:** A restaurando, ambos GET fallan, clear de A encolado; B inicia antes de descolar → validación lo descarta aunque A siga siendo la última dueña confirmada → B captura "En llamada" como original. SlackService.swift:705,1113 · test:1268. Fix: el clear de reparación valida contra writeOwnerStreak (última dueña confirmada), no contra la racha actual.
3. **P1 · Éxito parcial multi-workspace borra estado del otro workspace:** X falla (captura+SET), Y tiene éxito → writeOwnerStreak global; reposo encola clear para X sin confirmación allí → borra estado del usuario en X. SlackService.swift:913,1051. Fix: ownership POR WORKSPACE (writeOwnerStreakByWorkspace); clear solo donde hubo confirmación.
4. **P1 · Ganadora sin SET deja vigente la escritura anterior:** foco manual con captura pendiente gana una llamada con callStatusEnabled=false → llamada no modifica desiredStatusWrite → GET regresa, foco sigue siendo racha+deseo → publica su estado tras perder. PresenceCoordinator.swift:477 · SlackService.swift:805. Fix: cambio de ganadora invalida desiredStatusWrite aunque la nueva no escriba (retireDesired en el cambio, no solo en setStatus).
5. **P3 · Ruta residual:** saveCurrentStatus/.capture solo en tests; producción duplica captura en runApplyOp. Consolidar si trivial, o dejar documentado.
