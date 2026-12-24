import AppKit
import CryptoKit
import Foundation
import Security

enum AuthError: LocalizedError {
    case noClientId
    case invalidRedirectURI
    case secureRandomFailed(OSStatus)
    case tokenExchangeFailed(String)
    case tokenStorageFailed(String)
    case missingRefreshToken
    case notLoggedIn

    var errorDescription: String? {
        switch self {
        case .noClientId:
            return "No Spotify client ID configured. Run `lyrbar setup <client_id>` or use the menu."
        case .invalidRedirectURI:
            return "The local Spotify redirect URI is invalid. Check the callback port and try again."
        case .secureRandomFailed(let status):
            return "Could not securely prepare Spotify login (OSStatus \(status))."
        case .tokenExchangeFailed(let message):
            return "Spotify token exchange failed: \(message)"
        case .tokenStorageFailed(let message):
            return "Spotify credentials could not be stored securely: \(message)"
        case .missingRefreshToken:
            return "Spotify did not provide a refresh token. Please log in again."
        case .notLoggedIn:
            return "Not logged in to Spotify."
        }
    }
}

/// Handles the OAuth Authorization Code + PKCE flow and access-token refresh.
/// Login and refresh are each single-flight, so repeated UI actions or parallel
/// API requests share one underlying operation.
final class SpotifyAuth: @unchecked Sendable {
    private struct LoginOperation {
        let id: UUID
        let generation: UInt64
        let server: LoopbackServer
        let task: Task<Void, Error>
    }

    private struct RefreshOperation {
        let id: UUID
        let generation: UInt64
        let task: Task<String, Error>
    }

    private let settings = Settings.shared
    private let store = TokenStore.shared
    private let operationLock = NSLock()
    private var loginOperation: LoginOperation?
    private var refreshOperation: RefreshOperation?
    /// Invalidates work which started before an explicit login cancellation or
    /// logout. Token writes are checked and performed while holding the same
    /// lock, so either action is linearized against a late network response.
    private var sessionGeneration: UInt64 = 0

    func hasStoredCredentials() throws -> Bool {
        do {
            return try store.loadThrowing() != nil
        } catch {
            throw AuthError.tokenStorageFailed(error.localizedDescription)
        }
    }

    // MARK: Login

    /// Opens Spotify authorization in the default browser and waits up to
    /// three minutes for a verified loopback callback.
    func login() async throws {
        if let operation = currentLoginOperation() {
            try await awaitLogin(operation)
            return
        }

        guard let clientId = settings.clientId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !clientId.isEmpty else {
            throw AuthError.noClientId
        }

        let redirectURI = settings.redirectURI
        guard let redirectURL = URL(string: redirectURI),
              redirectURL.scheme?.lowercased() == "http",
              redirectURL.host == "127.0.0.1",
              let redirectPort = redirectURL.port,
              let callbackPort = UInt16(exactly: redirectPort) else {
            throw AuthError.invalidRedirectURI
        }

        let verifier = try Self.randomURLSafe(byteCount: 64)
        let challenge = Self.codeChallenge(for: verifier)
        let state = try Self.randomURLSafe(byteCount: 32)

        guard var authorization = URLComponents(string: "https://accounts.spotify.com/authorize") else {
            throw AuthError.invalidRedirectURI
        }
        authorization.queryItems = [
            .init(name: "client_id", value: clientId),
            .init(name: "response_type", value: "code"),
            .init(name: "redirect_uri", value: redirectURI),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "code_challenge", value: challenge),
            .init(name: "scope", value: Settings.scopes),
            .init(name: "state", value: state),
        ]
        guard let authorizationURL = authorization.url else {
            throw AuthError.invalidRedirectURI
        }

