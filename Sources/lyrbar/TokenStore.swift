import Foundation
import Security

struct StoredTokens: Codable, Equatable {
    var accessToken: String
    var refreshToken: String
    var expiresAt: TimeInterval   // seconds since 1970
}

/// Errors from the secure token store. The throwing APIs expose these directly;
/// the compatibility APIs also publish them via ``TokenStore.lastError`` and
/// ``TokenStore.didEncounterErrorNotification``.
enum TokenStoreError: LocalizedError, Equatable {
    case keychain(operation: String, status: OSStatus, message: String)
    case invalidKeychainData
    case encodingFailed(String)
    case decodingFailed(String)
    case legacyFileInvalid(String)
    case legacyFileReadFailed(String)
    case legacyFileCleanupFailed(String)
    case migrationVerificationFailed

    var errorDescription: String? {
        switch self {
        case .keychain(let operation, _, let message):
            return "Could not \(operation) Spotify credentials in Keychain: \(message)"
        case .invalidKeychainData:
            return "Spotify credentials in Keychain have an unexpected format."
        case .encodingFailed(let message):
            return "Could not encode Spotify credentials: \(message)"
        case .decodingFailed(let message):
            return "Stored Spotify credentials could not be decoded: \(message)"
        case .legacyFileInvalid(let message):
            return "The legacy Spotify credential file is invalid: \(message)"
        case .legacyFileReadFailed(let message):
            return "Could not read the legacy Spotify credential file: \(message)"
        case .legacyFileCleanupFailed(let message):
            return "Spotify credentials were secured in Keychain, but the legacy credential file could not be removed: \(message)"
        case .migrationVerificationFailed:
            return "Spotify credentials could not be verified after migration to Keychain."
        }
    }
}

/// Persists Spotify OAuth tokens in the user's macOS Keychain.
///
/// Earlier versions wrote `~/.config/lyrbar/tokens.json`. On the first read,
/// that file is decoded, copied to Keychain, read back for verification, and
/// only then removed. A failed migration leaves the source file untouched.
final class TokenStore {
    static let shared = TokenStore()

    static let didEncounterErrorNotification = Notification.Name(
        "com.lyrbar.app.token-store-error"
    )
    static let errorUserInfoKey = "error"

    private static let service = "com.lyrbar.app.spotify.oauth-tokens"
    private static let account = "default"
    private static let maximumLegacyFileSize = 64 * 1024

    private let legacyURL: URL
    private let operationLock = NSLock()
    private let errorLock = NSLock()
    private var recordedError: TokenStoreError?
    private var lastNotifiedError: TokenStoreError?

    private init() {
        self.legacyURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/lyrbar/tokens.json")
    }

    /// The most recent storage error, including a non-fatal failure to remove
    /// plaintext credentials after a successful migration.
    var lastError: TokenStoreError? {
        errorLock.lock()
        defer { errorLock.unlock() }
        return recordedError
    }

    // MARK: Compatibility APIs

    /// Loads tokens, returning `nil` for either a missing item or a storage
    /// failure. Callers that need to distinguish those outcomes should use
    /// ``loadThrowing()``.
    func load() -> StoredTokens? {
        do {
            return try loadThrowing()
        } catch {
            return nil
        }
    }

    /// Saves tokens and reports whether Keychain accepted them. Existing
    /// callers may continue to ignore the result.
    @discardableResult
    func save(_ tokens: StoredTokens) -> Bool {
        do {
            try saveThrowing(tokens)
            return true
        } catch {
            return false
        }
    }

    /// Removes both the Keychain item and any leftover legacy token file.
    @discardableResult
    func clear() -> Bool {
        do {
            try clearThrowing()
            return true
        } catch {
            return false
        }
    }

    // MARK: Error-preserving APIs

    func loadThrowing() throws -> StoredTokens? {
        try performLocked {
            if let data = try readKeychainDataLocked() {
                let tokens = try decode(data)
                cleanupLegacyFileIfPresentLocked()
                return tokens
            }
            return try migrateLegacyFileLocked()
        }
    }

    func saveThrowing(_ tokens: StoredTokens) throws {
        try performLocked {
            let data = try encode(tokens)
            try writeKeychainDataLocked(data)
            cleanupLegacyFileIfPresentLocked()
        }
    }

    func clearThrowing() throws {
        try performLocked {
            // Remove the legacy source first. If that is impossible, keep the
            // Keychain item intact and report failure; otherwise a later read
            // could migrate the leftover file and silently undo logout.
            if FileManager.default.fileExists(atPath: legacyURL.path) {
                try removeLegacyFileLocked()
            }

            let status = SecItemDelete(baseQuery as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw keychainError(operation: "delete", status: status)
            }
        }
    }

