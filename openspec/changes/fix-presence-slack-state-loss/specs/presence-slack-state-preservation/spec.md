# Delta: presence-slack-state-preservation

## ADDED Requirements

### Requirement: Captura del estado previo vía protocolo SHALL ejecutar el método real

El protocolo `PresenceSlackServicing` declara `saveCurrentStatus(completion:)` y no provee implementación por defecto; toda llamada por referencia de protocolo ejecuta el fetch real de perfiles de `SlackService`.

#### Scenario: Primera escritura espera la captura
- **WHEN** `overwriteSlackStatus` ejecuta la primera escritura de una presencia (no `didOverrideStatusForPresence`)
- **THEN** la secuencia completa es: (1) `saveCurrentStatus` inicia el fetch real vía protocolo, (2) la escritura NO ocurre hasta recibir la completion, (3) al llegar la completion se ejecuta el `write()`, (4) si la presencia ya terminó o el sync se pausó antes de la completion, la escritura se descarta sin error visible

#### Scenario: El test ejerce la ruta del protocolo
- **WHEN** el test de restauración usa un double que conforma `PresenceSlackServicing` SIN implementar `saveCurrentStatus(completion:)`
- **THEN** la compilación falla (no existe default vacío que la silencie)

### Requirement: La salida a reposo con override manual detectado SHALL conservar el estado de Slack

`applyIdle()` con `slackStatusSyncPausedForPresence == true` finaliza la presencia y libera DND del sistema sin ninguna escritura de perfil en Slack (ni `clearStatus()` ni `restoreSavedStatus()`).

#### Scenario: Usuario cambió su estado durante la llamada
- **WHEN** se detectó cambio manual (`slackStatusSyncPausedForPresence == true`) y la presencia termina vía `applyIdle()`
- **THEN** (1) no se invoca `clearStatus()`, (2) no se invoca `restoreSavedStatus()`, (3) `releaseOwnedDND()` sí se ejecuta, (4) el estado de Slack del usuario queda intacto en todos los workspaces

### Requirement: Toda escritura y restauración de Slack SHALL ser segura frente a carreras de captura

Ninguna secuencia de captura pendiente, reaplicación o transición rápida puede borrar el estado manual del usuario ni restaurar un snapshot de una presencia ya terminada. (Hallazgos 1-4 del review Codex 2026-12-16, openspec/changes/analysis/2026-12-16-codex-review-findings.md.)

#### Scenario: Llamada termina mientras la primera captura sigue pendiente
- **WHEN** inicia una llamada con estado manual "Almuerzo", la captura (`users.profile.get`) no ha respondido y la llamada termina
- **THEN** (1) `applyIdle()` NO ejecuta `clearStatus()` (no hay snapshot capturado ni overwrite hecho), (2) cuando la captura tardía responde se descarta, (3) "Almuerzo" queda intacto

#### Scenario: Reaplicación durante la primera captura
- **WHEN** `reapplyActivePresence()` corre mientras la primera captura sigue pendiente y su consulta devuelve antes que la captura
- **THEN** (1) no se declara override manual comparando contra la marca vacía, (2) la primera escritura ocurre después de la captura original, (3) el callback de reaplicación verifica generación y descarta la escritura si la presencia ya terminó

#### Scenario: Capturas de dos presencias consecutivas responden en orden invertido
- **WHEN** las capturas de la presencia A y B están pendientes y la de B responde primero, y A responde cuando B ya está activa
- **THEN** (1) la respuesta de A NO sobrescribe los snapshots guardados por B, (2) al terminar B se restaura el snapshot de B, no el de A

#### Scenario: Reunión de calendario termina con override manual detectado
- **WHEN** se detectó cambio manual durante una reunión y la reunión termina vía `calendarMeetingUpdated(nil)` → `applyIdle()`
- **THEN** el reset de los indicadores de pausa NO precede a `applyIdle()` de forma que este ejecute `clearStatus()`; el estado manual queda intacto
