import Foundation

public enum AFPError: Error, LocalizedError, Equatable {
    case cliNotInstalled, cliLoginRequired, cliFailed(Int32)
    case notConfigured, credential, forbidden, offline, timeout, server(Int), malformed, keychain(Int32), liveDisabled
    public var errorDescription: String? {
        switch self {
        case .cliNotInstalled: return "未找到登录工具"
        case .cliLoginRequired: return "登录已失效，请重新登录"
        case .cliFailed: return "登录工具调用失败"
        case .notConfigured: return "未配置凭证"
        case .credential: return "登录凭证无效，请重新登录"
        case .forbidden: return "权限不足：当前身份无权读取额度"
        case .offline: return "网络异常，将自动重试"
        case .timeout: return "请求超时，请稍后刷新"
        case .server(let status): return "服务暂不可用（HTTP \(status)）"
        case .malformed: return "响应格式异常或额度字段缺失"
        case .keychain(let code): return "钥匙串读取失败（\(code)）"
        case .liveDisabled: return "本构建仅允许模拟数据，真实联调尚未启用"
        }
    }
}

public enum QuotaBand: Equatable { case green, yellow, red, unknown }
public struct UsageParseFailure: Error, LocalizedError {
    public let reason: String
    public init(reason: String) { self.reason = reason }
    public var errorDescription: String? { "响应格式异常：" + reason }
}

public enum PostLoginFailureCopy {
    public enum Category: Equatable {
        case auth, server, malformed, network, invocation, syncing
    }

    public static func category(error: AFPError?) -> Category {
        guard let error else { return .syncing }
        switch error {
        case .cliLoginRequired, .credential, .forbidden: return .auth
        case .server: return .server
        case .malformed: return .malformed
        case .offline, .timeout: return .network
        case .cliFailed, .cliNotInstalled, .notConfigured, .keychain, .liveDisabled: return .invocation
        }
    }

    public static func headline(_ category: Category, retryLoginTitle: String = "重新验证") -> String {
        switch category {
        case .auth:
            return "登录已完成，但取数鉴权未通过，登录态可能已失效，请点\(retryLoginTitle)"
        case .server:
            return "登录已完成，服务端返回业务错误，取数失败"
        case .malformed:
            return "登录已完成，服务端返回数据格式异常，取数失败"
        case .network:
            return "登录已完成，网络异常或请求超时，取数失败"
        case .invocation:
            return "登录已完成，取数调用失败，请手动刷新或重新验证"
        case .syncing:
            return "正在重试同步"
        }
    }

    /// Full bounded-retry line. Auth failures are not promised a retry (the
    /// user must re-verify); every other class appends the retry cadence.
    public static func retryMessage(category: Category, retrySeconds: Int, retryLoginTitle: String = "重新验证") -> String {
        let seconds = max(1, retrySeconds)
        switch category {
        case .auth:
            return headline(category, retryLoginTitle: retryLoginTitle)
        case .syncing:
            return "正在重试同步，约 \(seconds) 秒后自动刷新（最长 10 分钟），也可手动刷新"
        default:
            return headline(category, retryLoginTitle: retryLoginTitle) + "，约 \(seconds) 秒后自动重试（最长 10 分钟），也可手动刷新"
        }
    }
}

import Combine
import AppKit

/// Injectable post-login retry cadence; production retries every 12s within a 10-minute
/// bounded window. Tests compress both values.
public struct PostLoginRetryPolicy: Sendable, Equatable {
    public let interval: UInt64
    public let totalWindow: TimeInterval
    public init(interval: UInt64, totalWindow: TimeInterval) {
        self.interval = interval; self.totalWindow = totalWindow
    }
    public static let production = PostLoginRetryPolicy(interval: 12_000_000_000, totalWindow: 600)
}

