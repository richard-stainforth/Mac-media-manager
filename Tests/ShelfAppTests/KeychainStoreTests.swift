import Foundation
import ShelfCore
import Testing
@testable import ShelfApp

/// Secret store contract tests.
/// Live macOS Keychain persistence (`MacKeychainStore`) uses `kSecClassGenericPassword`
/// under service `local.shelf.app.tmdb` / account `tmdb-api-v3-key` and requires a signed
/// macOS login keychain session (verified interactively via Settings → Save Key / Clear Key).
@Suite("Secret Store & Keychain Contract")
struct KeychainStoreTests {
    @Test("Keychain identifiers match SPEC contract")
    func keychainIdentifiersMatchSpec() {
        #expect(SecretStoreAccount.serviceName == "local.shelf.app.tmdb")
        #expect(SecretStoreAccount.tmdbAPIv3Key.rawValue == "tmdb-api-v3-key")
    }

    @Test("InMemorySecretStore supports save, trim, overwrite, empty-delete, and delete")
    func inMemorySecretStoreRoundTrip() throws {
        let store = InMemorySecretStore()
        #expect(try store.readSecret(for: .tmdbAPIv3Key) == nil)

        try store.saveSecret("  demo-key-1234  \n", for: .tmdbAPIv3Key)
        #expect(try store.readSecret(for: .tmdbAPIv3Key) == "demo-key-1234")

        try store.saveSecret("updated-key-5678", for: .tmdbAPIv3Key)
        #expect(try store.readSecret(for: .tmdbAPIv3Key) == "updated-key-5678")

        try store.saveSecret("   ", for: .tmdbAPIv3Key)
        #expect(try store.readSecret(for: .tmdbAPIv3Key) == nil)

        try store.saveSecret("final-key", for: .tmdbAPIv3Key)
        try store.deleteSecret(for: .tmdbAPIv3Key)
        #expect(try store.readSecret(for: .tmdbAPIv3Key) == nil)
    }

    @MainActor
    @Test("Saving TMDB key via AppViewModel writes neither UserDefaults nor SQLite settings")
    func savingTMDBKeyDoesNotLeakToUserDefaultsOrSQLite() async throws {
        let sentinel = "shelf-test-sentinel-\(UUID().uuidString)"
        let secretStore = InMemorySecretStore()
        let viewModel = AppViewModel(
            bookmarkStore: PlainPathBookmarkStore(),
            secretStore: secretStore
        )

        viewModel.saveTMDBAPIKey(sentinel)
        #expect(viewModel.hasTMDBKey == true)
        #expect(try secretStore.readSecret(for: .tmdbAPIv3Key) == sentinel)

        let defaultsSnapshot = String(describing: UserDefaults.standard.dictionaryRepresentation())
        #expect(!defaultsSnapshot.contains(sentinel))

        let dbURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("shelf-keychain-contract-\(UUID().uuidString).sqlite")
        defer {
            try? FileManager.default.removeItem(at: dbURL)
            try? FileManager.default.removeItem(atPath: dbURL.path + "-wal")
            try? FileManager.default.removeItem(atPath: dbURL.path + "-shm")
        }
        let connection = try SQLiteConnection(path: dbURL.path)
        try await SchemaMigrations.migrate(connection)
        let settingsRepo = SettingsRepository(connection: connection)

        var rejected = false
        do {
            try await settingsRepo.setValue(sentinel, forKey: "tmdb_api_key")
        } catch SettingsRepositoryError.secretKeyDisallowed {
            rejected = true
        }
        #expect(rejected == true)

        viewModel.clearTMDBAPIKey()
        #expect(viewModel.hasTMDBKey == false)
        #expect(try secretStore.readSecret(for: .tmdbAPIv3Key) == nil)
    }
}
