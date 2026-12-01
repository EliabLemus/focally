# Delta Spec: call-reliability (ADDED)

## ADDED Requirements

### Requirement: La desactivación de DND en release se reintenta hasta verificar

Al terminar una llamada u ocasión que poseyó el DND del sistema (`ownsSystemDND == true`), si la escalada de desactivación vía shortcut falla (`escalationFailed(targetActive: false, …)`), `DNDReliabilityService` SHALL programar reintentos con backoff (mínimo 3, primer reintento ≤ 10 s) y SHALL NOT limpiar `ownsSystemDND` hasta que la verificación real (`ControlCenterFocusVerifier` / `defaults read com.apple.controlcenter "NSStatusItem Visible FocusModes" == 0`) confirme la desactivación.

#### Scenario: Shortcut falla al terminar llamada
- WHEN una llamada termina, `runFocusByName` lanza error en el primer intento de desactivación
- THEN `ownsSystemDND` permanece `true`, se programa reintento (≤10 s), y tras la desactivación verificada se limpia el ownership

#### Scenario: Reintento eventualmente exitoso
- WHEN el segundo intento de desactivación tiene éxito
- THEN se registra el evento de confiabilidad correspondiente y `ownsSystemDND == false` solo después de la verificación positiva

### Requirement: El DND externo al callStart se registra para restauración correcta

Si al iniciar una llamada el DND del sistema ya está activo y Focally no lo posee, `PresenceCoordinator` SHALL registrar el estado externo (bitácora en `DNDReliabilityService`) y SHALL liberar solo lo que él activó al terminar la llamada — nunca un DND que no posee, y nunca dejar huérfano uno que sí posee.

#### Scenario: DND manual del usuario antes de la llamada
- WHEN el usuario activó Focus manualmente, inicia y termina una llamada
- THEN el Focus del usuario permanece activo tras la llamada (Focally no lo toca) y no queda ningún ownership registrado

#### Scenario: Huérfano de una desactivación fallida previa
- WHEN el DND activo es residuo de una llamada propia anterior cuya desactivación falló, y `ownsSystemDND` fue retenido por el requisito de reintento
- THEN la siguiente llamada no crea un segundo ownership: reutiliza el existente y el release lo libera una única vez

### Requirement: Cleanup al terminar la app es síncrono durante llamada activa

Al terminar Focally con una llamada activa (o presencia de reunión), el cleanup SHALL ejecutar la desactivación de DND y el clear del status de Slack de forma bloqueante con timeout (≤3 s por operación) antes de que el proceso muera. Queda prohibido dejar estas operaciones como Task async o HTTP fire-and-forget en el path de terminación. Se conserva la garantía del skill focally-dnd-cleanup-on-terminate (revisión de superficies UI: ícono de status bar en idle/active).

#### Scenario: ⌘Q durante una llamada
- WHEN el usuario sale de la app con una llamada activa
- THEN el DND queda desactivado y el status de Slack limpio (o, si la red falla, queda registro del intento con expiration corto), verificable en Control Center y Slack tras el quit

### Requirement: El clear del status de Slack se reintenta y se reconcilia

Al terminar una llamada, `clearStatus()` SHALL reintentar con backoff corto (≥2 intentos) ante fallo de red/rate-limit, y `reapplyActivePresence()` SHALL ejecutarse también cuando Slack reconecte a mitad de sesión (no solo en launch).

#### Scenario: Red caída al colgar
- WHEN la llamada termina y `clearStatus()` falla por red
- THEN se reintenta (≥2 intentos con backoff) y si Slack reconecta a mitad de sesión, la reconciliación limpia el status residual

### Requirement: La query vacía transitoria no provoca fin de llamada espurio

En `SystemCallProcessAttributor.capturingBundleIdentifiers()`, una respuesta con lista de procesos vacía SHALL tratarse igual que un error de query: reintentar (3×20 ms) y, de persistir el vacío, aplicar `fallbackClients(queryFailed: true, anyInputDeviceRunning:)` en vez de retornar `[]` directamente.

#### Scenario: coreaudiod devuelve lista vacía transitoria a mitad de llamada
- WHEN durante una llamada activa la query `prs#` retorna éxito con lista vacía y `anyInputDeviceRunning() == true`
- THEN `confirmCallEnd` NO dispara `onCallEnded`; el cliente sentinela `unknown.capture` mantiene la llamada activa

### Requirement: Cancel real de pendingEnd en producción

El `MediaDeviceCallDetector` en producción SHALL inyectarse con un `cancel` real (cancelación del work item), o la rama else de `evaluate()` SHALL cancelar `pendingEndID` explícitamente cuando la llamada continúa, de modo que un handoff de dispositivo a mitad de llamada no dispare confirmCallEnd.

#### Scenario: Handoff de audio durante llamada
- WHEN ocurre un blip transitorio de captura vacía y antes del vencimiento del end-grace llega un evento que restaura la captura
- THEN el pendingEnd pendiente queda cancelado y no se emite `onCallEnded`

---

## Reconciliation — shipped v0.14.0–v0.14.7 (2026-12-01)

- **Sentinela keyed a verdad de proceso** (v0.14.5/6): la query vacía transitoria cae a `fallbackClients(queryFailed: true, …)` — `MediaDeviceCallDetector.swift:822-825` —, pero el sentinela resultante solo sostiene la llamada mientras `kAudioProcessPropertyIsRunningInput == 1` en algún proceso (`capturingBundles` — :750-773) y, si es la única atribución, un cinturón de silencio VAD de 20 s lo expira con input silencioso (`applyingSentinelQuietBelt` — :341-361). El estado de dispositivo YA NO es señal de captura (scope ignorado en macOS 26). Ver call-detection/spec.md §Reconciliation.
- **Release silencioso sin efecto** (cierre 2026-12-01, 2256196): un shortcut de release exitoso (exit 0) cuyo Focus sigue activo ahora agenda los reintentos 4.1 — `verify()` mismatch guard, `DNDReliabilityService.swift:307-315`.
- **Reconcile al launch** (cierre 2026-12-01, 2256196): el ownership persiste (`FocallyOwnedSystemDND`) y `reconcileOwnedSystemDNDAtLaunch(hasActiveRestoredSession:)` libera el residuo propio tras crash/kill — `DNDReliabilityService.swift:244-263`, cableado en `OnItFocusApp.swift:103-107`. El wake ya estaba cubierto: `OnItFocusApp.swift:86-89` → `calendarService.reconcileAfterWake()` → `calendarMeetingUpdated` → release.
- **Backoff shipeado**: [5, 10, 20] s — `DNDReliabilityService.swift:53-54`.
