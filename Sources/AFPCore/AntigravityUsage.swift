import Foundation
import AppKit

/// Gemini quota of the Google account signed in to Antigravity, independent of the Claude Pro subscription.
public struct AntigravitySnapshot: Equatable, Sendable {
    public let windows: [WhamWindow]
    public let unavailableTitles: [String]
    public init(windows: [WhamWindow], unavailableTitles: [String] = []) {
        self.windows = windows; self.unavailableTitles = unavailableTitles
    }
    public var weekly: WhamWindow? {
        windows.filter { $0.windowSeconds == 604800 }.max { $0.usedPercent < $1.usedPercent }
    }
    public var fiveHour: WhamWindow? {
        windows.filter { $0.windowSeconds == 18000 }.max { $0.usedPercent < $1.usedPercent }
    }
    public var headerWindows: [WhamWindow] { [weekly, fiveHour].compactMap { $0 } }
}

public enum AntigravityUsageParser {
    /// Only the structured quota summary establishes cadence; never infer a week from a reset date.
    public static func parse(_ data: Data, status: Int) throws -> AntigravitySnapshot {
        if status == 401 { throw AFPError.credential }
        if status == 403 { throw AFPError.forbidden }
        guard status == 200 else { throw AFPError.server(status) }
        guard data.count <= 1_048_576,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw AFPError.malformed }
        if let code = root["code"], !(code is NSNull) {
            let success: Bool
            if let number = code as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() { success = number == 0 }
            else { success = (code as? String) == "OK" || (code as? String) == "0" }
            guard success else { throw AFPError.malformed }
        }
        let payload = root["response"] as? [String: Any] ?? root["summary"] as? [String: Any] ?? root
        guard let groups = payload["groups"] as? [[String: Any]] else { throw AFPError.malformed }
        let fractional = ISO8601DateFormatter(); fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let ordinary = ISO8601DateFormatter()
        var windows: [WhamWindow] = [], unavailable: [String] = []
        var seen = Set<String>()
        for group in groups {
            let name = group["displayName"] as? String ?? group["name"] as? String ?? ""
            guard let buckets = group["buckets"] as? [[String: Any]] else { continue }
            for bucket in buckets {
                guard let id = bucket["bucketId"] as? String ?? bucket["id"] as? String, !id.isEmpty else { continue }
                let family = name.lowercased()
                guard !family.contains("claude"), !family.contains("gpt"),
                      family.contains("gemini") || (family.isEmpty && id.lowercased().hasPrefix("gemini-")) else { continue }
                guard seen.insert(id).inserted else { throw AFPError.malformed }
                let rawCadence = (bucket["window"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let cadence = (rawCadence?.isEmpty == false ? rawCadence! : id).lowercased().replacingOccurrences(of: "_", with: "-")
                let duration: Int?
                if cadence == "weekly" || (rawCadence == nil && cadence.hasSuffix("-weekly")) { duration = 604800 }
                else if ["5h", "5-hour", "five-hour", "five hour", "session"].contains(cadence)
                            || (rawCadence == nil && cadence.hasSuffix("-5h")) { duration = 18000 }
                else { duration = nil }
                let title = duration == 604800 ? "本周" : duration == 18000 ? "5 小时" : "当前额度"
                // Preserve distinct Gemini families instead of summing quotas with different limits.
                let displayTitle = name.contains(where: \.isNumber) ? name + " · " + title : title
                let remaining = bucket["remaining"] as? [String: Any]
                let raw = bucket["remainingFraction"] ?? remaining?["remainingFraction"]
                    ?? ((remaining?["case"] as? String) == "remainingFraction" ? remaining?["value"] : nil)
                guard (bucket["disabled"] as? Bool) != true, let number = raw as? NSNumber,
                      CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite,
                      !number.decimalValue.isNaN, number.doubleValue >= 0, number.doubleValue <= 1 else {
                    unavailable.append(displayTitle); continue
                }
                let reset = (bucket["resetTime"] as? String).flatMap { fractional.date(from: $0) ?? ordinary.date(from: $0) }
                windows.append(WhamWindow(id: id, title: displayTitle, usedPercent: (1 - number.decimalValue) * 100,
                    windowSeconds: duration, resetAfterSeconds: nil, resetAt: reset))
            }
        }
        guard !windows.isEmpty || !unavailable.isEmpty else { throw AFPError.malformed }
        windows.sort { ($0.windowSeconds ?? Int.max, $0.id) < ($1.windowSeconds ?? Int.max, $1.id) }
        return AntigravitySnapshot(windows: windows, unavailableTitles: unavailable)
    }
}

/// Account tier from Google's `loadCodeAssist`, shown like "ChatGPT · plus" / "Claude · Pro".
/// `currentTier.name` is the product ("Antigravity"), not the subscription, so only `paidTier` names a plan.
public enum AntigravityPlanParser {
    public static let fallback = "订阅账号"
    public static func parse(_ data: Data) -> String? {
        guard data.count <= 1_048_576,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let paid = root["paidTier"] as? [String: Any], var name = (paid["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) {
            if name.hasPrefix("Google ") { name = String(name.dropFirst("Google ".count)) }
            if !name.isEmpty, name.count <= 40,
               !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }) {
                return name
            }
        }
        if (root["currentTier"] as? [String: Any])?["id"] as? String == "free-tier", root["paidTier"] == nil { return "Free" }
        return nil
    }
    public static func subtitle(_ plan: String?) -> String { "Google · " + (plan ?? fallback) }
}

