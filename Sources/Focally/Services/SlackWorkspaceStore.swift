import Foundation
import Observation
import Security

// MARK: - Modelo

/// Metadata persistida de un workspace de Slack (multi-workspace-slack).
/// SIN token: el token vive en el almacén (Keychain en producción) bajo
/// `slack-token.<id>` — el plist nunca contiene secretos.
struct SlackWorkspaceMetadata: Codable, Equatable, Identifiable {
    let id: String
    var name: String
    var isPrimary: Bool
}

// MARK: - Seam de almacenamiento de tokens

/// Almacén de tokens por clave: Keychain en producción, memoria en tests.
/// Mantiene los primitivos de `KeychainHelper` (update-or-add) como única
/// implementación real.
protocol SlackTokenStoring: AnyObject {
    @discardableResult
    func save(_ value: String, for key: String) -> OSStatus
    func load(for key: String) -> String?
    func delete(for key: String)
}

/// Implementación real sobre `KeychainHelper` (con logging a `Logger.slack`).
final class KeychainTokenStore: SlackTokenStoring {
    @discardableResult
    func save(_ value: String, for key: String) -> OSStatus {
        KeychainHelper.save(key: key, value: value)
    }

    func load(for key: String) -> String? {
        KeychainHelper.load(key: key)
    }

    func delete(for key: String) {
        KeychainHelper.delete(key: key)
    }
}

/// Implementación en memoria para tests (thread-safe: los callbacks de red
/// completan en hilos arbitrarios).
final class InMemoryTokenStore: SlackTokenStoring {
    private let lock = NSLock()
    private var storage: [String: String] = [:]

    @discardableResult
    func save(_ value: String, for key: String) -> OSStatus {
        lock.lock()
        defer { lock.unlock() }
        storage[key] = value
        return errSecSuccess
    }

    func load(for key: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storage[key]
    }

    func delete(for key: String) {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: key)
    }
}

// MARK: - Evento diagnóstico por workspace

/// multi-workspace-slack: fallo de UN workspace durante el fan-out. Mismo
/// patrón que `callPresenceEventSink` (SlackService.swift): código estático a
/// os_log + sink opcional inyectable, entrega en main. `CallPresenceEvent`
/// NO gana casos — este tipo es exclusivo de la capa Slack. Sin tokens ni
/// status text: solo ids/nombres/código.
struct SlackWorkspaceDiagnosticEvent: Equatable {
    enum Code: String {
        case statusFailed = "slack.workspace.status:failed"
        case dndFailed = "slack.workspace.dnd:failed"
        case clearFailed = "slack.workspace.clear:failed"
        case restoreFailed = "slack.workspace.restore:failed"
    }

    let workspaceId: String
    let workspaceName: String
    let code: Code
}

// MARK: - Store

/// Lista observable de workspaces: metadata en `UserDefaults` (ids/nombres/
/// primario, sin secretos), tokens en el almacén inyectable bajo
/// `slack-token.<workspaceId>`. La migración del ítem legacy `slack-token`
/// corre en la primera carga (idempotente).
@Observable
final class SlackWorkspaceStore {
    static let workspacesDefaultsKey = "slackWorkspaces"
    static let legacyTokenKey = "slack-token"

    static func tokenKey(for workspaceId: String) -> String {
        "\(legacyTokenKey).\(workspaceId)"
    }

    private let defaults: UserDefaults
    private let tokenStore: any SlackTokenStoring
    private(set) var workspaces: [SlackWorkspaceMetadata] = []

    init(defaults: UserDefaults = .standard, tokenStore: any SlackTokenStoring = KeychainTokenStore()) {
        self.defaults = defaults
        self.tokenStore = tokenStore
        load()
    }

