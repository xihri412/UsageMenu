import Foundation
import Security
import CryptoKit
import Darwin

/// Our own OAuth credential set. It is never read from `~/.codex/auth.json` — every value
/// originates from this app's own OAuth flow.
public struct CodexCredential: Equatable, Sendable, Codable {
    public var accessToken: String
    public var idToken: String
    public var refreshToken: String
    public var accountID: String
    public var lastRefresh: Date
    public init(accessToken: String, idToken: String, refreshToken: String, accountID: String, lastRefresh: Date) {
        self.accessToken = accessToken; self.idToken = idToken; self.refreshToken = refreshToken
        self.accountID = accountID; self.lastRefresh = lastRefresh
    }
    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token", idToken = "id_token", refreshToken = "refresh_token",
             accountID = "account_id", lastRefresh = "last_refresh"
    }
}

public protocol CodexCredentialStore: Sendable {
    func load() async throws -> CodexCredential?
    func save(_ credential: CodexCredential) async throws
    func clear() async throws
}

/// Encrypted at rest by the system Keychain. The encoded blob is never written to a plain file.
public struct KeychainCodexCredentialStore: CodexCredentialStore {
    public static let service = "com.usagemenu.personal.codex"
    public static let account = "codex-default"
    public init() {}
    private func baseQuery() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: Self.service,
         kSecAttrAccount as String: Self.account]
    }
    public func load() async throws -> CodexCredential? {
        try await Task.detached(priority: .userInitiated) {
            var query = baseQuery()
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound { return nil }
            guard status == errSecSuccess else { throw AFPError.keychain(status) }
            guard let data = result as? Data,
                  let credential = try? JSONDecoder().decode(CodexCredential.self, from: data) else {
                throw AFPError.notConfigured
            }
            return credential
        }.value
    }
    public func save(_ credential: CodexCredential) async throws {
        try await Task.detached(priority: .userInitiated) {
            let data = try JSONEncoder().encode(credential)
            var query = baseQuery()
            var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            if status == errSecItemNotFound {
                query[kSecValueData as String] = data
                query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
                status = SecItemAdd(query as CFDictionary, nil)
            }
            guard status == errSecSuccess else { throw AFPError.keychain(status) }
        }.value
    }
    public func clear() async throws {
        try await Task.detached(priority: .userInitiated) {
            let status = SecItemDelete(baseQuery() as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw AFPError.keychain(status)
            }
        }.value
    }
}

/// Public OAuth configuration from openai/codex @ d4205609.
public enum CodexOAuthConfig {
    public static let clientID = "app_EMoamEEZ73f0CkXaXp7hrann"
    public static let tokenEndpoint = URL(string: "https://auth.openai.com/oauth/token")!
    public static let authorizeEndpoint = URL(string: "https://auth.openai.com/oauth/authorize")!
    public static let scope = "openid profile email offline_access api.connectors.read api.connectors.invoke"
    public static let originator = "codex_cli_rs"
    public static let primaryPort = 1455
    public static let fallbackPort = 1457
    public static let callbackPath = "/auth/callback"
    public static let loginTimeout: TimeInterval = 300
}

private struct TokenResponse: Decodable {
    let access_token: String?
    let id_token: String?
    let refresh_token: String?
    let error: String?
}

