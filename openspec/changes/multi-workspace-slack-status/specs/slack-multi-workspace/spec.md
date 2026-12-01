# Delta spec: slack-multi-workspace (nueva capability)

## ADDED Requirements

### Requirement: Persistencia de workspaces sin secretos

El sistema SHALL mantener una lista persistida de workspaces de Slack (`SlackWorkspaceMetadata`: `id`, `name`, `isPrimary`) donde el plist (`UserDefaults`, clave `slackWorkspaces`) contiene SOLO ids, nombres y marca de primario — sin tokens ni ningún secreto — y cada token vive en un ítem de Keychain propio con clave `slack-token.<workspaceId>` (un ítem por workspace, usando los primitivos existentes `KeychainHelper.save/load/delete`). Debe existir exactamente un workspace marcado primario cuando la lista no está vacía, y un id `isPrimary == true` que no aparezca en la lista persistida MUST ignorarse al reconstruir el estado.

#### Scenario: Alta de un segundo workspace

- **WHEN** se añade el workspace "Empresa" con token `xoxp-B` existiendo ya el primario "Slack" con token `xoxp-A`
- **THEN**:
  1. la lista persistida contiene ambas metadata: `[{name: "Slack", isPrimary: true}, {name: "Empresa", isPrimary: false}]` con ids distintos
  2. el plist serializado NO contiene la cadena `xoxp-A` ni `xoxp-B` en ningún valor
  3. el almacén de tokens guarda un ítem con clave `slack-token.<id-de-Empresa>` y valor `xoxp-B`
  4. el ítem del primario `slack-token.<id-de-Slack>` conserva su valor `xoxp-A`

#### Scenario: Remover un workspace

- **WHEN** se elimina el workspace "Empresa"
- **THEN**:
  1. el ítem de token `slack-token.<id-de-Empresa>` se borra del almacén
  2. la metadata de "Empresa" desaparece de la lista persistida
  3. el workspace primario, su metadata y su token quedan intactos
  4. si el workspace removido era el primario, el primero de la lista restante queda marcado `isPrimary == true` y persistido como tal

### Requirement: Migración del token legacy en la primera lectura

El sistema SHALL, en la primera lectura de la lista de workspaces (cuando no hay metadata persistida), migrar el ítem Keychain legacy `slack-token`: crear el workspace primario con ese token bajo la clave `slack-token.<id>`, eliminar el ítem legacy y persistir la metadata. La migración MUST ser idempotente (una segunda lectura no crea ni duplica nada) y el getter `SlackService.token` MUST seguir devolviendo el token del workspace primario (o `nil` si no hay), de modo que todos los callers existentes (`IntegrationsSettingsView.loadCredentials`, `requestSlackDNDSnooze`) funcionan sin cambios.

#### Scenario: Primera lectura con token legacy presente

- **WHEN** no existe metadata persistida y el almacén de tokens contiene `slack-token = "xoxp-A"`
- **THEN**:
  1. se crea un workspace con `isPrimary == true` y id estable (UUID persistido)
  2. el token queda legible en la clave `slack-token.<id-creado>` con valor `xoxp-A`
  3. el ítem legacy `slack-token` se elimina SOLO tras confirmar (`errSecSuccess`) que el token quedó persistido bajo la nueva clave — si el save falla, el legacy se conserva intacto y la migración se reintenta en el próximo arranque (nunca se pierde el token del usuario)
  4. la metadata se persiste, de modo que una segunda lectura devuelve el mismo workspace sin volver a tocar el ítem legacy (que ya no existe)

#### Scenario: Instalación limpia y instalaciones ya migradas

- **WHEN** se lee la lista sin metadata persistida y sin ítem legacy `slack-token`
- **THEN** la lista resultante está vacía y nada se persiste

- **WHEN** ya existe metadata persistida
- **THEN** la lectura devuelve esa lista tal cual, sin ejecutar la migración ni leer el ítem legacy

### Requirement: Gestión de workspaces desde Settings → Integrations

La tarjeta Slack de Settings → Integrations SHALL mostrar la lista de workspaces conectados (una fila por workspace con su nombre, badge "Primario" en el marcado como tal), con acciones para marcar otro workspace como primario, quitar un workspace, y añadir un workspace nuevo reutilizando el flujo de captura de token existente (campo seguro con prompt `xoxp-...`, botón de probar conexión vía `auth.test`). El nombre del workspace añadido MUST autocompletarse con el campo `team` de la respuesta de `auth.test` cuando esté disponible. Todos los controles nuevos MUST localizarse en en/es/pt con claves `integrations_slack_workspace_*` vía el mecanismo existente `AppLanguage.localizedString`/`LocalizedText`.

#### Scenario: Añadir un workspace desde la UI

- **WHEN** el usuario abre el flujo de añadir workspace, introduce el token `xoxp-B` y la validación `auth.test` responde ok con `team = "Acme"`
- **THEN**:
  1. el workspace se añade con nombre "Acme" (o el nombre editado por el usuario si lo cambió) y NO se marca primario
  2. el flujo de captura de token reutiliza la validación existente (prefijo `xoxp-`, `testConnection`)
  3. la lista de la UI muestra la fila nueva junto a las existentes

#### Scenario: Marcar primario y quitar

- **WHEN** el usuario marca "Acme" como primario
- **THEN**:
  1. "Acme" queda `isPrimary == true` y el primario anterior pasa a `isPrimary == false` en la misma persistencia
  2. el getter `SlackService.token` devuelve a partir de ese momento el token de "Acme"

- **WHEN** el usuario quita "Acme"
- **THEN** la fila desaparece, su token se borra del almacén y el primario restante es el primero de la lista (ver Requirement de remoción)
