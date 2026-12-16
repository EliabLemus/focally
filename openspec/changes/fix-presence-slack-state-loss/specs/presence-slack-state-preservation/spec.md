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