/// Refreshes and exchanges OAuth tokens. Holds no credential state itself.
public struct CodexTokenClient: Sendable {
    private let transport: CodexHTTPTransport
    public init(transport: CodexHTTPTransport = URLSessionCodexTransport()) {
        self.transport = transport
    }
    /// Refresh grant. Per pinned client: JSON body, no resource parameter; the returned
    /// refresh token is rotated when present.
    public func refresh(credential: CodexCredential, now: Date = Date()) async throws -> CodexCredential {
        var request = URLRequest(url: CodexOAuthConfig.tokenEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "grant_type": "refresh_token",
            "client_id": CodexOAuthConfig.clientID,
            "refresh_token": credential.refreshToken
        ])
        let (data, response) = try await transport.perform(request)
        let token = try Self.decode(data: data, status: response.statusCode)
        guard let access = token.access_token, !access.isEmpty else { throw AFPError.malformed }
        var updated = credential
        updated.accessToken = access
        if let id = token.id_token, !id.isEmpty {
            updated.idToken = id
            if credential.accountID.isEmpty,
               let accountID = Self.accountID(idToken: id), !accountID.isEmpty {
                updated.accountID = accountID
            }
        }
        if let rotated = token.refresh_token, !rotated.isEmpty { updated.refreshToken = rotated }
        updated.lastRefresh = now
        return updated
    }
    /// Authorization-code exchange. Per pinned client this grant uses form encoding.
    public func exchange(code: String, redirectURI: String, codeVerifier: String) async throws -> TokenSet {
        var request = URLRequest(url: CodexOAuthConfig.tokenEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let body: [(String, String)] = [
            ("grant_type", "authorization_code"),
            ("client_id", CodexOAuthConfig.clientID),
            ("code", code),
            ("redirect_uri", redirectURI),
            ("code_verifier", codeVerifier)
        ]
        request.httpBody = Self.formEncoded(body)
        let (data, response) = try await transport.perform(request)
        let token = try Self.decode(data: data, status: response.statusCode)
        guard let access = token.access_token, !access.isEmpty,
              let id = token.id_token, !id.isEmpty else { throw AFPError.malformed }
        return TokenSet(accessToken: access, idToken: id,
                        refreshToken: token.refresh_token ?? "",
                        accountID: Self.accountID(idToken: id) ?? "")
    }
    public struct TokenSet: Equatable, Sendable {
        public let accessToken: String
        public let idToken: String
        public let refreshToken: String
        public let accountID: String
    }
    private static func formEncoded(_ pairs: [(String, String)]) -> Data {
        var components = URLComponents()
        components.queryItems = pairs.map { URLQueryItem(name: $0.0, value: $0.1) }
        return Data((components.percentEncodedQuery ?? "").utf8)
    }
    private static func decode(data: Data, status: Int) throws -> TokenResponse {
        if status == 401 { throw AFPError.credential }
        if status == 403 { throw AFPError.forbidden }
        if status == 408 || status == 504 { throw AFPError.timeout }
        if (500..<600).contains(status) { throw AFPError.server(status) }
        guard (200..<300).contains(status) else {
            if let token = try? JSONDecoder().decode(TokenResponse.self, from: data),
               let error = token.error, isPermanentFailure(error) {
                throw AFPError.credential
            }
            throw AFPError.server(status)
        }
        guard let token = try? JSONDecoder().decode(TokenResponse.self, from: data) else {
            throw AFPError.malformed
        }
        if let error = token.error {
            if isPermanentFailure(error) { throw AFPError.credential }
            throw AFPError.malformed
        }
        return token
    }
    /// Pinned manager recognizes these permanent failures: the user must log in again.
    private static func isPermanentFailure(_ error: String) -> Bool {
        ["refresh_token_expired", "refresh_token_reused", "refresh_token_invalidated",
         "invalid_grant"].contains(error)
    }
    /// Extract the account claim from our own freshly-obtained ID token, in memory only.
    /// No signature verification; the claim is used solely for the account header.
    static func accountID(idToken: String) -> String? {
        let segments = idToken.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count >= 2 else { return nil }
        var encoded = String(segments[1])
        encoded = encoded.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        encoded += String(repeating: "=", count: (4 - encoded.count % 4) % 4)
        guard let data = Data(base64Encoded: encoded),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        guard let account = claims["chatgpt_account_id"] as? String, !account.isEmpty else { return nil }
        return account
    }
}

// MARK: - PKCE

/// Mirrors the pinned pkce.rs: 64 random bytes, URL-safe base64 no padding; S256 challenge.
public struct CodexPKCE: Equatable, Sendable {
    public let verifier: String
    public let challenge: String
    public static func generate(random: (Int) -> Data = SecRandomData.bytes(count:)) -> CodexPKCE {
        let raw = random(64)
        let verifier = raw.base64URLEncodedString()
        let digest = SHA256.hash(data: Data(verifier.utf8))
        let challenge = Data(digest).base64URLEncodedString()
        return CodexPKCE(verifier: verifier, challenge: challenge)
    }
}

public enum SecRandomData {
    public static func bytes(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return Data(bytes)
    }
}

private extension Data {
    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }
}

// MARK: - Loopback callback server

public struct CodexCallback: Equatable, Sendable {
    public let code: String?
    public let state: String?
    public let error: String?
}

/// Serves the single OAuth redirect request on loopback. Injected so coordinator tests
/// never depend on real sockets.
public protocol CodexCallbackServer: Sendable {
    /// Bind to the first usable port (loopback only); returns the port actually bound.
    func start(ports: [Int]) async throws -> Int
    /// Await the one redirect.
    func waitForCallback(expectedState: String) async throws -> CodexCallback
    func cancel() async
}