@MainActor public final class PlatformState: ObservableObject, Identifiable {
    public let provider: any UsageProvider
    public nonisolated let id: String
    @Published public private(set) var snapshot: PlatformUsage?
    @Published public private(set) var error: AFPError?
    @Published public private(set) var safeFailureReason: String?
    @Published public private(set) var recovering = false
    private var retryTask: Task<Void, Never>?
    private var retryGeneration = UUID()
    private var postLoginFailureCategory: PostLoginFailureCopy.Category?
    private let retryPolicy: PostLoginRetryPolicy
    @Published public private(set) var updatedAt: Date?
    @Published public private(set) var refreshing = false
    @Published public private(set) var loggingIn = false
    @Published public private(set) var loginMessage: String?
    @Published public private(set) var authorizationURL: URL?
    @Published public private(set) var deviceCode: String?
    @Published public private(set) var deviceCodeCopied = false
    @Published public private(set) var loginFailed = false
    @Published public private(set) var waitingForURL = false
    @Published public private(set) var retryQueued = false
    private var openedURLs = Set<URL>()
    private var loginSession = UUID()
    private let openAuthorization: (URL, @escaping (Bool) -> Void) -> Void
    private var browserRequest = UUID()
    @Published public var expanded: Bool { didSet { defaults?.set(expanded, forKey: expansionKey) } }
    private let defaults: UserDefaults?
    private var expansionKey: String { "usage.expanded.\(id)" }
    public init(provider: any UsageProvider, defaults: UserDefaults? = .standard, initiallyExpanded: Bool = true, openAuthorization: ((URL) -> Bool)? = nil,
                browserOpen: ((URL, @escaping (Bool) -> Void) -> Void)? = nil,
                retryPolicy: PostLoginRetryPolicy = .production) {
        self.retryPolicy = retryPolicy
        if let openAuthorization { self.openAuthorization = { url, complete in complete(openAuthorization(url)) } }
        else { self.openAuthorization = browserOpen ?? { AuthorizationBrowser.open($0, completion: $1) } }
        self.provider = provider; self.defaults = defaults; self.id = provider.id
        expanded = defaults?.object(forKey: "usage.expanded.\(provider.id)") as? Bool ?? initiallyExpanded
    }
    public var primaryWhamWindow: WhamWindow? { snapshot?.wham?.windows.first }
    public var primaryClaudeWindow: WhamWindow? { snapshot?.claude?.weekly ?? snapshot?.claude?.windows.first }
    public var primaryAntigravityWindow: WhamWindow? { snapshot?.antigravity?.weekly ?? snapshot?.antigravity?.fiveHour ?? snapshot?.antigravity?.windows.first }
    public var summary: String {
        if provider.id == "antigravity-gemini" {
            guard error == nil, let window = primaryAntigravityWindow else { return "暂不可用" }
            return window.title + " " + window.usedPercentText
        }
        if provider.id == "claude" {
            if error != nil { return "暂不可用" }
            if let window = primaryClaudeWindow { return (window.id == "seven_day" ? "本周 " : "") + window.usedPercentText }
        }
        if let wham = snapshot?.wham {
            return wham.windows.first?.usedPercentText ?? "暂不可用"
        }
        // with the local token chain removed, the WHAM-less Codex
        // fallback carries fixed honest copy — never local counts or a percent.
        if snapshot?.loginRequired == true { return "未登录 · 登录查看" }
        if snapshot?.caliberNote != nil { return "暂不可用" }
        if !provider.supportsAuthentication { return "—" }
        return refreshing ? "正在刷新…" : "暂不可用"
    }
    /// Account-wide weekly window followed by the short window, when supplied.
    /// These presentation segments do not change the menu-bar selection.
    public var headerUsageSegments: [(text: String, band: QuotaBand)] {
        guard error == nil else { return [] }
        if let antigravity = snapshot?.antigravity {
            let selected = antigravity.headerWindows
            return (selected.isEmpty ? Array(antigravity.windows.prefix(1)) : selected).map {
                ($0.title + " " + $0.usedPercentText, $0.band)
            }
        }
        if let claude = snapshot?.claude {
            return ["seven_day", "five_hour"].compactMap { id in
                guard let window = claude.windows.first(where: { $0.id == id }), window.usedPercent.isFinite else { return nil }
                return ((id == "seven_day" ? "本周 " : "5 小时 ") + window.usedPercentText, window.band)
            }
        }
        if let wham = snapshot?.wham {
            return [604800, 18000].compactMap { seconds in
                guard let window = wham.windows.first(where: { $0.windowSeconds == seconds }), window.usedPercent.isFinite else { return nil }
                return ((seconds == 604800 ? "本周 " : "5 小时 ") + window.usedPercentText, window.band)
            }
        }
        return []
    }
    public var headerSummary: String {
        if error != nil { return "暂不可用" }
        let segments = headerUsageSegments
        if !segments.isEmpty { return segments.map(\.text).joined(separator: " │ ") }
        return summary
    }
    public func clearAccountSnapshot() {
        guard !refreshing, !loggingIn else { return }
        snapshot = nil; error = nil; updatedAt = nil; loginMessage = nil
    }
    public func refresh() async {
        guard !refreshing, !loggingIn else { return }
        refreshing = true
        defer { refreshing = false }
        do {
            snapshot = try await provider.fetchUsage(); error = nil; updatedAt = Date()
            safeFailureReason = nil; loginMessage = nil
            cancelRetry()
        } catch { recordFailure(error) }
    }
    private func recordFailure(_ failure: Error) {
        error = failure as? AFPError ?? .malformed
        safeFailureReason = (failure as? UsageParseFailure)?.reason
    }
    private func cancelRetry() {
        retryGeneration = UUID()
        retryTask?.cancel(); retryTask = nil
        postLoginFailureCategory = nil
        if recovering { recovering = false }
    }
    /// Long bounded retry after the immediate post-login fetch failed: every `interval`,
    /// within `totalWindow` (default 12s / 10 minutes). Stops on success; manual refreshes
    /// share `refresh()`'s guard and never run concurrently. A new login bumps the
    /// generation (see `login()`), cancelling an in-flight retry.
    /// `category` carries the real fetch-failure class; the bounded
    /// retry keeps running but its message never hides behind "syncing" copy.
    private func startPostLoginRetry(category: PostLoginFailureCopy.Category) {
        cancelRetry()
        postLoginFailureCategory = category
        let generation = UUID(); retryGeneration = generation
        recovering = true
        let deadline = Date().addingTimeInterval(retryPolicy.totalWindow)
        let interval = retryPolicy.interval
        let seconds = max(1, Int(interval / 1_000_000_000))
        retryTask = Task { [weak self] in
            guard let self else { return }
            while self.retryGeneration == generation {
                let current = self.postLoginFailureCategory ?? category
                self.loginMessage = PostLoginFailureCopy.retryMessage(category: current, retrySeconds: seconds,
                                                                      retryLoginTitle: self.provider.retryLoginTitle)
                do { try await Task.sleep(nanoseconds: interval) } catch { return }
                guard !Task.isCancelled, self.retryGeneration == generation else { return }
                await self.refresh()
                guard self.retryGeneration == generation, self.error != nil else { return }
                guard Date() < deadline else {
                    self.recovering = false; self.retryTask = nil
                    self.loginMessage = nil; self.loginFailed = true
                    return
                }
            }
        }
    }
    public func receiveLoginEvent(_ event: LoginEvent) {
        guard loggingIn else { return }
        switch event {
        case .authorizationURL(let url):
            // One automatic browser open per login, even if CLI emits different URLs.
            guard openedURLs.isEmpty else { return }
            openedURLs.insert(url)
            authorizationURL = url; waitingForURL = false
            openBrowser(url)
        case .deviceCode(let code):
            guard deviceCode != code else { return }
            deviceCode = code; deviceCodeCopied = false
        case .waitingForURL:
            guard authorizationURL == nil else { return }
            waitingForURL = true
            loginMessage = "15 秒内未收到认证链接，仍在等待；可预约本次结束后重试（最长 5 分钟）"
        }
    }
    @discardableResult public func copyDeviceCode(to pasteboard: NSPasteboard = .general) -> Bool {
        guard loggingIn, let deviceCode else { return false }
        pasteboard.clearContents()
        deviceCodeCopied = pasteboard.setString(deviceCode, forType: .string)
        return deviceCodeCopied
    }
    public func reopenAuthorization() {
        guard let authorizationURL else { return }
        openBrowser(authorizationURL)
    }
    private func openBrowser(_ url: URL) {
        let session = loginSession
        let request = UUID(); browserRequest = request
        loginMessage = "正在打开浏览器…"
        openAuthorization(url) { [weak self] success in
            guard let self, self.loggingIn, self.loginSession == session,
                  self.browserRequest == request, self.authorizationURL == url else { return }
            self.loginMessage = success
                ? "浏览器已打开，完成登录后自动继续…"
                : "浏览器未能打开，请点击下方认证链接"
        }
    }
    public func queueLoginRetry() {
        guard loggingIn, waitingForURL else { return }
        retryQueued = true
        loginMessage = "已预约重试；当前登录仍在等待回调，结束后重试"
    }
    public func login() async {
        guard provider.supportsAuthentication, !loggingIn, !refreshing else { return }
        cancelRetry()
        loggingIn = true; loginFailed = false; deviceCode = nil; deviceCodeCopied = false
        let session = UUID(); loginSession = session
        authorizationURL = nil; openedURLs.removeAll(); waitingForURL = false; retryQueued = false
        loginMessage = provider.loginStartMessage
        do {
            try await provider.login(onEvent: { [weak self] event in
                Task { @MainActor in
                    guard let self, self.loginSession == session else { return }
                    self.receiveLoginEvent(event)
                }
            })
            // Opening the desktop app does not establish a completed Google login.
            if provider.id == "antigravity-gemini" {
                loggingIn = false
                await refresh()
                if error != nil { loginMessage = "请在 Antigravity 中确认登录，完成后点击刷新" }
                return
            }
            // Drain already-enqueued main-actor URL events before ending the login phase.
            await Task.yield()
            loggingIn = false; deviceCode = nil; deviceCodeCopied = false; openedURLs.removeAll(); authorizationURL = nil; waitingForURL = false; retryQueued = false
            refreshing = true
            defer { refreshing = false }
            loginMessage = "登录成功，正在获取用量…"
            do {
                snapshot = try await provider.fetchUsage(); error = nil; updatedAt = Date()
                safeFailureReason = nil; loginMessage = nil
                return
            } catch {
                recordFailure(error)
                let afp = error as? AFPError ?? .malformed
                startPostLoginRetry(category: PostLoginFailureCopy.category(error: afp))
            }
        } catch {
            loggingIn = false; deviceCode = nil; deviceCodeCopied = false; openedURLs.removeAll(); authorizationURL = nil; waitingForURL = false
            let reason = error as? AFPError
            loginFailed = true
            recordFailure(error)
            if provider.id == "antigravity-gemini" {
                loginMessage = "无法打开 Antigravity，请确认已安装并手动打开"
                return
            }
            loginMessage = reason == .timeout
                ? "登录超时（300 秒），设备码已失效，请点重新验证"
                : "登录未完成，请点重新验证"
            if retryQueued { retryQueued = false; await login() }
        }
    }
}