    /// Primera lectura: si hay metadata persistida se usa tal cual (sin
    /// tocar el ítem legacy); si no, el ítem legacy `slack-token` migra al
    /// workspace primario y se elimina.
    private func load() {
        if let data = defaults.data(forKey: Self.workspacesDefaultsKey),
           let decoded = try? JSONDecoder().decode([SlackWorkspaceMetadata].self, from: data) {
            workspaces = normalized(decoded)
            return
        }
        guard let legacyToken = tokenStore.load(for: Self.legacyTokenKey),
              !legacyToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        let migrated = SlackWorkspaceMetadata(id: UUID().uuidString, name: "Slack", isPrimary: true)
        // Trust boundary: el ítem legacy SOLO se elimina si el token quedó
        // persistido bajo la nueva clave (errSecSuccess). Si el save falla,
        // la migración se reintenta en el próximo arranque — nunca se pierde
        // el token del usuario.
        let saveStatus = tokenStore.save(legacyToken, for: Self.tokenKey(for: migrated.id))
        guard saveStatus == errSecSuccess else { return }
        tokenStore.delete(for: Self.legacyTokenKey)
        workspaces = [migrated]
        persist()
    }

    /// Invariante: con lista no vacía hay exactamente UN primario.
    private func normalized(_ list: [SlackWorkspaceMetadata]) -> [SlackWorkspaceMetadata] {
        guard !list.isEmpty else { return list }
        var result = list
        var seenPrimary = false
        for index in result.indices {
            if result[index].isPrimary {
                if seenPrimary {
                    result[index].isPrimary = false
                } else {
                    seenPrimary = true
                }
            }
        }
        if !seenPrimary {
            result[0].isPrimary = true
        }
        return result
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(workspaces) else { return }
        defaults.set(data, forKey: Self.workspacesDefaultsKey)
    }

    // MARK: - Consulta

    var primaryWorkspace: SlackWorkspaceMetadata? {
        workspaces.first(where: \.isPrimary) ?? workspaces.first
    }

    /// Token del workspace (recortado; nil si falta o está vacío).
    func token(for workspace: SlackWorkspaceMetadata) -> String? {
        guard let value = tokenStore.load(for: Self.tokenKey(for: workspace.id)) else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var primaryToken: String? {
        primaryWorkspace.flatMap { token(for: $0) }
    }

    // MARK: - Mutación

    /// Alcance del getter/setter `SlackService.token` (compat con
    /// IntegrationsSettingsView y requestSlackDNDSnooze): actualiza el token
    /// del primario, creándolo si no existe workspace.
    func setPrimaryToken(_ newValue: String?) {
        if let metadata = primaryWorkspace {
            if let newValue, !newValue.isEmpty {
                tokenStore.save(newValue, for: Self.tokenKey(for: metadata.id))
            } else {
                tokenStore.delete(for: Self.tokenKey(for: metadata.id))
            }
        } else if let newValue, !newValue.isEmpty {
            let metadata = SlackWorkspaceMetadata(id: UUID().uuidString, name: "Slack", isPrimary: true)
            tokenStore.save(newValue, for: Self.tokenKey(for: metadata.id))
            workspaces.append(metadata)
            persist()
        }
    }

    @discardableResult
    func addWorkspace(name: String, token: String) -> SlackWorkspaceMetadata {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let metadata = SlackWorkspaceMetadata(
            id: UUID().uuidString,
            name: trimmedName.isEmpty ? "Slack" : trimmedName,
            isPrimary: workspaces.isEmpty
        )
        tokenStore.save(token, for: Self.tokenKey(for: metadata.id))
        workspaces.append(metadata)
        persist()
        return metadata
    }

    func removeWorkspace(id: String) {
        tokenStore.delete(for: Self.tokenKey(for: id))
        workspaces.removeAll { $0.id == id }
        if !workspaces.isEmpty, !workspaces.contains(where: \.isPrimary) {
            workspaces[0].isPrimary = true
        }
        persist()
    }

    func setPrimary(id: String) {
        guard workspaces.contains(where: { $0.id == id }) else { return }
        for index in workspaces.indices {
            workspaces[index].isPrimary = (workspaces[index].id == id)
        }
        persist()
    }

    /// Actualiza el nombre (p. ej. con el `team` de auth.test).
    func renameWorkspace(id: String, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let index = workspaces.firstIndex(where: { $0.id == id }) else { return }
        guard workspaces[index].name != trimmed else { return }
        workspaces[index].name = trimmed
        persist()
    }
}
