# Delta: dnd-ownership-lifecycle

## ADDED Requirements

### Requirement: La marca de propiedad del DND SHALL sobrevivir hasta la desactivación verificada

Al liberar DND, el coordinador no limpia `ownsSystemDND` por adelantado; el `DNDReliabilityService` borra la marca de propiedad solo después de verificar externamente que el DND del sistema quedó desactivado.

#### Scenario: Termina el proceso entre la solicitud y la confirmación
- **WHEN** el proceso termina después de solicitar la desactivación propia pero antes de recibir la confirmación externa
- **THEN** (1) la marca de propiedad persistida sigue presente, (2) al relanzar, la reconciliación de huérfanos la detecta y repara el DND

#### Scenario: Liberación ordinaria
- **WHEN** la presencia termina y `applySystemDND(shouldActivate: false)` libera el DND propio
- **THEN** (1) se solicita la desactivación, (2) `ownsSystemDND` se limpia SOLO tras la confirmación externa, (3) el registro persistido se borra después de esa confirmación

### Requirement: El cierre durante llamada SHALL preservar el DND externo

`callDetectionCleanupOnTerminate` consulta la propiedad registrada antes de `performSynchronousDeactivationCleanup`: si el DND activo es externo (registrado como del usuario), no se desactiva.

#### Scenario: Cierre con DND externo
- **WHEN** la app termina durante una llamada y el DND activo fue registrado como externo
- **THEN** (1) no se solicita la desactivación síncrona, (2) el estado de Slack sí se limpia bloqueante como hoy

### Requirement: Los servicios de DND SHALL estar cableados antes de restaurar la sesión

En `applicationDidFinishLaunching`, `dndService.reliabilityService` y `presenceCoordinator.dndOwnershipLedger` se asignan antes de `timerService.restoreSessionIfNeeded()`; la reconciliación de huérfanos se mantiene después de restaurar.

#### Scenario: Arranque con sesión vigente y DND habilitado
- **WHEN** la app arranca con una sesión de foco restaurada cuyo modo exige DND
- **THEN** (1) la activación usa la ruta shortcut-first de macOS 14+ (no la rama legacy), (2) la reconciliación de huérfanos corre después y respeta la marca de propiedad previa
