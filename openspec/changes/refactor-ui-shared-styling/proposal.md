# Refactor: adopción de componentes UI compartidos (toggles + cards)

## Intent

La capa UI de Focally (~5,000 líneas, 30+ vistas SwiftUI) ya tiene un design system
(`Color.focally*`, `Font.focally*`, `Views/SharedComponents.swift`) pero su adopción es
parcial: hay 10 `Toggle(...)` crudos fuera del componente compartido y 35
`RoundedRectangle(cornerRadius:)` inline con 7 radios distintos, sin un componente Card.
Esto produce toggles con estilo inconsistente entre pantallas y hace que cualquier cambio
de diseño toque N archivos. Objetivo: consolidar la adopción del design system SIN
cambiar funcionalidad ni comportamiento visible.

## What Changes

- **ADDED** `FocallyCard` en `Views/SharedComponents.swift`: contenedor con padding,
  corner radius y fondo `focallySurfaceContainer*` centralizado.
- **MODIFIED** `FocallyToggleButton`: acepta label opcional (localization key) con el
  layout HStack label+toggle que hoy se repite a mano en las settings views.
- **MODIFIED** 10 sitios de vistas: `Toggle("key", isOn:)` crudos → `FocallyToggleButton`.
- **MODIFIED** sitios de contenedor card-like con radius 12 inline → `FocallyCard`.
  Los botones/pills/radios NO card-like conservan su estilo propio.
- Sin cambios de: comportamiento, lógica de servicios, layouts, i18n keys, accesibilidad.

## Capabilities

- Nueva: ninguna (SharedComponents ya existe).
- Modificada: `ui-shared-components` (nuevo delta en este repo — Focally no tenía spec
  de UI; este change introduce el primer spec de esa capability).

## Impact

- `Sources/Focally/Views/SharedComponents.swift` (+FocallyCard, toggle con label)
- Toggles: `FocusModeEditSheet.swift` (3), `FocusSetupView.swift` (1),
  `CallDetectionSettingsView.swift` (4), `IntegrationsSettingsView.swift` (2)
- Cards (radius-12 containers): ver tasks.md, se lista cada archivo en implementación
  tras grep confirmatorio
- Riesgo bajo: refactor visual mecánico; build + suite completa + snapshot visual
  manual del owner como verificación.

## Non-goals

- Rediseño visual, dark mode, animaciones (no hay evidencia de deuda ahí).
- Migrar los radios 8/16/20/24/28: son botones, pills y sheets con razones propias.
- Split de FocusModeEditSheet/IntegrationsSettingsView en sub-vistas (change aparte).