/// POSIX one-shot loopback HTTP server. Connections are served on a detached background
/// thread so the cooperative thread pool is never blocked. Mirrors a std::net TcpListener
/// (as in the pinned client), bound exclusively to 127.0.0.1.
public final class PosixCallbackServer: CodexCallbackServer, @unchecked Sendable {
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var boundPort = 0
    private let bridge = CallbackBridge()
    public init() {}

    public func start(ports: [Int]) async throws -> Int {
        try await Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { throw AFPError.offline }
            return try self.bind(ports: ports)
        }.value
    }

    private func bind(ports: [Int]) throws -> Int {
        let candidates = ports.isEmpty
            ? [CodexOAuthConfig.primaryPort, CodexOAuthConfig.fallbackPort] : ports
        for port in candidates {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { continue }
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in(
                sin_len: UInt8(MemoryLayout<sockaddr_in>.size),
                sin_family: sa_family_t(AF_INET),
                sin_port: port == 0 ? 0 : in_port_t(port).bigEndian,
                sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")),
                sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
            let rc = withUnsafeMutablePointer(to: &addr) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard rc == 0 else { close(fd); continue }
            guard listen(fd, 8) == 0 else { close(fd); continue }
            var actual = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &actual) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(fd, $0, &length)
                }
            }
            let worker = PosixServe(fd: fd, bridge: bridge)
            let context = Unmanaged.passRetained(worker).toOpaque()
            var thread: pthread_t?
            let created = pthread_create(&thread, nil, { raw in
                let serve = Unmanaged<PosixServe>.fromOpaque(raw).takeRetainedValue()
                serve.run()
                return nil
            }, context)
            guard created == 0 else {
                Unmanaged<PosixServe>.fromOpaque(context).release()
                close(fd)
                continue
            }
            pthread_detach(thread!)
            lock.lock()
            listenFD = fd
            boundPort = Int(in_port_t(bigEndian: actual.sin_port))
            lock.unlock()
            return boundPort
        }
        throw AFPError.offline
    }

    public func waitForCallback(expectedState: String) async throws -> CodexCallback {
        try await bridge.wait(timeout: CodexOAuthConfig.loginTimeout)
    }

    public func cancel() async {
        stopListening()
        bridge.fail(AFPError.timeout)
    }

    private nonisolated func stopListening() {
        lock.lock()
        let fd = listenFD
        listenFD = -1
        lock.unlock()
        if fd >= 0 { close(fd) }
    }

    /// Extracts whitelisted callback fields from one raw HTTP GET request.
    public static func parseRequest(_ text: String) -> CodexCallback? {
        guard let firstLine = text.components(separatedBy: "\r\n").first,
              firstLine.hasPrefix("GET \(CodexOAuthConfig.callbackPath)"),
              let space = firstLine.firstIndex(of: " "),
              let question = firstLine[space...].firstIndex(of: "?") else { return nil }
        let queryEnd = firstLine[question...].firstIndex(of: " ") ?? firstLine.endIndex
        let query = String(firstLine[firstLine.index(after: question)..<queryEnd])
        let items = URLComponents(string: "?\(query)")?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        return CodexCallback(code: value("code"), state: value("state"), error: value("error"))
    }

    static func successResponse() -> Data {
        let body = "<!doctype html><html lang=\"zh\"><body style=\"font:16px -apple-system;padding:40px;text-align:center\">Codex 登录成功，请返回菜单栏继续。</body></html>"
        let header = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
        return Data((header + body).utf8)
    }
}

/// Accepts the single redirect on a detached thread, serves the page, then stops.
private final class PosixServe {
    private let fd: Int32
    private let bridge: CallbackBridge
    init(fd: Int32, bridge: CallbackBridge) {
        self.fd = fd; self.bridge = bridge
    }
    func run() {
        defer { close(fd) }
        var peer = sockaddr()
        var peerLength = socklen_t(MemoryLayout<sockaddr>.size)
        let client = accept(fd, &peer, &peerLength)
        guard client >= 0 else { bridge.fail(AFPError.offline); return }
        defer { close(client) }
        var buffer = [UInt8](repeating: 0, count: 65_536)
        let received = recv(client, &buffer, buffer.count, 0)
        guard received > 0,
              let text = String(bytes: buffer.prefix(received), encoding: .utf8),
              let callback = PosixCallbackServer.parseRequest(text) else { return }
        let response = PosixCallbackServer.successResponse()
        response.withUnsafeBytes { raw in
            _ = send(client, raw.baseAddress, response.count, 0)
        }
        shutdown(client, SHUT_WR)
        bridge.succeed(callback)
    }
}

