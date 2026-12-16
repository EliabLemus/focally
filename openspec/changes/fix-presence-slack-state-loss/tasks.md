# Tasks

- [ ] 1. Protocolo: cambiar `saveCurrentStatus()` a `saveCurrentStatus(completion: ((SlackStatusSnapshot?) -> Void)?)` en `PresenceSlackServicing` y borrar el default vacío (PresenceCoordinator.swift:80, :112). Verificación: build falla si un conformante no implementa la firma.
- [ ] 2. `SlackService.saveCurrentStatus`: quitar el default `= nil` para que la conformancia sea exacta (SlackService.swift:566). Verificación: `grep "func saveCurrentStatus"` — una sola firma, igual al protocolo.
- [ ] 3. `overwriteSlackStatus`: encadenar la primera escritura a la completion de la captura; descartar la escritura si la presencia terminó o el sync se pausó antes de la completion (PresenceCoordinator.swift:251). Verificación: test con `SlackService` real detrás del protocolo y fetch retrasado — aserta orden captura→escritura y descarte.
- [ ] 4. `applyIdle()`: en la rama `slackStatusSyncPausedForPresence == true`, NO llamar `clearStatus()`; conservar `releaseOwnedDND()` (PresenceCoordinator.swift:508-517). Verificación: extender CallPresenceCoordinatorTests.swift:455 con aserción de cero escrituras de perfil tras `callEnded()`.
- [ ] 5. E2E única: `swift test` completo verde + build Release. Verificación: `swift build -c release && swift test`.
