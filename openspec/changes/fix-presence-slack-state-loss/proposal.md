# fix-presence-slack-state-loss

## Intent

Focally destruye el estado de Slack elegido por el usuario en dos rutas: la captura del estado previo nunca se ejecuta vía protocolo (firma divergente con default vacío) y la salida a reposo borra un cambio manual detectado. Ambas son pérdida silenciosa de datos del usuario en producción.

## What Changes

- `PresenceSlackServicing.saveCurrentStatus()` exige la firma con completion (`saveCurrentStatus(completion: ((SlackStatusSnapshot?) -> Void)?)`) y se elimina la implementación por defecto vacía de la extensión del protocolo (PresenceCoordinator.swift:112).
- La primera escritura de estado de una presencia se encadena a la completion de la captura; si la presencia ya terminó o cambió antes de que llegue la respuesta, la escritura se descarta.
- En `applyIdle()`, la rama con `slackStatusSyncPausedForPresence == true` finaliza la presencia y libera DND SIN llamar `clearStatus()` — el estado manual del usuario se conserva.
- `SlackService.saveCurrentStatus(completion:)` pasa a conformar el requisito del protocolo (se elimina el default `= nil` del parámetro si hace falta para la conformancia exacta).

BREAKING: no (protocolo interno del módulo).

## Capabilities

### Nuevas
- `presence-slack-state-preservation`: captura previa garantizada y respeto del estado manual en toda transición de presencia.

### Modificadas
- (ninguna — primer spec para esta capability)

## Impact

- `Sources/Focally/Services/PresenceCoordinator.swift` (protocolo + `overwriteSlackStatus` + `applyIdle`)
- `Sources/Focally/Services/SlackService.swift` (firma de `saveCurrentStatus`)
- `Tests/FocallyTests/SlackStatusRestoreTests.swift`, `Tests/FocallyTests/CallPresenceCoordinatorTests.swift`
