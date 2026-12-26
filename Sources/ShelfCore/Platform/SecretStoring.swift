import Foundation
#if canImport(Dispatch)
import Dispatch
#endif

public enum SecretStoreAccount: String, Sendable, CaseIterable, Equatable, Hashable {
    public static let serviceName = "local.shelf.app.tmdb"
    case tmdbAPIv3Key = "tmdb-api-v3-key"
}

public enum SecretStoreError: Error, Sendable, Equatable, CustomStringConvertible {
    case readFailed(String)
    case writeFailed(String)
    case deleteFailed(String)

    public var description: String {
        switch self {
        case let .readFailed(message):
            return "Failed to read secret from store: \(message)"
        case let .writeFailed(message):
            return "Failed to save secret to store: \(message)"
        case let .deleteFailed(message):
            return "Failed to delete secret from store: \(message)"
        }
    }
}

public protocol SecretStoring: Sendable {
    func readSecret(for account: SecretStoreAccount) throws -> String?
    func saveSecret(_ value: String, for account: SecretStoreAccount) throws
    func deleteSecret(for account: SecretStoreAccount) throws
}

/// Thread-safe in-memory secret store for tests and headless CLI contexts.
public final class InMemorySecretStore: SecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [SecretStoreAccount: String]

    public init(initialValues: [SecretStoreAccount: String] = [:]) {
        self.storage = initialValues
    }

    public func readSecret(for account: SecretStoreAccount) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storage[account]
    }

    public func saveSecret(_ value: String, for account: SecretStoreAccount) throws {
        lock.lock()
        defer { lock.unlock() }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            storage.removeValue(forKey: account)
        } else {
            storage[account] = trimmed
        }
    }

    public func deleteSecret(for account: SecretStoreAccount) throws {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: account)
    }
}
