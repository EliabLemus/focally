# Tasks: refactor-slack-service-layers

**Estado: SHIPPED (v0.13.0, 2026-11-06) y archivado (2026-12-01, rama `docs/spec-closure`).** El dios-objeto de 3,371 líneas quedó en 1,039 con las capas extraídas; sin cambios visibles para el usuario.

Orden de ejecución original: cada tarea deja la suite verde (`xcodebuild test -scheme Focally -destination 'platform=macOS'`, baseline 82 tests).

- [x] 1. (v0.13.0) `SlackEmojiCatalog.swift` (2,390 líneas: tablas estáticas, `EmojiValidator`, fuzzy search) extraído de `SlackService.swift`; `SlackService.swift` bajó de ~3,371 a 1,039 líneas; cero cambios en llamadores.
- [x] 2. (v0.13.0) `SlackError.swift` tipado — rateLimited(retryAfter:), authInvalid, network(underlying:), decoding, unknown — con clasificación pura y tests.
- [x] 3. (v0.13.0) `SlackAPIClient.swift` con `performAsync` (URLSession inyectable), gate por método `blockedUntilByMethod` + `recordRateLimit` honrando `Retry-After` en TODAS las rutas — `SlackAPIClient.swift:67-101, 139-163`. Tests: `SlackAPIClientTests` (429+Retry-After→reintento único, invalid_auth, timeout).
- [x] 4. (v0.13.0) `setStatus`/`clearStatus`/`testConnection`/`validateToken` migrados vía `SlackStatusService.postForm` (gateway callback, exactamente un completion) — `SlackStatusService.swift:30-104`; consumers (PresenceCoordinator, FocusIntegrationService) sin cambios de firma.
- [x] 5. (v0.13.0) `SlackStatusService.swift` con estado de conexión; `SlackService` queda como fachada `@Observable` (visible en Settings → Integrations).
- [x] 6. (v0.13.0) `KeychainHelper` find→update→else add devolviendo `OSStatus`, con logging `os.log` — `KeychainHelper.swift`.
- [x] 7. (validado por uso real) E2E: el owner usa la integración diaria desde v0.13.0 (status por modo/llamada seteado y restaurado); el E2E del 2026-12-01 (v0.14.5–0.14.7) ejercitó `users.profile.set`/`get`/clear de extremo a extremo con `slack.clear:requested` observable. El gate 429 está cubierto por `SlackAPIClientTests` (URLProtocol mock); no se simuló un 429 real contra la API.
