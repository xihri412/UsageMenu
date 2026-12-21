import Foundation
public enum LoginEvent: Sendable {
    case authorizationURL(URL)
    case waitingForURL
    case deviceCode(String)
}
public struct PlatformUsage {
    public let subtitle: String
    /// Present only for official Codex WHAM responses; nil means an honest fallback.
    public let wham: WhamSnapshot?
    public let claude: ClaudeSnapshot?
    public let antigravity: AntigravitySnapshot?
    /// Explicit caliber annotation for the fallback ("未登录…" / "官方接口不可达…").
    public let caliberNote: String?
    /// True when the fallback is caused by a missing login (the login entry must be offered).
    public let loginRequired: Bool
    public init(subtitle: String, 
                wham: WhamSnapshot? = nil, claude: ClaudeSnapshot? = nil, antigravity: AntigravitySnapshot? = nil, caliberNote: String? = nil, loginRequired: Bool = false) {
        self.subtitle = subtitle
        self.wham = wham; self.claude = claude; self.caliberNote = caliberNote; self.loginRequired = loginRequired
        self.antigravity = antigravity
    }
}
public protocol UsageProvider {
    var id: String { get }
    var displayName: String { get }
    var defaultWindowID: String { get }
    var loginInstruction: String { get }
    var supportsAuthentication: Bool { get }
    var loginTitle: String { get }
    var retryLoginTitle: String { get }
    var loginStartMessage: String { get }
    var authorizationPageTitle: String { get }
    func failureMessage(_ error: AFPError) -> String
    func fetchUsage() async throws -> PlatformUsage
    func login() async throws
    func login(onEvent: @escaping @Sendable (LoginEvent) -> Void) async throws
}
public extension UsageProvider {
    func failureMessage(_ error: AFPError) -> String { error.localizedDescription }
    var supportsAuthentication: Bool { true }
    var loginTitle: String { "登录 \(displayName)" }
    var retryLoginTitle: String { "重新登录 \(displayName)" }
    var loginStartMessage: String { "正在打开 \(displayName) 登录页…" }
    var authorizationPageTitle: String { "\(displayName) 登录页" }
    func login(onEvent: @escaping @Sendable (LoginEvent) -> Void) async throws { try await login() }
}
