import Foundation
import Testing
@testable import Focally

// multi-workspace-slack — workspace persistence: secrets solo en el almacén
// de tokens, migración del ítem legacy `slack-token` en la primera lectura,
// remove/re-primario, setPrimary. El plist (UserDefaults) nunca ve tokens.

private func makeDefaults() -> UserDefaults {
    let name = "SlackWorkspaceStoreTests-\(UUID().uuidString)"
    UserDefaults().removePersistentDomain(forName: name)
    return UserDefaults(suiteName: name)!
}

/// Save que falla para claves namespaced (simula un SecItemAdd rechazado),
/// pero permite sembrar el ítem legacy.
private final class SaveFailingTokenStore: SlackTokenStoring {
    private var storage: [String: String] = [:]

    @discardableResult
    func save(_ value: String, for key: String) -> OSStatus {
        guard key == SlackWorkspaceStore.legacyTokenKey else { return errSecAuthFailed }
        storage[key] = value
        return errSecSuccess
    }

    func load(for key: String) -> String? { storage[key] }
    func delete(for key: String) { storage.removeValue(forKey: key) }
}

struct SlackWorkspaceStoreTests {
    @Test func legacyTokenMigratesToPrimaryWorkspaceOnFirstRead() {
        let defaults = makeDefaults()
        let tokens = InMemoryTokenStore()
        tokens.save("xoxp-A", for: SlackWorkspaceStore.legacyTokenKey)

        let store = SlackWorkspaceStore(defaults: defaults, tokenStore: tokens)

        #expect(store.workspaces.count == 1)
        let primary = store.workspaces[0]
        #expect(primary.isPrimary)
        #expect(tokens.load(for: SlackWorkspaceStore.tokenKey(for: primary.id)) == "xoxp-A")
        #expect(tokens.load(for: SlackWorkspaceStore.legacyTokenKey) == nil)
        #expect(store.primaryToken == "xoxp-A")

        // Idempotencia: segunda lectura (relanzamiento) no duplica ni re-migra.
        let reopened = SlackWorkspaceStore(defaults: defaults, tokenStore: tokens)
        #expect(reopened.workspaces.count == 1)
        #expect(reopened.workspaces[0].id == primary.id)
        #expect(reopened.primaryToken == "xoxp-A")
        #expect(tokens.load(for: SlackWorkspaceStore.legacyTokenKey) == nil)
    }

    @Test func cleanInstallYieldsEmptyWorkspaceList() {
        let store = SlackWorkspaceStore(defaults: makeDefaults(), tokenStore: InMemoryTokenStore())

        #expect(store.workspaces.isEmpty)
        #expect(store.primaryToken == nil)
        #expect(store.primaryWorkspace == nil)
    }

    @Test func persistedListSkipsLegacyMigration() {
        let defaults = makeDefaults()
        let tokens = InMemoryTokenStore()
        let store = SlackWorkspaceStore(defaults: defaults, tokenStore: tokens)
        store.addWorkspace(name: "Real", token: "xoxp-real")
        // Aparece un ítem legacy DESPUÉS (p. ej. restauración de backup):
        // la metadata persistida manda, el legacy queda intacto.
        tokens.save("xoxp-legacy", for: SlackWorkspaceStore.legacyTokenKey)

        let reopened = SlackWorkspaceStore(defaults: defaults, tokenStore: tokens)

        #expect(reopened.workspaces.map(\.name) == ["Real"])
        #expect(reopened.primaryToken == "xoxp-real")
        #expect(tokens.load(for: SlackWorkspaceStore.legacyTokenKey) == "xoxp-legacy")
    }

    @Test func failedMigrationKeepsLegacyToken() {
        let tokens = SaveFailingTokenStore()
        tokens.save("xoxp-A", for: SlackWorkspaceStore.legacyTokenKey)

        let store = SlackWorkspaceStore(defaults: makeDefaults(), tokenStore: tokens)

        // El save namespaced falló: nada migrado, el legacy NO se pierde
        // (la migración se reintenta en el próximo arranque).
        #expect(store.workspaces.isEmpty)
        #expect(tokens.load(for: SlackWorkspaceStore.legacyTokenKey) == "xoxp-A")
    }

