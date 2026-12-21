import Foundation

public enum CompactTokens {
    public static func format(_ value: Decimal) -> String {
        let units: [(Decimal, String, Int)] = [(1, "", 0), (1_000, "k", 1), (1_000_000, "M", 2), (1_000_000_000, "B", 2)]
        var index = units.lastIndex(where: { value >= $0.0 }) ?? 0
        func rounded(_ index: Int) -> Decimal {
            var scaled = value / units[index].0, result = Decimal()
            NSDecimalRound(&result, &scaled, units[index].2, .plain)
            return result
        }
        if index > 0 && index < units.count - 1 && rounded(index) >= 1000 { index += 1 }
        if index > 0 {
            let formatter = NumberFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.minimumFractionDigits = 0; formatter.maximumFractionDigits = units[index].2
            formatter.usesGroupingSeparator = false
            return (formatter.string(from: NSDecimalNumber(decimal: rounded(index))) ?? "0") + units[index].1
        }
        return NSDecimalNumber(decimal: value).stringValue
    }
}

/// Codex card: official WHAM percentage bars when authenticated. The provider removed
/// the local session-token chain entirely: windows WHAM does not provide are not
/// rendered at all (no empty tracks, no local number rows), so this provider only
/// returns the WHAM snapshot or an honest unlogged/unreachable fallback.
public struct CodexUsageProvider: UsageProvider, Sendable {
    public let id = "codex"
    public let displayName = "Codex"
    public let defaultWindowID = "primary"
    public let loginInstruction = ""
    public func failureMessage(_ error: AFPError) -> String {
        switch error {
        case .credential, .notConfigured, .cliLoginRequired:
            return "Codex 登录已失效，请重新登录 Codex"
        case .forbidden:
            return "Codex 拒绝访问（403），请检查账号与网络"
        default:
            return error.localizedDescription
        }
    }
    private let wham: WhamClient
    private let tokenClient: CodexTokenClient
    private let credentialStore: any CodexCredentialStore
    private let clock: @Sendable () -> Date
    public init(wham: WhamClient? = nil,
                tokenClient: CodexTokenClient? = nil,
                credentialStore: (any CodexCredentialStore)? = nil,
                now: @escaping @Sendable () -> Date = { Date() }) {
        let resolvedStore = credentialStore ?? KeychainCodexCredentialStore()
        self.wham = wham ?? WhamClient(credentialStore: resolvedStore)
        self.tokenClient = tokenClient ?? CodexTokenClient()
        self.credentialStore = resolvedStore
        self.clock = now
    }
    public func login() async throws {
        try await CodexLoginCoordinator(tokenClient: tokenClient, credentialStore: credentialStore)
            .login(onEvent: { _ in })
    }
    public func login(onEvent: @escaping @Sendable (LoginEvent) -> Void) async throws {
        try await CodexLoginCoordinator(tokenClient: tokenClient, credentialStore: credentialStore)
            .login(onEvent: onEvent)
    }
    public func fetchUsage() async throws -> PlatformUsage {
        let now = clock()
        do {
            let snapshot = try await fetchOfficial(now: now)
            return PlatformUsage(subtitle: "ChatGPT · " + snapshot.planType,  wham: snapshot)
        } catch AFPError.notConfigured {
            // Missing login: guidance only; no window rows are rendered.
            return PlatformUsage(subtitle: "未登录", 
                                 caliberNote: "未登录，请登录查看官方用量", loginRequired: true)
        } catch let error as AFPError where error == .credential || error == .forbidden {
            // Permanent identity problem: surface the error so the login entry is offered.
            throw error
        } catch {
            // Logged in but unreachable / malformed: honest fallback, never a fake percent
            // and never local counts. The UI renders the single weekly empty track.
            return PlatformUsage(subtitle: "官方接口不可达", 
                                 caliberNote: "官方接口不可达，本周用量暂不可用", loginRequired: false)
        }
    }
    /// One coordinated refresh on 401, then a single retry. A repeated failure propagates.
    private func fetchOfficial(now: Date) async throws -> WhamSnapshot {
        do {
            return try await wham.fetch()
        } catch AFPError.credential {
            guard let credential = try await credentialStore.load(), !credential.refreshToken.isEmpty
            else { throw AFPError.notConfigured }
            let refreshed = try await tokenClient.refresh(credential: credential, now: now)
            try await credentialStore.save(refreshed)
            return try await wham.fetch()
        }
    }
}
