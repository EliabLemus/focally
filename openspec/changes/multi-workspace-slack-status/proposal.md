# Proposal: multi-workspace-slack-status

## Intent

Focally persiste exactamente un token de Slack (ítem Keychain `slack-token`, `SlackService.swift:45`) y todo el pipeline de presencia (status/emoji/DND-snooze) escribe solo en ese workspace. Con un workspace personal + uno de empresa — el caso de uso del CEO — el segundo workspace configurado silenciosamente no recibe nada: ninguna llamada a `users.profile.set` / `dnd.setSnooze` sale hacia él y no hay señal de error. La promesa central del producto (presencia sincronizada en Slack durante llamadas y enfoque) falla para esa persona.

Mandato de arquitectura: el pipeline de presencia acaba de estabilizarse (v0.14.5–v0.14.7). `PresenceCoordinator` y su protocolo `PresenceSlackServicing` (`PresenceCoordinator.swift:70`) NO se tocan; el fan-out vive DENTRO de la capa Slack (fachada `SlackService`), igual que los 429/`Retry-After` ya viven en `SlackAPIClient`.

## What Changes

- **Nuevo `SlackWorkspaceStore`** (`Sources/Focally/Services/SlackWorkspaceStore.swift`): lista observable de workspaces (`SlackWorkspaceMetadata`: `id`, `name`, `isPrimary`) persistida en `UserDefaults` — SOLO ids/nombres/primario, sin tokens. Tokens en Keychain, un ítem por workspace con clave namespaced `slack-token.<workspaceId>`, sobre los primitivos existentes de `KeychainHelper` (`save`/`load`/`delete`). Un seam `SlackTokenStoring` permite a los tests inyectar un almacén en memoria.
- **Migración backward-compatible**: en la primera lectura de la lista (sin metadata persistida), si existe el ítem legacy `slack-token`, se crea el workspace primario con ese token (movido a `slack-token.<id>`, ítem legacy eliminado). El getter/setter `SlackService.token` queda con alcance al workspace primario, así `IntegrationsSettingsView` y la extensión `PresenceSlackServicing.requestSlackDNDSnooze` (`PresenceCoordinator.swift:157`) siguen compilando y funcionando sin cambios.
- **Fan-out dentro de la fachada**: `setStatus`, `setSlackFocusStatus`, `clearStatus`, `saveCurrentStatus`, `restoreSavedStatus`, `confirmFocallyStatusStillLive`, `setSlackDNDSnooze` y `clearStatusSynchronously` iteran TODOS los workspaces con token. Los snapshots de status (`savedStatusSnapshot`, `focallySetStatus`) pasan a diccionarios por workspace; las propiedades públicas existentes conservan el valor del primario.
- **Aislamiento de fallo por workspace**: un token que falla nunca bloquea a los demás; cada fallo emite un `SlackWorkspaceDiagnosticEvent` (`workspaceId`, `workspaceName`, código) reutilizando el patrón de `callPresenceEventSink` (`SlackService.swift:278-287`): `os.log` + sink opcional + hop a main. `CallPresenceEvent` (`Logger.swift:10`) NO se modifica (sus casos y `allCases` quedan intactos).
- **Rate limit por token**: `SlackAPIClient` sigue siendo la ÚNICA gate 429/`Retry-After`; su estado por-método ya es por-instancia, así que el fan-out crea una instancia de `SlackAPIClient` por workspace → estado por-token sin tocar el cliente.
- **Settings → Integrations**: la tarjeta Slack gana la lista de workspaces (nombre, badge Primario, quitar, marcar primario) y "añadir workspace" reutilizando el flujo existente de captura de token (campo seguro + validación `auth.test`); el nombre se autocompleta con el `team` que devuelve `auth.test`. Localización en/es/pt con claves `integrations_slack_workspace_*` siguiendo los patrones existentes.

**BREAKING: ninguno** — firma pública de `SlackService` intacta; call sites de `PresenceCoordinator` sin cambios (verificación por grep en la tarea final).

## Capabilities

- **Nueva:** `slack-multi-workspace` (modelo, persistencia, migración, UI de workspaces)
- **Nueva:** `slack-presence-fanout` (fan-out, aislamiento de fallos, diagnóstico por workspace, rate limit por token)
- **Modificada:** ninguna — la capability `slack-api` (rate limiting por método, ya archivada en `refactor-slack-service-layers`) no cambia: este change la instancia por token.

## Impact

- `Sources/Focally/Services/SlackWorkspaceStore.swift` (nuevo)
- `Sources/Focally/Services/SlackService.swift` (fan-out interno; firmas públicas intactas)
- `Sources/Focally/Services/SlackStatusService.swift` (solo exponer `team` del `auth.test` para auto-nombrar workspaces)
- `Sources/Focally/Views/Settings/IntegrationsSettingsView.swift` (lista de workspaces + añadir/quitar/marcar primario)
- `Sources/Focally/Resources/{en,es,pt}.lproj/Localizable.strings` (claves nuevas)
- Tests nuevos: `Tests/FocallyTests/SlackWorkspaceStoreTests.swift`, `Tests/FocallyTests/SlackMultiWorkspaceFanOutTests.swift`
- SIN cambios: `PresenceCoordinator.swift`, `KeychainHelper.swift`, `SlackAPIClient.swift`, `OnItFocusApp.swift`

## Riesgos y simplificaciones deliberadas

1. Catálogo de emojis: sigue siendo del workspace primario. Un shortcode escrito a otro workspace puede no existir ahí y Slack simplemente no renderiza ese emoji. Upgrade path documentado (catálogo por workspace) — no se construye ahora.
2. `clearStatusSynchronously` (ruta de terminate) recorre los workspaces en serie, cada uno con su timeout — aceptable porque solo corre al morir el proceso.
3. La migración es síncrona en la primera lectura; el nombre por defecto del workspace migrado ("Slack") se actualiza al nombre real de equipo en el próximo `auth.test` exitoso.

## Estado

Implementado en la rama `feat/multi-workspace-slack` (worktree aislado) bajo mandato delegado del owner ("features shipping; decisions delegated"). No push, no merge, no version bump.
