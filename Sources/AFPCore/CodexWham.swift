import Foundation

/// WHAM ordinary plan-usage window, already reduced by the server to a used percentage.
/// Contract pinned from openai/codex @ d4205609 (RateLimitWindowSnapshot): every field is an
/// integer; `reset_at` is a Unix epoch in SECONDS. The model carries no token totals, so a
/// percentage can never be reconstructed from local token counts.
public struct WhamWindow: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let usedPercent: Decimal
    public let windowSeconds: Int?
    public let resetAfterSeconds: Int?
    public let resetAt: Date?
    public init(id: String, title: String, usedPercent: Decimal, windowSeconds: Int?,
                resetAfterSeconds: Int?, resetAt: Date?) {
        self.id = id; self.title = title; self.usedPercent = usedPercent
        self.windowSeconds = windowSeconds; self.resetAfterSeconds = resetAfterSeconds; self.resetAt = resetAt
    }
    public var usedPercentText: String { "已用 " + Self.format(usedPercent) + "%" }
    public var remainingPercent: Decimal { max(0, 100 - usedPercent) }
    /// Same one-decimal rounding as the used figure, without a forced trailing ".0".
    public var remainingPercentText: String {
        var percent = remainingPercent
        var rounded = Decimal(); NSDecimalRound(&rounded, &percent, 1, .plain)
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.usesGroupingSeparator = false
        formatter.minimumFractionDigits = 0; formatter.maximumFractionDigits = 1
        return "剩余 " + (formatter.string(from: NSDecimalNumber(decimal: rounded)) ?? "—") + "%"
    }
    public var progress: Double { min(1, max(0, NSDecimalNumber(decimal: usedPercent).doubleValue / 100)) }
    public var band: QuotaBand { usedPercent < 50 ? .green : usedPercent <= 80 ? .yellow : .red }
    private static func format(_ value: Decimal) -> String {
        var percent = value
        var rounded = Decimal(); NSDecimalRound(&rounded, &percent, 1, .plain)
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.minimumFractionDigits = 1; formatter.maximumFractionDigits = 1
        return formatter.string(from: NSDecimalNumber(decimal: rounded)) ?? "—"
    }
    /// Absolute reset_at is authoritative; the countdown is only a fallback. Missing both is
    /// shown as unavailable — never a fabricated time.
    public func resetText(now: Date = Date(), calendar: Calendar = .current) -> String {
        if let resetAt {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "zh_CN"); formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            formatter.dateFormat = calendar.isDate(resetAt, inSameDayAs: now) ? "'今天' HH:mm" : "M月d日 HH:mm"
            return formatter.string(from: resetAt) + (resetAt <= now ? " 已到重置时间" : " 重置")
        }
        if let resetAfterSeconds {
            return DurationLabels.words(seconds: resetAfterSeconds) + " 后重置"
        }
        return "重置时间暂不可用"
    }
}

public struct WhamSnapshot: Equatable, Sendable {
    public let planType: String
    public let windows: [WhamWindow]
    public let limitReached: Bool
    public let syncedAt: Date
    public init(planType: String, windows: [WhamWindow], limitReached: Bool, syncedAt: Date) {
        self.planType = planType; self.windows = windows
        self.limitReached = limitReached; self.syncedAt = syncedAt
    }
}

/// Labels windows strictly from the server-provided duration:
/// only 604800s may be called a week; unknown durations are printed literally.
public enum DurationLabels {
    public static func title(seconds: Int) -> String {
        switch seconds {
        case 18_000: return "5 小时"
        case 86_400: return "今日"
        case 604_800: return "本周"
        default: return words(seconds: seconds)
        }
    }
    /// Compact Chinese duration: "6 天 18 小时", "45 分", "30 秒".
    public static func words(seconds value: Int) -> String {
        guard value > 0 else { return "0 秒" }
        let days = value / 86_400
        let hours = (value % 86_400) / 3_600
        let minutes = (value % 3_600) / 60
        let seconds = value % 60
        var parts: [String] = []
        if days > 0 { parts.append("\(days) 天") }
        if hours > 0 { parts.append("\(hours) 小时") }
        if minutes > 0 { parts.append("\(minutes) 分") }
        if seconds > 0 && days == 0 && hours == 0 { parts.append("\(seconds) 秒") }
        return parts.isEmpty ? "0 秒" : parts.joined(separator: " ")
    }
}