/// Thread-safe bridge between the POSIX accept thread and one waiting continuation.
private final class CallbackBridge: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<CodexCallback, Error>?
    private var earlyResult: Result<CodexCallback, Error>?

    func succeed(_ callback: CodexCallback) { resume(.success(callback)) }
    func fail(_ error: Error) { resume(.failure(error)) }

    func wait(timeout: TimeInterval) async throws -> CodexCallback {
        let waitTask = Task { try await awaitInternal() }
        let timeoutTask = Task {
            try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            waitTask.cancel()
        }
        defer { timeoutTask.cancel() }
        return try await waitTask.value
    }

    private func awaitInternal() async throws -> CodexCallback {
        try await withCheckedThrowingContinuation { cont in
            lock.lock()
            if let result = earlyResult {
                earlyResult = nil
                lock.unlock()
                cont.resume(with: result)
            } else {
                continuation = cont
                lock.unlock()
            }
        }
    }

    private func resume(_ result: Result<CodexCallback, Error>) {
        lock.lock()
        if let continuation {
            self.continuation = nil
            lock.unlock()
            continuation.resume(with: result)
        } else {
            earlyResult = result
            lock.unlock()
        }
    }
}

// MARK: - Login coordinator

public struct CodexLoginCoordinator: Sendable {
    private let tokenClient: CodexTokenClient
    private let credentialStore: any CodexCredentialStore
    private let ports: [Int]
    private let callbackServer: any CodexCallbackServer
    public init(tokenClient: CodexTokenClient = CodexTokenClient(),
                credentialStore: any CodexCredentialStore = KeychainCodexCredentialStore(),
                callbackServer: (any CodexCallbackServer)? = nil,
                ports: [Int] = [CodexOAuthConfig.primaryPort, CodexOAuthConfig.fallbackPort]) {
        self.tokenClient = tokenClient
        self.credentialStore = credentialStore
        self.ports = ports
        self.callbackServer = callbackServer ?? PosixCallbackServer()
    }
    public func login(onEvent: @escaping @Sendable (LoginEvent) -> Void) async throws {
        let pkce = CodexPKCE.generate()
        let state = SecRandomData.bytes(count: 32).base64URLEncodedString()
        let port = try await callbackServer.start(ports: ports)
        do {
            let redirectURI = "http://127.0.0.1:\(port)\(CodexOAuthConfig.callbackPath)"
            onEvent(.authorizationURL(authorizeURL(redirectURI: redirectURI, state: state, challenge: pkce.challenge)))
            let callback = try await callbackServer.waitForCallback(expectedState: state)
            guard callback.state == state else { throw AFPError.credential }
            guard callback.error == nil else { throw AFPError.credential }
            guard let code = callback.code, !code.isEmpty else { throw AFPError.malformed }
            let tokens = try await tokenClient.exchange(code: code, redirectURI: redirectURI, codeVerifier: pkce.verifier)
            try await credentialStore.save(CodexCredential(accessToken: tokens.accessToken, idToken: tokens.idToken,
                                                     refreshToken: tokens.refreshToken, accountID: tokens.accountID,
                                                     lastRefresh: Date()))
        } catch {
            await callbackServer.cancel()
            throw error
        }
    }
    /// Builds the pinned authorize request with PKCE and the exact extra parameters.
    func authorizeURL(redirectURI: String, state: String, challenge: String) -> URL {
        let parameters: [(String, String)] = [
            ("client_id", CodexOAuthConfig.clientID),
            ("response_type", "code"),
            ("redirect_uri", redirectURI),
            ("scope", CodexOAuthConfig.scope),
            ("state", state),
            ("code_challenge", challenge),
            ("code_challenge_method", "S256"),
            ("id_token_add_organizations", "true"),
            ("codex_cli_simplified_flow", "true"),
            ("originator", CodexOAuthConfig.originator)
        ]
        var components = URLComponents(url: CodexOAuthConfig.authorizeEndpoint, resolvingAgainstBaseURL: false)!
        components.queryItems = parameters.map { URLQueryItem(name: $0.0, value: $0.1) }
        components.percentEncodedQuery = components.percentEncodedQuery?
            .replacingOccurrences(of: ":", with: "%3A")
            .replacingOccurrences(of: ",", with: "%2C")
        return components.url!
    }
}