    @Test func addedWorkspacePersistsNoSecretsInPlist() {
        let defaults = makeDefaults()
        let tokens = InMemoryTokenStore()
        let store = SlackWorkspaceStore(defaults: defaults, tokenStore: tokens)

        store.addWorkspace(name: "Personal", token: "xoxp-A")
        let empresa = store.addWorkspace(name: "Empresa", token: "xoxp-B")

        let plistData = String(
            data: defaults.data(forKey: SlackWorkspaceStore.workspacesDefaultsKey) ?? Data(),
            encoding: .utf8
        ) ?? ""
        #expect(!plistData.contains("xoxp-A"))
        #expect(!plistData.contains("xoxp-B"))
        #expect(plistData.contains("Empresa"))
        #expect(tokens.load(for: SlackWorkspaceStore.tokenKey(for: empresa.id)) == "xoxp-B")
        #expect(!empresa.isPrimary)
        #expect(store.primaryToken == "xoxp-A")
    }

    @Test func removeWorkspaceDeletesTokenAndMetadataKeepsPrimaryIntact() {
        let defaults = makeDefaults()
        let tokens = InMemoryTokenStore()
        let store = SlackWorkspaceStore(defaults: defaults, tokenStore: tokens)
        let personal = store.addWorkspace(name: "Personal", token: "xoxp-A")
        let empresa = store.addWorkspace(name: "Empresa", token: "xoxp-B")

        store.removeWorkspace(id: empresa.id)

        #expect(store.workspaces.map(\.name) == ["Personal"])
        #expect(tokens.load(for: SlackWorkspaceStore.tokenKey(for: empresa.id)) == nil)
        #expect(tokens.load(for: SlackWorkspaceStore.tokenKey(for: personal.id)) == "xoxp-A")
        #expect(store.primaryToken == "xoxp-A")
    }

    @Test func removingPrimaryPromotesFirstRemainingWorkspace() {
        let defaults = makeDefaults()
        let tokens = InMemoryTokenStore()
        let store = SlackWorkspaceStore(defaults: defaults, tokenStore: tokens)
        let personal = store.addWorkspace(name: "Personal", token: "xoxp-A")
        let empresa = store.addWorkspace(name: "Empresa", token: "xoxp-B")

        store.removeWorkspace(id: personal.id)

        #expect(store.workspaces.count == 1)
        #expect(store.workspaces[0].id == empresa.id)
        #expect(store.workspaces[0].isPrimary)
        #expect(store.primaryToken == "xoxp-B")

        // Persistido: una reapertura ve el mismo primario promovido.
        let reopened = SlackWorkspaceStore(defaults: defaults, tokenStore: tokens)
        #expect(reopened.workspaces.first?.isPrimary == true)
        #expect(reopened.primaryToken == "xoxp-B")
    }

    @Test func setPrimarySwapsFlagAndPrimaryToken() {
        let defaults = makeDefaults()
        let tokens = InMemoryTokenStore()
        let store = SlackWorkspaceStore(defaults: defaults, tokenStore: tokens)
        let personal = store.addWorkspace(name: "Personal", token: "xoxp-A")
        let empresa = store.addWorkspace(name: "Empresa", token: "xoxp-B")

        store.setPrimary(id: empresa.id)

        #expect(!store.workspaces.first(where: { $0.id == personal.id })!.isPrimary)
        #expect(store.workspaces.first(where: { $0.id == empresa.id })!.isPrimary)
        #expect(store.primaryToken == "xoxp-B")

        let reopened = SlackWorkspaceStore(defaults: defaults, tokenStore: tokens)
        #expect(reopened.primaryToken == "xoxp-B")
    }

    @Test func setPrimaryTokenCreatesUpdatesAndClears() {
        let store = SlackWorkspaceStore(defaults: makeDefaults(), tokenStore: InMemoryTokenStore())

        store.setPrimaryToken("xoxp-A")
        #expect(store.workspaces.count == 1)
        #expect(store.workspaces[0].isPrimary)
        #expect(store.primaryToken == "xoxp-A")

        store.setPrimaryToken("xoxp-A2")
        #expect(store.workspaces.count == 1)
        #expect(store.primaryToken == "xoxp-A2")

        store.setPrimaryToken(nil)
        #expect(store.workspaces.count == 1)
        #expect(store.primaryToken == nil)
    }
}