public enum WhamParser {
    private struct DTO: Decodable {
        let plan_type: String?
        let rate_limit: RateLimit?
        struct RateLimit: Decodable {
            let allowed: Bool?
            let limit_reached: Bool?
            let primary_window: Window?
            let secondary_window: Window?
        }
        struct Window: Decodable {
            let used_percent: Int?
            let limit_window_seconds: Int?
            let reset_after_seconds: Int?
            let reset_at: Int?
        }
    }
    private static let year2000: TimeInterval = 946_684_800
    private static func window(_ dto: DTO.Window, id: String) -> WhamWindow? {
        // used_percent is the one field a window cannot exist without. Out-of-range values:
        // negative is impossible (drop window), >100 is clamped to a full bar.
        guard let used = dto.used_percent, used >= 0 else { return nil }
        let percent = min(100, max(0, used))
        let duration = dto.limit_window_seconds.flatMap { $0 > 0 ? $0 : nil }
        let countdown = dto.reset_after_seconds.flatMap { $0 >= 0 ? $0 : nil }
        var resetAt: Date?
        if let seconds = dto.reset_at {
            let time = TimeInterval(seconds)
            if time >= year2000 && time <= TimeInterval(Int32.max) { resetAt = Date(timeIntervalSince1970: time) }
        }
        let title = duration.map(DurationLabels.title(seconds:)) ?? "限额窗口"
        return WhamWindow(id: id, title: title, usedPercent: Decimal(percent),
                          windowSeconds: duration, resetAfterSeconds: countdown, resetAt: resetAt)
    }
    public static func parse(_ data: Data, status: Int) throws -> WhamSnapshot {
        if status == 401 { throw AFPError.credential }
        if status == 403 { throw AFPError.forbidden }
        if status == 408 || status == 504 { throw AFPError.timeout }
        guard (200..<300).contains(status) else { throw AFPError.server(status) }
        guard let dto = try? JSONDecoder().decode(DTO.self, from: data) else { throw AFPError.malformed }
        let rateLimit = dto.rate_limit
        var windows: [WhamWindow] = []
        if let primary = rateLimit?.primary_window, let window = window(primary, id: "primary") {
            windows.append(window)
        }
        if let secondary = rateLimit?.secondary_window, let window = window(secondary, id: "secondary") {
            windows.append(window)
        }
        let limitReached = (rateLimit?.allowed).map { !$0 } ?? false
            || rateLimit?.limit_reached == true
        return WhamSnapshot(planType: dto.plan_type ?? "unknown", windows: windows,
                            limitReached: limitReached, syncedAt: Date())
    }
}

public protocol CodexHTTPTransport: Sendable {
    func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

private final class NoRedirectSession: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Ephemeral, redirect-rejected transport. Credentials exist only in memory.
public struct URLSessionCodexTransport: CodexHTTPTransport {
    public init() {}
    public func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        let session = URLSession(configuration: configuration, delegate: NoRedirectSession(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw AFPError.malformed }
            return (data, http)
        } catch let error as URLError {
            if error.code == .timedOut { throw AFPError.timeout }
            // Every other transport-level failure (host unreachable, TLS, connection refused)
            // is an availability problem, never a credential problem.
            throw AFPError.offline
        }
    }
}

/// Single fixed official host; no URL or redirect is ever followed with credentials.
public struct WhamClient: Sendable {
    public static let endpoint = URL(string: "https://chatgpt.com/backend-api/wham/usage")!
    private let transport: CodexHTTPTransport
    private let credentialStore: any CodexCredentialStore
    public init(transport: CodexHTTPTransport = URLSessionCodexTransport(),
                credentialStore: any CodexCredentialStore = KeychainCodexCredentialStore()) {
        self.transport = transport; self.credentialStore = credentialStore
    }
    public func fetch() async throws -> WhamSnapshot {
        guard let credential = try await credentialStore.load() else { throw AFPError.notConfigured }
        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "GET"
        request.setValue("Bearer \(credential.accessToken)", forHTTPHeaderField: "Authorization")
        if !credential.accountID.isEmpty {
            request.setValue(credential.accountID, forHTTPHeaderField: "ChatGPT-Account-Id")
        }
        request.setValue("UsageMenu/1.0 (macOS)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await transport.perform(request)
        return try WhamParser.parse(data, status: response.statusCode)
    }
}
