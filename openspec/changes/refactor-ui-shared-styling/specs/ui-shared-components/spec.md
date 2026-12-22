# Delta: ui-shared-components

## ADDED Requirements

### Requirement: FocallyCard es el único contenedor card-like

El sistema SHALL proveer `FocallyCard` en `Views/SharedComponents.swift` como contenedor
reutilizable (padding horizontal/vertical fijos, `RoundedRectangle(cornerRadius: 12)`,
fondo `Color.focallySurfaceContainerLow`) y las vistas de contenedor card-like SHALL
usarlo en lugar de componer padding + shape + fill inline.

#### Scenario: contenedor existente migrado sin cambio visual

WHEN una vista card-like migrada (lista confirmatoria en tasks.md) se renderiza en
cualquier modo de apariencia
THEN su jerarquía, contenido, tamaño y colores son idénticos al estado pre-migración,
y el radius/fondo provienen de `FocallyCard`, no de literales inline.

#### Scenario: los no-card conservan su estilo

WHEN un botón, pill, sheet o elemento que no es contenedor card-like se revisa
THEN NO fue migrado a `FocallyCard` y su corner radius/fondo propio permanece intacto.

### Requirement: FocallyToggleButton cubre todos los toggles de settings

`FocallyToggleButton` SHALL aceptar un label opcional (localization key, renderizado con
el mismo estilo de label que usan hoy las settings views) y TODOS los `Toggle(...)` de
`Sources/Focally/Views` SHALL usarlo — no queda ningún `Toggle("` crudo fuera de
`SharedComponents.swift`.

#### Scenario: toggle migrado conserva binding y key

WHEN cada uno de los 10 toggles listados en tasks.md se renderiza y se toggla
THEN el binding mutate el mismo estado que antes, la localization key es la misma
(el texto visible no cambia en en/es/pt) y el estilo del control proviene de
`FocallyToggleButton` (switch, tint `focallyPrimary`).

#### Scenario: label respeta el idioma elegido en la app (bug fix colateral)

WHEN el usuario elige en Settings un idioma distinto al del sistema operativo
THEN el label de cada toggle migrado se renderiza en el idioma elegido
(via `LocalizedText`/`AppLanguage`, no via `LocalizedStringKey` que resuelve contra
`preferredLocalizations` del OS), igual que el resto de los labels de la app.
Nota: los `Toggle("key")` crudos actuales muestran el idioma del OS — la migración
corrige esto como efecto colateral, sin cambiar behavior de settings.

#### Scenario: verificación estática de adopción

WHEN se ejecuta `rg -n 'Toggle\("' Sources/Focally/Views`
THEN el único match es la definición interna en `SharedComponents.swift`.
