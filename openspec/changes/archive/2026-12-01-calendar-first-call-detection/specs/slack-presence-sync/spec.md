# Delta Spec: slack-presence-sync (ADDED)

## ADDED Requirements

### Requirement: El status de Slack se restaura, no se borra

Al terminar una llamada/reunión que seteó el status de Slack, el sistema SHALL restaurar el status previo guardado al momento de sobrescribir (patrón Zoom-to-Slack: "Lunch" vuelve tras la llamada), no limpiarlo a vacío. Antes de cualquier clear o restore, SHALL leer `users.profile.get` y verificar que el status vigente es el que Focally puso; si el usuario lo cambió a mano, el status manual SHALL respetarse y NO tocarse (lección slack.green: sin el check se borra el status manual del usuario).

#### Scenario: Status manual antes de la llamada
- WHEN el usuario tiene status manual "Lunch", inicia una reunión que setea "En llamada", y la reunión termina
- THEN el status se restaura a "Lunch"; si en cambio el usuario cambió el status durante la reunión, ese cambio manual queda intacto

#### Scenario: Llamada con status vacío previo
- WHEN no había status previo al iniciar la llamada
- THEN al terminar se limpia a vacío (caso trivial del restore)

### Requirement: El override manual pausa el sync durante esa reunión

Si el usuario setea manualmente un status mientras Focally tiene uno propio activo, Focally SHALL pausar su sync de status hasta el fin de la reunión/transition vigente (patrón Clockwise) y SHALL reintentar recién en la siguiente transición. La notificación de ese pausa SHALL ser visible (log o UI).

#### Scenario: Usuario cambia status a mitad de reunión
- WHEN durante la reunión el usuario reemplaza el status de Focally con uno manual
- THEN Focally no lo sobrescribe durante el resto de esa reunión; en la siguiente transición retoma el sync normalmente

### Requirement: Snooze de Slack DND expira naturalmente

Para silenciar notificaciones de Slack durante una llamada, el sistema SHALL usar `dnd.setSnooze` con duración hasta el fin estimado de la reunión y SHALL dejar que expire naturalmente. Queda PROHIBIDO usar `dnd.endSnooze`/`dnd.endDnd` como mecanismo de release: probado en la API, `endSnooze` destruye la ventana programada de DND vigente (p. ej. el schedule de fin de semana), mientras que la expiración natural la preserva.

#### Scenario: Reunión dentro de un schedule de DND del usuario
- WHEN el usuario tiene DND programado (p. ej. no molestar de 15:00 viernes a lunes 00:00) y Focally setea un snooze por una reunión
- THEN al expirar el snooze el schedule programado permanece intacto (`dnd.info` conserva `next_dnd_start_ts`/`next_dnd_end_ts` originales)

#### Scenario: Reunión termina antes del snooze
- WHEN la llamada termina 10 min antes de la expiración del snooze
- THEN no se llama endSnooze; el snooze se deja expirar (máximo 10 min extra de silencio, documentado como trade-off)

### Requirement: Recuperación de DND huérfano al relanzar

Al launch de la app y al wake del sistema, Focally SHALL detectar DND activo huérfano (quedó ON por un quit/crash durante llamada) y ofrecer/limpiar la desactivación si es residuo propio (patrón Focusmo "stuck-DND recovery"), distinguiéndolo del Focus activado manualmente por el usuario, que SHALL respetarse. Verificación de residuo propio: registro de ownership persistido o heurística de sesión previa.

#### Scenario: Crash con DND ON
- WHEN la app crashea durante una llamada con Focus activado y se relanza después
- THEN al launch detecta el Focus ON sin dueño vivo, lo limpia y notifica; el Focus manual del usuario NO se limpia

### Requirement: Límites de la API de Slack respetados

El cliente de Slack SHALL respetar: `status_text` ≤100 caracteres sin markup (con `:emoji:` permitido); user token `xoxp-` con scope `users.profile:write` (bot token `xoxb-` retorna `not_allowed_token_type`); `status_expiration` como Unix timestamp de respaldo (expiration = fin estimado de reunión + margen) para autolimpieza si el proceso muere. La competencia con las automatic statuses nativas de Slack (huddle/focus/after hours) SHALL documentarse: esas solo aplican cuando no hay status seteado.

#### Scenario: Texto de reunión muy largo
- WHEN el título del evento tiene 140 caracteres
- THEN el status se trunca a ≤100 caracteres antes de llamar `users.profile.set`

#### Scenario: Proceso muere con status puesto
- WHEN Focally muere inesperadamente durante una llamada con status "En llamada"
- THEN la expiration previamente seteada limpia el status solo, sin intervención

### Requirement: Alcance y límites del bloqueo de notificaciones

"Silenciar notificaciones" SHALL implementarse como Focus del sistema (vía shortcut firmado, TASK-060) + snooze de Slack. SHALL documentarse en UI que las notificaciones Time Sensitive pueden atravesar el Focus (Apple HIG: interruption level Time Sensitive rompe Focus si el usuario lo permite) — el bloqueo no es absoluto. `NSApplication.presentationOptions` SHALL NOT usarse como mecanismo de silencio (solo afecta la propia app, no las notificaciones del sistema).

#### Scenario: Notificación Time Sensitive durante reunión
- WHEN llega una notificación marcada Time Sensitive durante el Focus de reunión
- THEN puede mostrarse (comportamiento del sistema); la UI de Focally documentó previamente este límite

---

## Reconciliation — shipped v0.14.0–v0.14.7 (2026-12-01)

- **Fallback-to-clear** (v0.14.7, c0651f0): toda salida del restore que NO sea un mismatch manual cae a `clearStatus()` — snapshot nil, profile-fetch fallido dos veces (un retry de 2 s), o write de restore fallido. Un status "En llamada" clavado es el peor fallo, peor que borrar. Outcomes: `SlackStatusRestoreOutcome` (restored / clearedAsFallback / keptManualStatus / unavailable) — `PresenceCoordinator.swift:94-106`; implementación — `SlackService.swift:388-483`. `clearStatus` reintenta 2 intentos con backoff de 2 s y emite `slack.clear:requested` / `slack.clear:failed` — `SlackService.swift:264-340`.
- **Recuperación de DND huérfano al relanzar** (cierre 2026-12-01, 2256196): marcador persistido `FocallyOwnedSystemDND` + `reconcileOwnedSystemDNDAtLaunch` — `DNDReliabilityService.swift:244-263`, `OnItFocusApp.swift:103-107`; el Focus manual del usuario jamás setea el marcador y queda intacto. Wake: `OnItFocusApp.swift:86-89` → `calendarService.reconcileAfterWake()` — `CalendarSlackIntegrationService.swift:346-359`.
- **Reconciliación en reconexión** (4.4): `reapplyActivePresence()` al validar Slack en launch/reconexión — `OnItFocusApp.swift:114-118`, `PresenceCoordinator.swift:335-338`.
- **Snooze natural** implementado con `dnd.setSnooze` y expiración natural; `dnd.endSnooze` PROHIBIDO — invariantes documentados en `SlackService.swift:104-107`.