    // MARK: Keychain

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
        ]
    }

    private func readKeychainDataLocked() throws -> Data? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else {
            throw keychainError(operation: "read", status: status)
        }
        guard let data = result as? Data else {
            throw TokenStoreError.invalidKeychainData
        }
        return data
    }

    private func writeKeychainDataLocked(_ data: Data) throws {
        let update: [String: Any] = [kSecValueData as String: data]
        var status = SecItemUpdate(baseQuery as CFDictionary, update as CFDictionary)

        if status == errSecItemNotFound {
            var item = baseQuery
            item[kSecValueData as String] = data
            item[kSecAttrLabel as String] = "Lyrbar Spotify OAuth Tokens"
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)

            // Another lyrbar process may have inserted the item between our
            // update and add. In that case, update the winner instead.
            if status == errSecDuplicateItem {
                status = SecItemUpdate(baseQuery as CFDictionary, update as CFDictionary)
            }
        }

        guard status == errSecSuccess else {
            throw keychainError(operation: "save", status: status)
        }
    }

    private func keychainError(operation: String, status: OSStatus) -> TokenStoreError {
        let message = SecCopyErrorMessageString(status, nil) as String?
            ?? "OSStatus \(status)"
        return .keychain(operation: operation, status: status, message: message)
    }

    // MARK: Legacy-file migration

    private func migrateLegacyFileLocked() throws -> StoredTokens? {
        guard FileManager.default.fileExists(atPath: legacyURL.path) else { return nil }

        let values: URLResourceValues
        do {
            values = try legacyURL.resourceValues(forKeys: [
                .isRegularFileKey,
                .isSymbolicLinkKey,
                .fileSizeKey,
            ])
        } catch {
            throw TokenStoreError.legacyFileReadFailed(error.localizedDescription)
        }

        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw TokenStoreError.legacyFileInvalid("expected a regular, non-symbolic-link file")
        }
        if let size = values.fileSize, size > Self.maximumLegacyFileSize {
            throw TokenStoreError.legacyFileInvalid("file is unexpectedly large")
        }

        let data: Data
        do {
            data = try Data(contentsOf: legacyURL, options: [.mappedIfSafe])
        } catch {
            throw TokenStoreError.legacyFileReadFailed(error.localizedDescription)
        }

        let tokens = try decode(data)
        try writeKeychainDataLocked(data)

        guard let storedData = try readKeychainDataLocked(), storedData == data else {
            throw TokenStoreError.migrationVerificationFailed
        }

        cleanupLegacyFileIfPresentLocked()
        return tokens
    }

    /// Cleanup failure is non-fatal because the verified Keychain value is
    /// usable. It remains observable through `lastError` and a notification.
    private func cleanupLegacyFileIfPresentLocked() {
        guard FileManager.default.fileExists(atPath: legacyURL.path) else { return }
        do {
            try removeLegacyFileLocked()
        } catch {
            record(error as? TokenStoreError
                   ?? .legacyFileCleanupFailed(error.localizedDescription))
        }
    }

    /// Refuse to recursively remove an unexpected directory or special file at
    /// the legacy path. A symbolic link itself is safe to unlink, but migration
    /// never follows one to obtain credential data.
    private func removeLegacyFileLocked() throws {
        let values: URLResourceValues
        do {
            values = try legacyURL.resourceValues(forKeys: [
                .isRegularFileKey,
                .isSymbolicLinkKey,
            ])
        } catch {
            throw TokenStoreError.legacyFileCleanupFailed(error.localizedDescription)
        }
        guard values.isRegularFile == true || values.isSymbolicLink == true else {
            throw TokenStoreError.legacyFileInvalid(
                "refusing to remove an unexpected item at the legacy token path"
            )
        }
        do {
            try FileManager.default.removeItem(at: legacyURL)
        } catch {
            throw TokenStoreError.legacyFileCleanupFailed(error.localizedDescription)
        }
    }

    // MARK: Encoding and error reporting

    private func encode(_ tokens: StoredTokens) throws -> Data {
        do {
            return try JSONEncoder().encode(tokens)
        } catch {
            throw TokenStoreError.encodingFailed(error.localizedDescription)
        }
    }

    private func decode(_ data: Data) throws -> StoredTokens {
        do {
            return try JSONDecoder().decode(StoredTokens.self, from: data)
        } catch {
            throw TokenStoreError.decodingFailed(error.localizedDescription)
        }
    }

    private func performLocked<T>(_ operation: () throws -> T) throws -> T {
        operationLock.lock()
        clearRecordedError()
        do {
            let value = try operation()
            resetNotificationDeduplicationAfterCleanOperation()
            operationLock.unlock()
            return value
        } catch {
            operationLock.unlock()
            let storageError = error as? TokenStoreError
                ?? .legacyFileReadFailed(error.localizedDescription)
            record(storageError)
            throw storageError
        }
    }

    private func clearRecordedError() {
        errorLock.lock()
        recordedError = nil
        errorLock.unlock()
    }

    /// A persistent cleanup problem can be encountered on every token read.
    /// Keep it observable through `lastError`, but notify the UI only once
    /// until a completely clean credential operation succeeds.
    private func resetNotificationDeduplicationAfterCleanOperation() {
        errorLock.lock()
        if recordedError == nil { lastNotifiedError = nil }
        errorLock.unlock()
    }

    private func record(_ error: TokenStoreError) {
        errorLock.lock()
        recordedError = error
        let shouldNotify = lastNotifiedError != error
        lastNotifiedError = error
        errorLock.unlock()

        AppLog.storage.error("Credential storage failed: \(String(describing: error), privacy: .private)")
        if shouldNotify {
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: Self.didEncounterErrorNotification,
                    object: self,
                    userInfo: [Self.errorUserInfoKey: error]
                )
            }
        }
    }
}
