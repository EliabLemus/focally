# Delta spec: slack-presence-fanout (nueva capability)

## ADDED Requirements

### Requirement: Fan-out de presencia a todos los workspaces conectados

En cada transición de presencia (call started/ended, enfoque manual, reunión), el sistema SHALL aplicar la operación de Slack — `setStatus` (`users.profile.set`), `setSlackDNDSnooze` (`dnd.setSnooze`), `saveCurrentStatus` (`users.profile.get`), `restoreSavedStatus`, `confirmFocallyStatusStillLive`, `clearStatus`, `setSlackFocusStatus` y `clearStatusSynchronously` — a TODOS los workspaces con token no vacío, no solo al primario. El fan-out MUST ocurrir dentro de la capa Slack (`SlackService`), sin cambios de firma en el protocolo `PresenceSlackServicing` ni en `PresenceCoordinator.swift`. Con un único workspace el comportamiento observable MUST ser idéntico al actual (v0.14.7).

#### Scenario: setStatus con dos workspaces

- **WHEN** llega una transición de presencia y el coordinador llama `setStatus(text:expirationTimestamp:taskEmoji:fallbackEmoji:)` con dos workspaces conectados (`xoxp-A` primario, `xoxp-B`)
- **THEN**:
  1. el transportista recibe exactamente UN `users.profile.set` con `Authorization: Bearer xoxp-A` y UNO con `Authorization: Bearer xoxp-B`, con el mismo cuerpo de profile (texto truncado a 100, emoji, expiración)
  2. ninguna puerta serializa las llamadas: la petición a B sale aunque A aún no haya respondido
  3. si ambos responden ok, `isConnected == true`, `connectionError == nil` y `lastStatusText` queda con el texto aplicado

#### Scenario: DND snooze con dos workspaces

- **WHEN** el coordinador solicita snooze de DND (`requestSlackDNDSnooze(minutes:)`) con dos workspaces conectados
- **THEN**:
  1. el transportista recibe un `dnd.setSnooze` con `Bearer xoxp-A` y otro con `Bearer xoxp-B` (mismo `num_minutes`)
  2. `dnd.endSnooze` NO se llama como ruta de release (los snoozes expiran naturalmente; prohibición vigente)

#### Scenario: save/restore con dos workspaces

- **WHEN** inicia la presencia (`saveCurrentStatus`) con A devolviendo el perfil `("En reunión", ":spiral_calendar_pad:", 0)` y B devolviendo `("", "", 0)`, y luego termina la presencia (`restoreSavedStatus`)
- **THEN**:
  1. A se restaura a `("En reunión", ":spiral_calendar_pad:")` y B a `("", "", )` — cada workspace a SU snapshot
  2. si el perfil vivo de B ya no coincide con lo que Focally escribió (cambio manual), B NO se escribe y el resultado agregado del restore es `.keptManualStatus`
  3. con fallo de restore en un workspace, ese workspace cae a `clearStatus` (fallback vigente) sin impedir el restore del otro

### Requirement: Aislamiento de fallo y diagnóstico por workspace

Un fallo de un workspace (token inválido, red, 429 persistente) MUST NOT bloquear ni cancelar las operaciones de los demás workspaces. Cada fallo por workspace SHALL emitir un `SlackWorkspaceDiagnosticEvent` (`workspaceId`, `workspaceName`, código de operación) reutilizando el patrón de `callPresenceEventSink` de `SlackService` (`SlackService.swift:278-287`): código a `os.log` (`Logger.callDetection`), sink opcional inyectable para tests, entrega en main. La agregación de resultados MUST preservar la semántica de un solo workspace: `isConnected`/éxito si al menos un workspace tuvo éxito; fallo (y `connectionError`) solo si TODOS fallan o no hay tokens.

#### Scenario: Fallo aislado en setStatus

- **WHEN** durante un `setStatus` con A y B conectados, A responde `{"ok": false, "error": "invalid_auth"}` y B responde ok
- **THEN**:
  1. B completó su escritura (la petición de B no se cancela ni se retrasa por el fallo de A)
  2. el agregado es éxito: `isConnected == true`, `connectionError == nil`, el completion del caller recibe `.success`
  3. se emite exactamente UN `SlackWorkspaceDiagnosticEvent` con `workspaceId == <id-A>` y código de fallo de status, observable vía el sink de diagnóstico
  4. NO se emite evento diagnóstico para B
  5. `CallPresenceEvent` y `CallPresenceEvent.allCases` quedan sin cambios (cero casos nuevos)

#### Scenario: Todos los workspaces fallan

- **WHEN** A y B responden ambos con error durante `setStatus`
- **THEN**:
  1. se emite un evento diagnóstico por cada workspace (dos)
  2. el agregado es fallo: `isConnected == false`, `connectionError` con el mensaje del primer fallo, y el completion recibe `.failure`

### Requirement: Rate limit por token con SlackAPIClient como única gate

El sistema SHALL mantener el choke point de 429/`Retry-After` exclusivamente en `SlackAPIClient` (sin lógica de gate nueva en `SlackService`), con estado de rate limit POR TOKEN: cada workspace opera sobre su propia instancia de `SlackAPIClient`, de modo que un 429 en el workspace A bloquea solo los métodos de A hasta el deadline y nunca los del workspace B.

#### Scenario: 429 en un workspace no bloquea al otro

- **WHEN** A recibe HTTP 429 con `Retry-After: 60` en `users.profile.set`, B responde ok, y llega una segunda transición dentro del deadline de 60s
- **THEN**:
  1. B recibe su segunda `users.profile.set` (no afectada por el 429 de A)
  2. A NO emite petición nueva (la gate por método de SU instancia de `SlackAPIClient` la retiene)
  3. al avanzar el reloj inyectable más allá del deadline, la siguiente transición de A sí emite su `users.profile.set`
  4. `SlackAPIClient.swift` no contiene cambios de lógica de gate respecto a main (la per-tokenización se logra por instanciación, no por edición)

### Requirement: El pipeline de presencia no cambia

La implementación MUST dejar `PresenceCoordinator.swift` byte-idéntico a main: cero ediciones al archivo, cero cambios de firma en `PresenceSlackServicing`, cero cambios en las extensiones `SlackService: PresenceSlackServicing` definidas ahí (`requestSlackDNDSnooze`, `PresenceCoordinator.swift:157`).

#### Scenario: Diff vacío sobre el coordinador

- **WHEN** se compara la rama contra main al terminar el change
- **THEN**:
  1. `git diff main --stat -- Sources/Focally/Services/PresenceCoordinator.swift` no produce salida
  2. `grep -c "requestSlackDNDSnooze" Sources/Focally/Services/PresenceCoordinator.swift` sigue encontrando la implementación en la línea original
  3. la suite completa `xcodebuild test -scheme Focally -destination 'platform=macOS'` termina con exit 0, incluyendo los tests existentes del coordinador (`CallPresenceCoordinatorTests`)