        let operation = makeOrJoinLoginOperation(
            clientId: clientId,
            redirectURI: redirectURI,
            callbackPort: callbackPort,
            callbackPath: redirectURL.path,
            verifier: verifier,
            state: state,
            authorizationURL: authorizationURL
        )
        try await awaitLogin(operation)
    }

    /// Explicit cancellation closes the listener and cancels an in-progress
    /// token request. It is safe to call more than once.
    func cancelLogin() {
        cancelLogin(operationID: nil)
    }

    /// Cancels every in-flight authorization operation and removes persisted
    /// credentials. Once this returns, an older network response cannot put
    /// those credentials back into Keychain.
    func logout() throws {
        operationLock.lock()
        sessionGeneration &+= 1
        let login = loginOperation
        let refresh = refreshOperation
        loginOperation = nil
        refreshOperation = nil
        operationLock.unlock()

        login?.server.cancel()
        login?.task.cancel()
        refresh?.task.cancel()

        do {
            try store.clearThrowing()
        } catch {
            throw AuthError.tokenStorageFailed(error.localizedDescription)
        }
    }

    private func currentLoginOperation() -> LoginOperation? {
        operationLock.lock()
        defer { operationLock.unlock() }
        return loginOperation
    }

    private func makeOrJoinLoginOperation(
        clientId: String,
        redirectURI: String,
        callbackPort: UInt16,
        callbackPath: String,
        verifier: String,
        state: String,
        authorizationURL: URL
    ) -> LoginOperation {
        operationLock.lock()
        defer { operationLock.unlock() }

        if let loginOperation { return loginOperation }

        let id = UUID()
        let generation = sessionGeneration
        let server = LoopbackServer()
        let task = Task<Void, Error> { [self] in
            let code = try await server.waitForCode(
                port: callbackPort,
                expectedState: state,
                callbackPath: callbackPath,
                timeout: 180,
                onReady: { [weak self] in
                    DispatchQueue.main.async {
                        self?.openAuthorizationURLIfCurrent(
                            authorizationURL,
                            operationID: id,
                            generation: generation
                        )
                    }
                }
            )
            try Task.checkCancellation()
            try await exchange(
                code: code,
                verifier: verifier,
                clientId: clientId,
                redirectURI: redirectURI,
                expectedGeneration: generation
            )
        }
        let operation = LoginOperation(id: id, generation: generation,
                                       server: server, task: task)
        loginOperation = operation
        return operation
    }

    private func openAuthorizationURLIfCurrent(
        _ url: URL,
        operationID: UUID,
        generation: UInt64
    ) {
        operationLock.lock()
        defer { operationLock.unlock() }
        guard sessionGeneration == generation,
              loginOperation?.id == operationID,
              loginOperation?.generation == generation,
              loginOperation?.task.isCancelled == false else { return }
        _ = NSWorkspace.shared.open(url)
    }

    private func awaitLogin(_ operation: LoginOperation) async throws {
        defer { clearLoginOperation(operation.id) }
        try await withTaskCancellationHandler(operation: {
            try await operation.task.value
        }, onCancel: { [weak self] in
            self?.cancelLogin(operationID: operation.id)
        })
    }

    private func clearLoginOperation(_ id: UUID) {
        operationLock.lock()
        if loginOperation?.id == id { loginOperation = nil }
        operationLock.unlock()
    }

    private func cancelLogin(operationID: UUID?) {
        operationLock.lock()
        guard let operation = loginOperation,
              operationID == nil || operation.id == operationID else {
            operationLock.unlock()
            return
        }
        // Cancellation may arrive after the token task's final cooperative
        // cancellation check. Advance the generation while holding the same
        // lock used by `persist` so that task still cannot commit credentials
        // or mark this authorization current.
        sessionGeneration &+= 1
        loginOperation = nil
        operationLock.unlock()

        operation.server.cancel()
        operation.task.cancel()
    }

    private func exchange(
        code: String,
        verifier: String,
        clientId: String,
        redirectURI: String,
        expectedGeneration: UInt64
    ) async throws {
        var request = URLRequest(url: URL(string: "https://accounts.spotify.com/api/token")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = form([
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": redirectURI,
            "client_id": clientId,
            "code_verifier": verifier,
        ])
        _ = try await performTokenRequest(request,
                                          expectedGeneration: expectedGeneration,
                                          marksAuthorizationCurrent: true)
    }

    // MARK: Token access / refresh

    /// Returns a valid access token, refreshing if it is expired or near expiry,
    /// or if Spotify just refused it although it looked valid.
    func validAccessToken(refusing refused: String? = nil) async throws -> String {
        try Task.checkCancellation()
        let generation = currentSessionGeneration()

        let tokens: StoredTokens
        do {
            guard let loaded = try store.loadThrowing() else {
                throw AuthError.notLoggedIn
            }
            tokens = loaded
        } catch let error as AuthError {
            throw error
        } catch {
            throw AuthError.tokenStorageFailed(error.localizedDescription)
        }

        if tokens.accessToken != refused, Date().timeIntervalSince1970 < tokens.expiresAt - 30 {
            try validateSessionGeneration(generation)
            return tokens.accessToken
        }
        guard !tokens.refreshToken.isEmpty else { throw AuthError.missingRefreshToken }
        guard let clientId = settings.clientId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !clientId.isEmpty else {
            throw AuthError.noClientId
        }

        let operation = makeOrJoinRefreshOperation(tokens: tokens, clientId: clientId,
                                                   generation: generation)
        defer { clearRefreshOperation(operation.id) }
        let accessToken = try await operation.task.value
        try Task.checkCancellation()
        return accessToken
    }

    private func makeOrJoinRefreshOperation(
        tokens: StoredTokens,
        clientId: String,
        generation: UInt64
    ) -> RefreshOperation {
        operationLock.lock()
        defer { operationLock.unlock() }

        if let refreshOperation, refreshOperation.generation == generation {
            return refreshOperation
        }

        let id = UUID()
        let task = Task<String, Error> { [self] in
            // Another refresh may have finished since the caller read the tokens.
            // Each refresh token should only be used once.
            if let latest = try? store.loadThrowing(), latest.accessToken != tokens.accessToken,
               Date().timeIntervalSince1970 < latest.expiresAt - 30 {
                return latest.accessToken
            }
            var request = URLRequest(url: URL(string: "https://accounts.spotify.com/api/token")!)
            request.httpMethod = "POST"
            request.timeoutInterval = 20
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.httpBody = form([
                "grant_type": "refresh_token",
                "refresh_token": tokens.refreshToken,
                "client_id": clientId,
            ])
            let refreshed = try await performTokenRequest(
                request,
                fallbackRefresh: tokens.refreshToken,
                expectedGeneration: generation,
                marksAuthorizationCurrent: false
            )
            return refreshed.accessToken
        }
        let operation = RefreshOperation(id: id, generation: generation, task: task)
        refreshOperation = operation
        return operation
    }

    private func currentSessionGeneration() -> UInt64 {
        operationLock.lock()
        defer { operationLock.unlock() }
        return sessionGeneration
    }

    private func validateSessionGeneration(_ expected: UInt64) throws {
        operationLock.lock()
        defer { operationLock.unlock() }
        guard sessionGeneration == expected else { throw CancellationError() }
    }

    private func clearRefreshOperation(_ id: UUID) {
        operationLock.lock()
        if refreshOperation?.id == id { refreshOperation = nil }
        operationLock.unlock()
    }

    private struct TokenResponse: Decodable {
        var access_token: String
        var refresh_token: String?
        var expires_in: Double
    }

    private struct TokenErrorResponse: Decodable {
        var error: String?
        var error_description: String?
    }

    @discardableResult
    private func performTokenRequest(
        _ request: URLRequest,
        fallbackRefresh: String? = nil,
        expectedGeneration: UInt64,
        marksAuthorizationCurrent: Bool
    ) async throws -> StoredTokens {
        try Task.checkCancellation()
        let (data, response) = try await AppNetwork.session.data(for: request)
        try Task.checkCancellation()

        guard let http = response as? HTTPURLResponse else {
            throw AuthError.tokenExchangeFailed("Spotify returned an invalid response.")
        }
        // An outage says nothing about the login. Only a refusal ends it.
        if http.statusCode == 429 {
            throw SpotifyError.rateLimited(retryAfter: spotifyRetryDelay(http, attempt: 0))
        }
        if http.statusCode >= 500 {
            throw SpotifyError.network("Spotify's login service answered with HTTP \(http.statusCode).")
        }
        guard (200...299).contains(http.statusCode) else {
            let detail = Self.tokenErrorMessage(from: data)
            throw AuthError.tokenExchangeFailed(
                "Spotify rejected the request (HTTP \(http.statusCode))\(detail.isEmpty ? "." : ": \(detail)")"
            )
        }

        let tokenResponse: TokenResponse
        do {
            tokenResponse = try JSONDecoder().decode(TokenResponse.self, from: data)
        } catch {
            throw AuthError.tokenExchangeFailed("Spotify returned an invalid token response.")
        }

        guard !tokenResponse.access_token.isEmpty,
              tokenResponse.expires_in.isFinite,
              tokenResponse.expires_in > 0 else {
            throw AuthError.tokenExchangeFailed("Spotify returned incomplete token data.")
        }
        let refreshToken = tokenResponse.refresh_token ?? fallbackRefresh ?? ""
        guard !refreshToken.isEmpty else { throw AuthError.missingRefreshToken }

        let tokens = StoredTokens(
            accessToken: tokenResponse.access_token,
            refreshToken: refreshToken,
            expiresAt: Date().timeIntervalSince1970 + tokenResponse.expires_in
        )
        try Task.checkCancellation()
        try persist(tokens, expectedGeneration: expectedGeneration,
                    marksAuthorizationCurrent: marksAuthorizationCurrent)
        return tokens
    }

    /// Synchronous boundary keeps the generation check and Keychain write one
    /// atomic critical section without taking an NSLock in async code.
    private func persist(_ tokens: StoredTokens,
                         expectedGeneration: UInt64,
                         marksAuthorizationCurrent: Bool) throws {
        operationLock.lock()
        defer { operationLock.unlock() }
        guard sessionGeneration == expectedGeneration else {
            throw CancellationError()
        }
        do {
            try store.saveThrowing(tokens)
            if marksAuthorizationCurrent {
                settings.authorizationVersion = Settings.grantedAuthorizationVersion
            }
        } catch {
            throw AuthError.tokenStorageFailed(error.localizedDescription)
        }
    }

    // MARK: PKCE and request helpers

    private static func randomURLSafe(byteCount: Int) throws -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            throw AuthError.secureRandomFailed(status)
        }
        return base64url(Data(bytes))
    }

    private static func codeChallenge(for verifier: String) -> String {
        let hash = SHA256.hash(data: Data(verifier.utf8))
        return base64url(Data(hash))
    }

    private static func base64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func form(_ params: [String: String]) -> Data {
        let encoded = params.keys.sorted().map { key in
            let value = params[key] ?? ""
            return "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: .urlQueryValueAllowed) ?? "")"
        }.joined(separator: "&")
        return Data(encoded.utf8)
    }

    private static func tokenErrorMessage(from data: Data) -> String {
        guard let response = try? JSONDecoder().decode(TokenErrorResponse.self, from: data) else {
            return ""
        }
        let source = response.error_description ?? response.error ?? ""
        let allowed = source.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) || $0 == " "
        }
        return String(String.UnicodeScalarView(allowed)).prefix(300).description
    }
}

extension CharacterSet {
    /// URL query value allowed set (stricter than .urlQueryAllowed which keeps &=+).
    static let urlQueryValueAllowed: CharacterSet = {
        var characters = CharacterSet.alphanumerics
        characters.insert(charactersIn: "-._~")
        return characters
    }()
}