/// Google login owned by Antigravity (go-keyring item `gemini` / `antigravity`). Read-only:
/// refreshed access tokens stay in memory and are never written back to Antigravity's item.
public struct AntigravityCredential: Sendable, Equatable {
    public let accessToken: String
    public let refreshToken: String
    public let expiresAt: Date?
    public init(accessToken: String, refreshToken: String, expiresAt: Date?) {
        self.accessToken = accessToken; self.refreshToken = refreshToken; self.expiresAt = expiresAt
    }
    public init(keychainValue raw: Data) throws {
        var data = raw
        let prefix = Data("go-keyring-base64:".utf8)
        if raw.starts(with: prefix) {
            guard let decoded = Data(base64Encoded: raw.dropFirst(prefix.count)) else { throw AFPError.credential }
            data = decoded
        }
        guard data.count <= 65536, let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = root["token"] as? [String: Any] ?? (root["refresh_token"] != nil ? root : nil),
              let refresh = token["refresh_token"] as? String, !refresh.isEmpty else { throw AFPError.credential }
        let fractional = ISO8601DateFormatter(); fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let expiry = (token["expiry"] as? String).flatMap { fractional.date(from: $0) ?? ISO8601DateFormatter().date(from: $0) }
        self.init(accessToken: token["access_token"] as? String ?? "", refreshToken: refresh, expiresAt: expiry)
    }
}
public protocol AntigravityCredentialStore: Sendable {
    func load() async throws -> AntigravityCredential?
}
public struct AntigravityKeychainStore: AntigravityCredentialStore {
    public static let service = "gemini", account = "antigravity"
    public init() {}
    public func load() async throws -> AntigravityCredential? {
        guard let data = try await ClaudeSecurityCLI.shared.loadRaw(service: Self.service, account: Self.account) else { return nil }
        return try AntigravityCredential(keychainValue: data)
    }
}

