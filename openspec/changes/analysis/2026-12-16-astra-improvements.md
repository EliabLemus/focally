# Análisis Astra/Codex — 7 mejoras priorizadas (2026-12-16)

Fuente: graphify graph @ 83bb9795 (3100 nodos, 141 comunidades) + verificación estática read-only. Revisión sin ejecutar la app ni las pruebas.

## 1. Alta · Guardar el estado previo de Slack antes de sobrescribirlo

- **Grafo:** `SlackService` grado 97 (comm 10, cohesión 0.109); `DefaultPresenceCoordinator` grado 58 (comm 24, 0.106). `callers overwriteSlackStatus`: `applyActiveCall` y `applyCalendarMeeting`.
- **Bug real:** el protocolo `PresenceSlackServicing.saveCurrentStatus()` tiene implementación por defecto vacía; el servicio concreto implementa otra firma `saveCurrentStatus(completion:)` → la llamada vía protocolo ejecuta el método vacío. Además el coordinador llama `write()` inmediatamente después (carrera). Pruebas de restauración llaman al servicio concreto, por eso pasan.
  - PresenceCoordinator.swift:80, :251 · SlackService.swift:566 · SlackStatusRestoreTests.swift:324
- **Cambio:** exigir firma con completion en el protocolo, eliminar el default vacío, encadenar la primera escritura a la captura; descartar la escritura si la presencia ya cambió/terminó.
- **Prueba decisiva:** retrasar la lectura usando el `SlackService` real detrás del protocolo.

## 2. Alta · Conservar el estado manual cuando la presencia vuelve a reposo

- **Bug real:** con `slackStatusSyncPausedForPresence` (usuario cambió su estado durante la llamada), `applyIdle()` cae en `clearStatus()` que borra el estado en todos los workspaces — destruye el cambio manual del usuario. La prueba solo aserta que no hubo `restore`, no `clearStatus`.
  - PresenceCoordinator.swift:242, :489 · SlackService.swift:416 · CallPresenceCoordinatorTests.swift:455
- **Cambio:** rama explícita de cambio manual: finalizar presencia y liberar DND sin escribir en Slack. Test: cero escrituras de perfil tras `callEnded()`.

## 3. Alta · Liberar DND solo cuando Focally lo posee y macOS confirma desactivación

- **Bug real:** al salir, el coordinador pone `ownsSystemDND=false` y borra el registro persistente antes de que el servicio confirme la desactivación → ventana sin marca para reparar DND huérfano al relanzar. En cierre durante llamada, desactiva DND síncrono aunque fuera externo.
  - PresenceCoordinator.swift:578, :407 · DNDService.swift:87 · DNDReliabilityService.swift:242
- **Cambio:** el servicio de fiabilidad decide el borrado de propiedad tras verificar DND apagado; coordinador expresa si aún necesita DND; cierre consulta propiedad. Dos secuencias con verificador diferido.

## 4. Alta · Conectar el interruptor de calendario con inicio/retirada de presencia

- **Bug real:** el setter de `calendarSlackSyncEnabled` solo guarda un bool en UserDefaults: activar desde Ajustes no arranca monitorización; desactivar durante reunión deja la presencia activa (el guard impide entregar `nil`).
  - IntegrationsSettingsView.swift:54 · CalendarSlackIntegrationService.swift:221, :322, :413
- **Cambio:** setter ejecuta transición idempotente (activar → `startIfEnabled()`; desactivar → stop + retirar reunión publicada una vez). Recheck al recibir autorización EventKit pendiente.

## 5. Media-alta · Conectar servicios de DND antes de restaurar el temporizador

- **Bug real:** `applicationDidFinishLaunching` restaura la sesión (línea 96) ANTES de cablear `reliabilityService` (líneas 100–102) → sesión restaurada puede activar DND por la rama de compatibilidad inesperada.
  - OnItFocusApp.swift:94 · FocusTimerService.swift:178 · FocusIntegrationService.swift:97 · DNDService.swift:29
- **Cambio:** mover las dos asignaciones antes de `restoreSessionIfNeeded()`; reconciliación de huérfano después. Cambio pequeño, mismo orden de arranque.

## 6. Media · Limpieza de Slack al salir: plazo global y validación de `ok`

- **Bug real:** `clearStatusSynchronously` recorre workspaces en serie (~3.5s c/u → 3 workspaces ≈ 10.5s al salir) y trata cualquier HTTP 200 como éxito sin leer `ok:false`.
  - SlackService.swift:769 · PresenceCoordinator.swift:414 · SlackStatusService.swift:62
- **Cambio:** limpiezas en paralelo con plazo global, resultados por workspace, reutilizar validación de Slack.

## 7. Media-baja · Actualizar imagen de menubar solo cuando cambie lo visible

- **Evidencia:** doble fuente de tiempo (observación + reloj 1s) recomponen `NSImage` cada segundo aunque el minuto visible no cambie.
  - OnItFocusApp.swift:562, :613, :445
- **Cambio:** comparar valores visibles antes de recomponer; conservar updates explícitos (mic, pausa, caché de emoji).

## Descartados (verificados)

- Comm 14 (cohesión 0.049): nodos de un YAML histórico de tareas, no código vivo.
- Comm 5 (0.046): vistas/navegación/símbolos compartidos SwiftUI, normal.
- Comm 0 (0.06): 39/109 nodos son de `DNDReliabilityTests.swift`; el servicio ya inyecta verificador+ejecutor — no es deuda real.
- Split de `FocusMode` por grado 85: archivo de 399 líneas con modelo + store diferenciados — no dividir.
