# Tasks

- [ ] 1. Liberación: mover el borrado de `ownsSystemDND` + registro persistido a `DNDReliabilityService`, condicionado a la desactivación verificada (PresenceCoordinator.swift:578, DNDReliabilityService.swift:242). Verificación: test con verificador diferido que aserta que la marca sobrevive hasta la confirmación.
- [ ] 2. Terminate: en `callDetectionCleanupOnTerminate`, consultar propiedad externa antes de `performSynchronousDeactivationCleanup` y saltarla si es externa (PresenceCoordinator.swift:407). Verificación: test de cierre con DND externo — sin desactivación, con clear de Slack síncrono.
- [ ] 3. Arranque: mover `dndService.reliabilityService` y `presenceCoordinator.dndOwnershipLedger` antes de `restoreSessionIfNeeded()` en OnItFocusApp.swift:94-102; reconciliación de huérfanos después. Verificación: test de arranque con sesión vigente + DND habilitado — ruta shortcut-first ejercida.
- [ ] 4. E2E única: `swift build -c release && swift test` completo verde.
