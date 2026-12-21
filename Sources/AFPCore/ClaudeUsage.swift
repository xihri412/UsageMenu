import Foundation
import Security
import CryptoKit
import Darwin

/// Claude subscription percentages, not API billing or locally counted tokens.
public struct ClaudeSnapshot: Equatable, Sendable {
    public let windows: [WhamWindow]
    public var weekly: WhamWindow? { windows.first { $0.id == "seven_day" } }
    public init(windows: [WhamWindow]) { self.windows = windows }
}
public enum ClaudeUsageParser {
    public static func parse(_ data: Data, status: Int) throws -> ClaudeSnapshot {
        if status == 401 { throw AFPError.credential }
        if status == 403 { throw AFPError.forbidden }
        guard status == 200 else { throw AFPError.server(status) }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw AFPError.malformed }
        let definitions = [("five_hour", "5 小时", 18000), ("seven_day", "本周", 604800),
                           ("seven_day_sonnet", "本周 · Sonnet", 604800), ("seven_day_opus", "本周 · Opus", 604800)]
        let fractional = ISO8601DateFormatter(); fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let ordinary = ISO8601DateFormatter()
        var windows: [WhamWindow] = []
        for (id, title, duration) in definitions {
            guard let item = object[id] as? [String: Any],
                  let number = item["utilization"] as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite,
                  !number.decimalValue.isNaN, number.doubleValue >= 0 else { continue }
            let reset = (item["resets_at"] as? String).flatMap { fractional.date(from: $0) ?? ordinary.date(from: $0) }
            // Preserve the reported number, clamp only the visual track in WhamWindow.progress.
            windows.append(WhamWindow(id: id, title: title, usedPercent: number.decimalValue,
                                      windowSeconds: duration, resetAfterSeconds: nil, resetAt: reset))
        }
        guard windows.contains(where: { $0.id == "five_hour" || $0.id == "seven_day" }) else { throw AFPError.malformed }
        return ClaudeSnapshot(windows: windows)
    }
}
public enum ClaudeConfiguration {
    public static var directory: String? {
        // A normal install follows the default Claude Code login; the explicit environment override is for diagnostics.
        let value = ProcessInfo.processInfo.environment["USAGEMENU_CLAUDE_CONFIG_DIR"]
            ?? ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]
        return value.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0).standardizedFileURL.path }
    }
    public static func service(directory: String?) -> String {
        let suffix = directory.map { "-" + SHA256.hash(data: Data($0.precomposedStringWithCanonicalMapping.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined() } ?? ""
        return "Claude Code-credentials" + suffix
    }
    public static var executable: String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let paths = [home + "/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
            + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { String($0) + "/claude" }
        return paths.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}
/// Keep the complete CLI-owned JSON so a token rotation never drops unrelated fields.
public struct ClaudeCredential: Sendable, Equatable {
    public let raw: Data
    public let accessToken: String
    public let refreshToken: String?
    public let expiresAt: Date?
    public let plan: String
    public init(data: Data) throws {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any],
              let access = oauth["accessToken"] as? String, !access.isEmpty,
              let scopes = oauth["scopes"] as? [String], scopes.contains("user:profile") else { throw AFPError.credential }
        raw = data; accessToken = access; refreshToken = oauth["refreshToken"] as? String
        expiresAt = (oauth["expiresAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
        let type = oauth["subscriptionType"] as? String
        plan = type == "pro" ? "Pro" : type == "max" ? "Max" : "订阅账号"
    }
    public func rotating(response: Data, now: Date) throws -> ClaudeCredential {
        guard let result = try? JSONSerialization.jsonObject(with: response) as? [String: Any],
              let token = result["access_token"] as? String, !token.isEmpty,
              let seconds = result["expires_in"] as? NSNumber,
              CFGetTypeID(seconds) != CFBooleanGetTypeID(), seconds.doubleValue.isFinite, seconds.doubleValue > 0,
              var root = try JSONSerialization.jsonObject(with: raw) as? [String: Any],
              var oauth = root["claudeAiOauth"] as? [String: Any] else { throw AFPError.malformed }
        oauth["accessToken"] = token
        oauth["expiresAt"] = now.addingTimeInterval(seconds.doubleValue).timeIntervalSince1970 * 1000
        if let refresh = result["refresh_token"] as? String, !refresh.isEmpty { oauth["refreshToken"] = refresh }
        if let scopes = result["scope"] as? String { oauth["scopes"] = scopes.split(separator: " ").map(String.init) }
        root["claudeAiOauth"] = oauth
        return try ClaudeCredential(data: JSONSerialization.data(withJSONObject: root))
    }
}
public protocol ClaudeCredentialStore: Sendable {
    func load() async throws -> ClaudeCredential?
    /// Do not overwrite a login/token that changed while the HTTP request was in flight.
    func replace(_ credential: ClaudeCredential, expecting previous: ClaudeCredential) async throws -> ClaudeCredential
}
public struct ClaudeKeychainStore: ClaudeCredentialStore {
    public let directory: String?
    public init(directory: String? = nil) { self.directory = directory }
    public func load() async throws -> ClaudeCredential? {
        try await ClaudeSecurityCLI.shared.load(service: ClaudeConfiguration.service(directory: directory))
    }
    public func replace(_ credential: ClaudeCredential, expecting previous: ClaudeCredential) async throws -> ClaudeCredential {
        try await ClaudeSecurityCLI.shared.replace(credential, expecting: previous, service: ClaudeConfiguration.service(directory: directory))
    }

}
/// One-time, explicitly requested migration from the isolated authorization probe to the default CLI account.
/// No token is written to a file or command argument; an existing default login is never overwritten.
public enum ClaudeCredentialMigration {
    public static func adopt(directory: String) async throws {
        let destination = ClaudeKeychainStore()
        if try await destination.load() != nil { return }
        guard let source = try await ClaudeKeychainStore(directory: directory).load() else { throw AFPError.notConfigured }
        try await ClaudeSecurityCLI.shared.create(source, service: ClaudeConfiguration.service(directory: nil))
    }
}
/// Uses only pinned Anthropic hosts. The shared transport rejects all redirects and disables disk caching.
public actor ClaudeOAuthClient {
    public static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    public static let tokenURL = URL(string: "https://platform.claude.com/v1/oauth/token")!
    private let store: any ClaudeCredentialStore
    private let transport: any CodexHTTPTransport
    private let now: @Sendable () -> Date
    private var retryAt: Date?
    private var pending: Task<(ClaudeSnapshot, String), Error>?
    public init(store: any ClaudeCredentialStore, transport: any CodexHTTPTransport = URLSessionCodexTransport(),
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store; self.transport = transport; self.now = now
    }
    public func fetch() async throws -> (ClaudeSnapshot, String) {
        if let pending { return try await pending.value }
        let task = Task { try await performFetch() }; pending = task
        defer { pending = nil }
        return try await task.value
    }
    func refresh(_ old: ClaudeCredential) async throws -> ClaudeCredential {
        guard let latest = try await store.load() else { throw AFPError.notConfigured }
        if latest != old { return latest }
        guard let refresh = old.refreshToken, !refresh.isEmpty else { throw AFPError.credential }
        var request = URLRequest(url: Self.tokenURL); request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["grant_type": "refresh_token", "refresh_token": refresh,
            "client_id": "9d1c250a-e61b-44d9-88ed-5944d1962f5e"])
        let (data, response) = try await transport.perform(request)
        if response.statusCode == 400 || response.statusCode == 401 {
            // A separately running CLI may have refreshed first; use its latest token once.
            if let concurrent = try await store.load(), concurrent != old { return concurrent }
            throw AFPError.credential
        }
        guard response.statusCode == 200 else { throw AFPError.server(response.statusCode) }
        return try await store.replace(old.rotating(response: data, now: now()), expecting: old)
    }
    private func usage(_ credential: ClaudeCredential) async throws -> ClaudeSnapshot {
        var request = URLRequest(url: Self.usageURL)
        request.setValue("Bearer " + credential.accessToken, forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("UsageMenu/1.1", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await transport.perform(request)
        if response.statusCode == 429 {
            let seconds = Double(response.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 720
            retryAt = now().addingTimeInterval(max(60, min(seconds, 86400)))
        }
        return try ClaudeUsageParser.parse(data, status: response.statusCode)
    }
    private func performFetch() async throws -> (ClaudeSnapshot, String) {
        if let retryAt, retryAt > now() { throw AFPError.server(429) }
        guard var credential = try await store.load() else { throw AFPError.notConfigured }
        var refreshed = false
        if let expiry = credential.expiresAt, expiry <= now().addingTimeInterval(60) {
            credential = try await refresh(credential); refreshed = true
        }
        do { return (try await usage(credential), credential.plan) }
        catch AFPError.credential where !refreshed {
            credential = try await refresh(credential)
            return (try await usage(credential), credential.plan)
        }
    }
}
/// CLI is used only for interactive official login. Periodic usage requests are direct OAuth HTTP.
public enum ClaudeCLILogin {
    public static func login(directory: String?) async throws {
        guard let executable = ClaudeConfiguration.executable else { throw AFPError.cliNotInstalled }
        try await Task.detached {
            var env = ProcessInfo.processInfo.environment
            for key in Array(env.keys) where key.hasPrefix("ANTHROPIC_") || key.hasPrefix("CLAUDE_CODE_") || key == "CLAUDE_CONFIG_DIR" || key == "CLAUDE_SECURESTORAGE_CONFIG_DIR" {
                env.removeValue(forKey: key)
            }
            if let directory { env["CLAUDE_CONFIG_DIR"] = directory }
            env["TERM"] = "xterm-256color"
            var master: Int32 = -1, slave: Int32 = -1
            guard openpty(&master, &slave, nil, nil, nil) == 0 else { throw AFPError.offline }
            let readHandle = FileHandle(fileDescriptor: master, closeOnDealloc: true)
            let terminal = FileHandle(fileDescriptor: slave, closeOnDealloc: true)
            defer { try? readHandle.close(); try? terminal.close() }
            // Drain and discard output, including authorization URLs. The official CLI opens the browser.
            readHandle.readabilityHandler = { handle in
                var bytes = [UInt8](repeating: 0, count: 16384)
                _ = Darwin.read(handle.fileDescriptor, &bytes, bytes.count)
            }
            defer { readHandle.readabilityHandler = nil }
            let process = Process(); process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = ["--setting-sources", "", "auth", "login", "--claudeai"]
            process.environment = env; process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
            process.standardInput = terminal; process.standardOutput = terminal; process.standardError = terminal
            try process.run()
            let deadline = Date().addingTimeInterval(300)
            while process.isRunning && Date() < deadline { try await Task.sleep(nanoseconds: 100_000_000) }
            if process.isRunning {
                process.terminate(); try await Task.sleep(nanoseconds: 300_000_000)
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                process.waitUntilExit(); throw AFPError.timeout
            }
            guard process.terminationStatus == 0 else { throw AFPError.credential }
        }.value
    }
}
public actor ClaudeUsageProvider: UsageProvider {
    public nonisolated let id = "claude"
    public nonisolated let displayName = "Claude"
    public nonisolated let defaultWindowID = "seven_day"
    public nonisolated let loginInstruction = "claude auth login --claudeai"
    public nonisolated let loginStartMessage = "正在打开 Claude 官方授权页，请完成 Pro / Max 登录…"
    private var client: ClaudeOAuthClient?
    private var clientDirectory: String?
    private var migrationAttempted = false
    public init() {}
    public nonisolated func failureMessage(_ error: AFPError) -> String {
        switch error {
        case .credential, .notConfigured: return "Claude 登录已失效，请重新登录"
        case .cliNotInstalled: return "未找到 Claude Code，请先安装后登录"
        case .keychain: return "Claude 凭证访问受限或钥匙串已锁定；后台已停止请求授权"
        case .forbidden: return "Claude 拒绝访问（403），请检查账号与网络"
        case .server(429): return "Claude 请求频率受限，稍后自动重试"
        default: return error.localizedDescription
        }
    }
    public func fetchUsage() async throws -> PlatformUsage {
        if !migrationAttempted {
            migrationAttempted = true
            if let index = CommandLine.arguments.firstIndex(of: "--adopt-claude-profile"), CommandLine.arguments.count > index + 1 {
                try await ClaudeCredentialMigration.adopt(directory: CommandLine.arguments[index + 1])
            }
        }
        let directory = ClaudeConfiguration.directory
        if client == nil || directory != clientDirectory {
            client = ClaudeOAuthClient(store: ClaudeKeychainStore(directory: directory)); clientDirectory = directory
        }
        do {
            let (usage, plan) = try await client!.fetch()
            return PlatformUsage(subtitle: "Claude · " + plan,  claude: usage)
        } catch AFPError.notConfigured {
            return PlatformUsage(subtitle: "未登录",  caliberNote: "登录 Claude Pro / Max 后查看账号用量", loginRequired: true)
        }
    }
    public func login() async throws {
        try await ClaudeCLILogin.login(directory: ClaudeConfiguration.directory)
        await ClaudeSecurityCLI.shared.reset(service: ClaudeConfiguration.service(directory: ClaudeConfiguration.directory))
        client = nil
    }
}
