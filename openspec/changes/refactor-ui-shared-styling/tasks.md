# Tasks

## 0. Baseline (antes de editar)

- [ ] 0.1 Capturar baseline: `xcodebuild build -scheme Focally -destination 'platform=macOS'` exit 0 + `xcodebuild test` suite completa verde en `main` (guardar log).
- [ ] 0.2 Confirmar lista exacta de toggles: `rg -n 'Toggle\("' Sources/Focally/Views` (esperado 10 sitios + 1 en SharedComponents).

## 1. Componentes

- [ ] 1.1 `FocallyToggleButton` gana `labelKey: String?` (HStack: `LocalizedText(labelKey)` a la izquierda, toggle a la derecha, mismo espaciado que las settings views actuales). Verify: build verde; los 3 usos existentes sin label compilan sin cambios.
- [ ] 1.2 Agregar `FocallyCard` (padding fijo, cornerRadius 12, fondo `focallySurfaceContainerLow`, `content` via ViewBuilder). Verify: build verde.

## 2. Migración de toggles (10 sitios)

- [ ] 2.1 `FocusModeEditSheet.swift` L481/L485/L489 → FocallyToggleButton con sus keys. Verify: build + sheet renderiza (preview o launch).
- [ ] 2.2 `FocusSetupView.swift` L49. Verify: build.
- [ ] 2.3 `CallDetectionSettingsView.swift` L32/L56/L61/L64. Verify: build + pantalla Calls con los 4 toggles funcionales.
- [ ] 2.4 `IntegrationsSettingsView.swift` L49/L82. Verify: build + pantalla Integrations.
- [ ] 2.5 Gate estático: `rg -n 'Toggle\("' Sources/Focally/Views` devuelve SOLO SharedComponents.swift.

## 3. Migración de cards (radius-12 containers)

- [ ] 3.1 Grep confirmatorio de contenedores radius-12 con padding + fill de surface; listar cada sitio y migrar los card-like. Los botones/pills/sheets quedan fuera. Verify: build verde por archivo migrado.

## 4. Verificación

- [ ] 4.1 Suite completa `xcodebuild test` verde; diff de fallos contra el baseline 0.1 vacío.
- [ ] 4.2 Gate estático 2.5 pasa.
- [ ] 4.3 E2E manual del owner: Settings → Calls, Integrations, Focus Types y la ventana Timer se ven y funcionan igual que en 0.15.2 (toggles mutan su setting real, cards con el mismo aspecto).
