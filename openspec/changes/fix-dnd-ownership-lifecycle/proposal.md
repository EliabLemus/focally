# fix-dnd-ownership-lifecycle

## Intent

La propiedad del DND se pierde o se daña en el ciclo de vida: al salir, la marca de propiedad se limpia antes de que macOS confirme la desactivación (ventana sin reparación de huérfanos) y el cierre durante una llamada apaga DND externo; al arrancar, la sesión se restaura antes de cablear los servicios de DND, forzando la rama legacy.

## What Changes

- Al liberar DND (PresenceCoordinator.swift:578), el borrado de la marca de propiedad se delega al `DNDReliabilityService`, que la ejecuta solo después de verificar que el DND realmente se desactivó; el coordinador ya no limpia `ownsSystemDND` por adelantado.
- `callDetectionCleanupOnTerminate` (PresenceCoordinator.swift:407) consulta la propiedad registrada antes de solicitar la desactivación síncrona: si el DND era externo, no se desactiva.
- En `applicationDidFinishLaunching` (OnItFocusApp.swift:94), las asignaciones de `reliabilityService` y `dndOwnershipLedger` se mueven ANTES de `timerService.restoreSessionIfNeeded()`; la reconciliación de DND huérfano sigue después de restaurar.

BREAKING: no.

## Capabilities

### Nuevas
- `dnd-ownership-lifecycle`: la propiedad del DND se registra, verifica y libera de forma atómica a lo largo de activación, desactivación, cierre y arranque.

### Modificadas
- (ninguna — primer spec para esta capability)

## Impact

- `Sources/Focally/Services/PresenceCoordinator.swift` (liberación + terminate path)
- `Sources/Focally/Services/DNDReliabilityService.swift`, `Sources/Focally/Services/DNDService.swift`
- `Sources/Focally/OnItFocusApp.swift` (orden de arranque)
- `Tests/FocallyTests/DNDReliabilityTests.swift`