/// Direct Google Cloud Code requests, like the Codex (WHAM) and Claude (OAuth usage) providers.
/// Only pinned Google hosts; redirects rejected; no disk cache.
public actor AntigravityOAuthClient {
    public static let tokenURL = URL(string: "https://oauth2.googleapis.com/token")!
    public static let quotaURLs = [URL(string: "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary")!,
                                   URL(string: "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary")!]
    public static let tierURL = URL(string: "https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist")!
    // The public build can always use a valid access token. Only refresh requires
    // a client configuration matching the existing grant.
    private let clientID: String?
    private let clientSecret: String?
    private let store: any AntigravityCredentialStore
    private let transport: any CodexHTTPTransport
    private let now: @Sendable () -> Date
    private let userAgent: String
    private var cached: (refreshToken: String, access: String, expiresAt: Date)?
    private var plan: String?
    private var retryAt: Date?
    private var pending: Task<(AntigravitySnapshot, String?), Error>?
    public init(store: any AntigravityCredentialStore = AntigravityKeychainStore(),
                transport: any CodexHTTPTransport = URLSessionCodexTransport(),
                now: @escaping @Sendable () -> Date = { Date() }, userAgent: String = AntigravityOAuthClient.defaultUserAgent(),
                clientID: String? = ProcessInfo.processInfo.environment["USAGEMENU_GOOGLE_CLIENT_ID"],
                clientSecret: String? = ProcessInfo.processInfo.environment["USAGEMENU_GOOGLE_CLIENT_SECRET"]) {
        self.clientID = clientID
        self.clientSecret = clientSecret
        self.store = store; self.transport = transport; self.now = now; self.userAgent = userAgent
    }
    public static func defaultUserAgent() -> String {
        let version = ["/Applications", FileManager.default.homeDirectoryForCurrentUser.path + "/Applications"].lazy
            .compactMap { Bundle(path: $0 + "/Antigravity.app")?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String }
            .first { $0.range(of: #"^[0-9]+(\.[0-9]+){0,3}$"#, options: .regularExpression) != nil } ?? "2.38.0"
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "amd64"
        #endif
        return "antigravity/hub/\(version) darwin/\(arch)"
    }
    public func fetch() async throws -> (AntigravitySnapshot, String?) {
        if let pending { return try await pending.value }
        let task = Task { try await performFetch() }; pending = task
        defer { pending = nil }
        return try await task.value
    }
    private func performFetch() async throws -> (AntigravitySnapshot, String?) {
        if let retryAt, retryAt > now() { throw AFPError.server(429) }
        guard let credential = try await store.load() else { throw AFPError.notConfigured }
        var refreshed = false
        var access: String
        if let cached, cached.refreshToken == credential.refreshToken, cached.expiresAt > now().addingTimeInterval(60) {
            access = cached.access
        } else if !credential.accessToken.isEmpty, let expiry = credential.expiresAt, expiry > now().addingTimeInterval(60) {
            access = credential.accessToken
        } else {
            access = try await refresh(credential); refreshed = true
        }
        let snapshot: AntigravitySnapshot
        do { snapshot = try await quota(access) }
        catch AFPError.credential where !refreshed {
            cached = nil
            access = try await refresh(credential)
            snapshot = try await quota(access)
        }
        // The plan is a label only: a failed tier read never fails the quota that was just read.
        if let found = try? await tier(access) { plan = found }
        return (snapshot, plan)
    }
    func refresh(_ credential: AntigravityCredential) async throws -> String {
        guard let clientID, !clientID.isEmpty, let clientSecret, !clientSecret.isEmpty else {
            throw AFPError.credential
        }
        var request = URLRequest(url: Self.tokenURL); request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var form = URLComponents()
        form.queryItems = [URLQueryItem(name: "grant_type", value: "refresh_token"),
                           URLQueryItem(name: "refresh_token", value: credential.refreshToken),
                           URLQueryItem(name: "client_id", value: clientID),
                           URLQueryItem(name: "client_secret", value: clientSecret)]
        // URLComponents leaves "+" literal in queries; form decoding would read it as a space.
        request.httpBody = Data((form.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
        let (data, response) = try await transport.perform(request)
        if response.statusCode == 400 || response.statusCode == 401 { throw AFPError.credential }
        guard response.statusCode == 200 else { throw AFPError.server(response.statusCode) }
        guard let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = result["access_token"] as? String, !token.isEmpty,
              let seconds = result["expires_in"] as? NSNumber, CFGetTypeID(seconds) != CFBooleanGetTypeID(),
              seconds.doubleValue.isFinite, seconds.doubleValue > 0 else { throw AFPError.malformed }
        cached = (credential.refreshToken, token, now().addingTimeInterval(min(seconds.doubleValue, 86400)))
        return token
    }
    private func request(_ url: URL, access: String) -> URLRequest {
        var request = URLRequest(url: url); request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        request.setValue("Bearer " + access, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }
    private func quota(_ access: String) async throws -> AntigravitySnapshot {
        var lastError: AFPError = .offline
        for url in Self.quotaURLs {
            do {
                let (data, response) = try await transport.perform(request(url, access: access))
                if response.statusCode == 429 {
                    let seconds = Double(response.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 300
                    retryAt = now().addingTimeInterval(max(60, min(seconds, 86400)))
                }
                return try AntigravityUsageParser.parse(data, status: response.statusCode)
            } catch let error as AFPError {
                // Only availability problems try the other host; identity answers are final.
                switch error {
                case .offline, .timeout, .server(404), .server(500...599): lastError = error
                default: throw error
                }
            }
        }
        throw lastError
    }
    private func tier(_ access: String) async throws -> String? {
        var request = request(Self.tierURL, access: access)
        request.httpBody = Data(#"{"metadata":{"ideName":"antigravity","pluginType":"GEMINI","ideVersion":"unknown"}}"#.utf8)
        let (data, response) = try await transport.perform(request)
        guard response.statusCode == 200 else { return nil }
        return AntigravityPlanParser.parse(data)
    }
}

public actor AntigravityUsageProvider: UsageProvider {
    public nonisolated let id = "antigravity-gemini"
    public nonisolated let displayName = "Gemini"
    public nonisolated let defaultWindowID = "gemini-weekly"
    public nonisolated let loginInstruction = "打开 Antigravity 并登录 Google 账号"
    public nonisolated let loginTitle = "打开 Antigravity"
    public nonisolated let retryLoginTitle = "打开 Antigravity"
    public nonisolated let loginStartMessage = "正在打开 Antigravity…"
    public nonisolated let authorizationPageTitle = "Antigravity"
    private let client: AntigravityOAuthClient
    public init(client: AntigravityOAuthClient = AntigravityOAuthClient()) { self.client = client }
    public nonisolated func failureMessage(_ error: AFPError) -> String {
        switch error {
        case .notConfigured: return "未找到 Antigravity 的 Google 登录，请先在 Antigravity 中登录"
        case .credential: return "Google 登录已失效，请在 Antigravity 中重新登录"
        case .keychain: return "Antigravity 凭证访问受限或钥匙串已锁定；后台已停止请求授权"
        case .forbidden: return "Google 拒绝访问（403），请确认账号订阅了 Google AI 套餐"
        case .server(429): return "Google 请求频率受限，稍后自动重试"
        case .malformed: return "Google 未返回可识别的 Gemini 额度"
        default: return error.localizedDescription
        }
    }
    public func fetchUsage() async throws -> PlatformUsage {
        do {
            let (snapshot, plan) = try await client.fetch()
            return PlatformUsage(subtitle: AntigravityPlanParser.subtitle(plan),  antigravity: snapshot)
        } catch AFPError.notConfigured {
            return PlatformUsage(subtitle: "未登录",  caliberNote: "在 Antigravity 中登录 Google 账号后查看用量", loginRequired: true)
        }
    }
    public func login() async throws {
        let opened = await MainActor.run { () -> Bool in
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.antigravity") else { return false }
            return NSWorkspace.shared.open(url)
        }
        guard opened else { throw AFPError.notConfigured }
        await ClaudeSecurityCLI.shared.reset(service: AntigravityKeychainStore.service, account: AntigravityKeychainStore.account)
    }
}
