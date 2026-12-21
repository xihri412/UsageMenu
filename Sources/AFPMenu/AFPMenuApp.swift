import SwiftUI
import AppKit
import ServiceManagement
#if canImport(AFPCore)
import AFPCore
#endif

@MainActor final class UsageStore: ObservableObject {
    let platforms: [PlatformState]
    @Published var refreshing = false
    @Published var loginStatus = SMAppService.mainApp.status
    @Published var loginError: String?
    private var timer: Timer?
    init(providers: [any UsageProvider] = [CodexUsageProvider(), ClaudeUsageProvider(), AntigravityUsageProvider()], automaticallyRefresh: Bool = true) {
        platforms = providers.enumerated().map {
            PlatformState(provider: $0.element, defaults: automaticallyRefresh ? .standard : nil, initiallyExpanded: $0.offset == 0)
        }
        if automaticallyRefresh {
            timer = Timer.scheduledTimer(withTimeInterval: 720, repeats: true) { [weak self] _ in
                Task { @MainActor in await self?.refresh() }
            }
            Task { await refresh() }
        }
    }
    func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        await withTaskGroup(of: Void.self) { group in
            for platform in platforms { group.addTask { await platform.refresh() } }
        }
        refreshing = false
    }
    func opened() { Task { await refresh() }; loginStatus = SMAppService.mainApp.status }
    func setLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginError = nil
        } catch { loginError = "登录项设置失败：\(error.localizedDescription)" }
        loginStatus = SMAppService.mainApp.status
    }
    var loginDescription: String {
        switch loginStatus {
        case .enabled: return "已启用"
        case .requiresApproval: return "等待系统设置批准"
        case .notFound: return "未找到应用，请安装到 Applications"
        case .notRegistered: return "未启用"
        @unknown default: return "未知状态"
        }
    }
}

/// Observe the actual containing window, so reopening an existing MenuBarExtra window also refreshes.
struct WindowObserver: NSViewRepresentable {
    let opened: () -> Void
    func makeNSView(context: Context) -> Probe { Probe(opened: opened) }
    func updateNSView(_ view: Probe, context: Context) { view.opened = opened }
    final class Probe: NSView {
        var opened: () -> Void
        private var observations: [NSObjectProtocol] = []
        init(opened: @escaping () -> Void) { self.opened = opened; super.init(frame: .zero) }
        required init?(coder: NSCoder) { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observations.forEach(NotificationCenter.default.removeObserver); observations.removeAll()
            guard let window else { return }
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didDeminiaturizeNotification] {
                observations.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in self?.opened() })
            }
            if window.isVisible { DispatchQueue.main.async { [weak self] in self?.opened() } }
        }
        deinit { observations.forEach(NotificationCenter.default.removeObserver) }
    }
}
// The translucent panel needs stronger contrast for small text than for dots and bars.
private extension QuotaBand {
    var indicator: Color {
        switch self {
        case .green: return .green
        case .yellow: return .yellow
        case .red: return .red
        case .unknown: return .secondary
        }
    }

    func panelText(in scheme: ColorScheme) -> Color {
        let dark = scheme == .dark
        switch self {
        case .green:
            return dark
                ? Color(.sRGB, red: 130 / 255, green: 232 / 255, blue: 188 / 255)
                : Color(.sRGB, red: 0, green: 122 / 255, blue: 51 / 255)
        case .yellow:
            return dark
                ? Color(.sRGB, red: 1, green: 211 / 255, blue: 107 / 255)
                : Color(.sRGB, red: 90 / 255, green: 60 / 255, blue: 0)
        case .red:
            return dark
                ? Color(.sRGB, red: 1, green: 153 / 255, blue: 149 / 255)
                : Color(.sRGB, red: 133 / 255, green: 15 / 255, blue: 32 / 255)
        case .unknown:
            return .secondary
        }
    }
}

struct WhamQuotaRow: View {
    var providerID = "codex"
    let title: String
    let window: WhamWindow
    @Environment(\.colorScheme) private var scheme
    private var tint: Color { window.band.indicator }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(window.usedPercentText)
                    .font(.system(size: 18, weight: .semibold, design: .rounded))
                    .foregroundStyle(window.band.panelText(in: scheme)).monospacedDigit()
            }
            GeometryReader { geometry in
                ZBuffer(tint: tint, width: geometry.size.width * window.progress)
            }.frame(height: 6)
                .accessibilityElement()
                .accessibilityLabel("\(title)已用额度")
                .accessibilityValue(window.usedPercentText)
            HStack {
                Text(window.remainingPercentText)
                Spacer()
                Text(window.resetText())
            }.font(.system(size: 11)).foregroundStyle(.secondary)
        }.padding(10).background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
            .accessibilityIdentifier(providerID + "-wham-" + window.id)
    }
    private struct ZBuffer: View {
        let tint: Color
        let width: CGFloat
        var body: some View {
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule().fill(tint).frame(width: max(0, width))
            }
        }
    }
}
/// logged-in fallback: the official WHAM endpoint is unreachable. Only
/// the weekly window renders, as an honest empty track with no numeric detail.
/// The fill is never derived from anything local — no percentage is fabricated,
/// and the 5-hour/daily/monthly local windows no longer exist anywhere in the UI.
struct CodexWeeklyUnavailableRow: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("本周").font(.system(size: 13, weight: .semibold))
                Spacer()
                Text("暂不可用").font(.system(size: 12, weight: .regular)).foregroundStyle(.secondary)
            }
            Capsule().fill(Color.primary.opacity(0.08)).frame(height: 6)
                .accessibilityElement()
                .accessibilityIdentifier("codex-weekly-unavailable-track")
                // SwiftUI exposes no accessibilityValue on a bare shape, so the
                // honest state rides in the label; the value modifier is kept for
                // clients that do read it.
                .accessibilityLabel("本周额度轨道，暂不可用")
                .accessibilityValue("暂不可用")
        }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("codex-weekly-unavailable")
    }
}
struct PlatformRow: View {
    @ObservedObject var platform: PlatformState
    @Environment(\.colorScheme) private var scheme
    private var primaryBand: QuotaBand {
        let primary = platform.primaryAntigravityWindow ?? platform.primaryClaudeWindow ?? platform.primaryWhamWindow
        return primary?.band ?? .unknown
    }
    var tint: Color { platform.error == nil ? primaryBand.indicator : .orange }
    private func authenticationButton(_ title: String) -> some View {
        Button(title) { Task { await platform.login() } }
            .font(.system(size: 11))
            .disabled(platform.loggingIn || platform.refreshing)
            .accessibilityIdentifier("\(platform.id)-authentication")
    }
    private var headerUsageText: Text {
        let segments = platform.headerUsageSegments
        guard !segments.isEmpty else {
            return Text(platform.headerSummary).foregroundColor(platform.error == nil ? primaryBand.panelText(in: scheme) : .orange)
        }
        return segments.enumerated().reduce(Text("")) { result, entry in
            let color = entry.element.band.panelText(in: scheme)
            return result + Text(entry.offset == 0 ? "" : " │ ").foregroundColor(.secondary)
                + Text(entry.element.text).foregroundColor(color)
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { platform.expanded.toggle() } label: {
                HStack(spacing: 8) {
                    if platform.provider.supportsAuthentication {
                        Circle().fill(tint).frame(width: 8, height: 8)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(platform.provider.displayName)
                                .font(.system(size: 15, weight: .semibold))
                                .lineLimit(1)
                            Spacer(minLength: 2)
                            Image(systemName: platform.expanded ? "chevron.down" : "chevron.right")
                                .font(.caption)
                        }
                        HStack(spacing: 6) {
                            if let subtitle = platform.snapshot?.subtitle {
                                Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.tail).layoutPriority(-1)
                            }
                            Spacer(minLength: 0)
                            headerUsageText.font(.system(size: 12, weight: .medium))
                                .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                        }
                    }
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("\(platform.provider.displayName)，\(platform.expanded ? "收起" : "展开")").accessibilityValue(platform.headerSummary)
            // Collapsed card must still offer the login entry when the fallback is caused
            // by a missing login; the expanded section shows the same control below.
            if !platform.expanded, platform.snapshot?.loginRequired == true {
                authenticationButton(platform.provider.loginTitle).buttonStyle(.plain)
            }
            // While the bounded auto-retry is running, surface only the sync message; the
            // failure state and re-verify entry appear when the window is exhausted.
            if let error = platform.error, !platform.recovering {
                Label(platform.safeFailureReason.map { "响应格式异常：" + $0 } ?? platform.provider.failureMessage(error), systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
                if platform.provider.supportsAuthentication {
                    authenticationButton(platform.loginFailed
                                         ? platform.provider.retryLoginTitle : platform.provider.loginTitle)
                }
            }
            if let message = platform.loginMessage {
                Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if let code = platform.deviceCode {
                VStack(alignment: .leading, spacing: 8) {
                    Text(code).font(.system(size: 28, weight: .bold, design: .monospaced))
                        .textSelection(.enabled).accessibilityIdentifier("device-code")
                    Button(platform.deviceCodeCopied ? "已复制设备码" : "复制设备码") { platform.copyDeviceCode() }
                        .font(.caption).accessibilityIdentifier("copy-device-code")
                    Text("在打开的页面输入设备码并完成授权，看板将自动继续")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if platform.authorizationURL != nil {
                Button("若浏览器未打开，请点此打开\(platform.provider.authorizationPageTitle)") { platform.reopenAuthorization() }
                    .font(.caption).accessibilityIdentifier("authorization-fallback")
            }
            if platform.waitingForURL {
                Button(platform.retryQueued ? "已预约重试" : "重试（本次登录结束后）") { platform.queueLoginRetry() }
                    .font(.caption).disabled(platform.retryQueued)
            }
            if platform.expanded {
                if platform.error != nil && platform.snapshot != nil {
                    Text("以下为上次成功数据，已过期").font(.caption).foregroundStyle(.orange)
                }
                if let note = platform.snapshot?.caliberNote {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
                if let wham = platform.snapshot?.wham {
                    ForEach(wham.windows) { window in
                        WhamQuotaRow(title: window.title, window: window)
                    }
                }
                if let claude = platform.snapshot?.claude {
                    ForEach(claude.windows) { window in
                        WhamQuotaRow(providerID: "claude", title: window.title, window: window)
                            .opacity(platform.error == nil ? 1 : 0.5)
                    }
                }
                if let antigravity = platform.snapshot?.antigravity {
                    ForEach(antigravity.windows) { window in
                        WhamQuotaRow(providerID: "antigravity", title: window.title, window: window)
                            .opacity(platform.error == nil ? 1 : 0.5)
                    }
                    ForEach(Array(antigravity.unavailableTitles.enumerated()), id: \.offset) { _, title in
                        Text(title + " · 额度暂不可用").font(.caption).foregroundStyle(.secondary)
                    }
                    Text("复用 Antigravity 的 Google 登录，直连 Google 官方接口")
                        .font(.caption).foregroundStyle(.secondary)
                }
                // only official WHAM windows appear. When WHAM is missing,
                // the logged-in fallback renders the single weekly unavailable track;
                // the missing-login state shows the caliber note + login entry only.
                if platform.id == "codex", let snapshot = platform.snapshot, snapshot.wham == nil,
                   snapshot.caliberNote != nil, !snapshot.loginRequired {
                    CodexWeeklyUnavailableRow()
                }
                if platform.snapshot == nil {
                    Text(platform.refreshing ? "正在刷新…" : "暂无额度数据").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 40)
                }
                if let date = platform.updatedAt {
                    Text("更新于 \(date.formatted(date: .omitted, time: .standard))").font(.system(size: 11)).foregroundStyle(.secondary)
                }
                if platform.error == nil && platform.provider.supportsAuthentication {
                    // Codex transient fallback (logged in, endpoint unreachable) hides the
                    // login entry; missing-login keep it.
                    let codexFallback = platform.id == "codex" && platform.snapshot?.wham == nil
                        && platform.snapshot?.caliberNote != nil
                    if !codexFallback || platform.snapshot?.loginRequired == true {
                        authenticationButton(platform.snapshot?.loginRequired == true
                                             ? platform.provider.loginTitle
                                             : platform.provider.retryLoginTitle)
                            .buttonStyle(.plain).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}
private struct PanelHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
struct QuotaPanel: View {
    @ObservedObject var store: UsageStore
    var observesWindow = true
    @State private var contentHeight: CGFloat = 760
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(store.platforms) { platform in PlatformRow(platform: platform) }
                HStack {
                    Text("每 12 分钟自动刷新").font(.system(size: 11)).foregroundStyle(.secondary)
                    Spacer()
                    Button { Task { await store.refresh() } } label: { Label("刷新", systemImage: "arrow.clockwise") }
                        .disabled(store.refreshing)
                }
                Divider()
                Toggle("登录时启动", isOn: Binding(get: { store.loginStatus == .enabled || store.loginStatus == .requiresApproval }, set: store.setLogin))
                    .toggleStyle(.switch).controlSize(.small)
                Text(store.loginDescription).font(.system(size: 11)).foregroundStyle(.secondary)
                if let error = store.loginError { Text(error).font(.caption).foregroundStyle(.orange) }
                if store.loginStatus == .requiresApproval { Button("打开登录项设置") { SMAppService.openSystemSettingsLoginItems() } }
                HStack { Spacer(); Button("退出") { NSApplication.shared.terminate(nil) }.keyboardShortcut("q") }
            }.padding(18)
                .background(GeometryReader { proxy in Color.clear.preference(key: PanelHeightKey.self, value: proxy.size.height) })
        }.frame(width: 390, height: min(contentHeight, (NSScreen.main?.visibleFrame.height ?? 900) - 60)).background(.regularMaterial)
            .onPreferenceChange(PanelHeightKey.self) { if $0 > 0 { contentHeight = $0 } }
            .background(WindowObserver { if observesWindow { store.opened() } })
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
                if observesWindow { store.opened() }
            }
    }
}


struct MenuBarLabel: View {
    @ObservedObject var codex: PlatformState
    @ObservedObject var claude: PlatformState
    @ObservedObject var gemini: PlatformState

    static let unavailableMark = "–"
    static let separator = " │ "
    private static func isFinite(_ value: Decimal) -> Bool { value.isFinite }

    /// 与弹窗同源的一位小数 plain(half-up)（NSDecimalRound scale 1，非 banker's
    /// rounding），再**去掉多余尾零**：45.6→"45.6"、40.0→"40"、0.0→"0"、
    /// 8.25→"8.3"、8.3→"8.3"、0.1→"0.1"、0.05→"0.1"、-0.1→"-0.1"
    /// （小于 1 的值必须保留整数位 "0"，不得出现 ".1"）。**禁止整数取整**。
    /// 101/120 等超额值如实显示，不做 100 上钳。
    ///
    /// r3 安全承诺原样迁移：**不经 NSDecimalNumber 的任何固定宽度整型转换**——
    /// ≥2^63 的合法 Decimal 会被该转换截成 0/垃圾值，菜单会伪造 "0%"。数字串由
    /// base-65536 尾数反复"除 10 取余"直接展开，任意大小 Decimal 都按真实值呈现。
    static func percentText(_ percent: Decimal) -> String {
        // r3 三道守卫之二：任何取负、舍入或递归之前先做有限性自保——NaN 的
        // _isNegative==1 且 -NaN 仍是 NaN，不先拦截会让尾数展开无从收敛而无限
        // 自递归（栈溢出 SIGSEGV，r3 已在默认/-O 双档复现）。非有限输入直接返回
        // 不可用标记（U+2013），不做任何数值上钳、不伪造百分比。
        guard isFinite(percent) else { return unavailableMark }
        var rounded = Decimal()
        var source = percent
        NSDecimalRound(&rounded, &source, 1, .plain)
        return scaledDecimalText(rounded)
    }

    /// 展开 scale-1 舍入后的 Decimal（exponent ≥ -1）为去尾零十进制文本。对
    /// base-65536 尾数反复"除 10 取余"，再按 exponent 补零/插小数点，不经
    /// Int64/Int，任意长度尾数都不会溢出（r3 integerDecimalText 迁移）。
    private static func scaledDecimalText(_ value: Decimal) -> String {
        // r3 三道守卫之三：即使未来其他调用方绕过 resolve/percentText 直接传入
        // NaN，也在任何取负与自递归之前返回。对任意合法有限 Decimal，递归深度
        // 恒 ≤1——有限值取负一次后 _isNegative 必为 0，不会再次进入递归分支。
        guard isFinite(value) else { return unavailableMark }
        if value._isNegative != 0 { return "-" + scaledDecimalText(-value) }
        var parts = [value._mantissa.0, value._mantissa.1, value._mantissa.2, value._mantissa.3,
                     value._mantissa.4, value._mantissa.5, value._mantissa.6, value._mantissa.7]
        if parts.allSatisfy({ $0 == 0 }) { return "0" }
        var digits: [UInt8] = []
        while true {
            var carry: UInt32 = 0
            var stillNonZero = false
            for index in stride(from: 7, through: 0, by: -1) {
                let current = (carry << 16) | UInt32(parts[index])
                parts[index] = UInt16(current / 10)
                carry = current % 10
                if parts[index] != 0 { stillNonZero = true }
            }
            digits.append(UInt8(carry) + UInt8(ascii: "0"))
            if !stillNonZero { break }
        }
        var core = String(decoding: digits.reversed(), as: UTF8.self)
        if value._exponent >= 0 {
            // 整数尺度：尾数后按 exponent 补零。
            return core + String(repeating: "0", count: max(0, Int(value._exponent)))
        }
        // scale-1 舍入后 exponent 只会是 -1（一位小数）；通用实现允许更深位数：
        // 在对应位置插入小数点，小数位不足前补零，随后去掉尾零与小数点。
        let fractionDigits = -Int(value._exponent)
        if core.count < fractionDigits {
            core = String(repeating: "0", count: fractionDigits - core.count) + core
        }
        let split = core.index(core.endIndex, offsetBy: -fractionDigits)
        let integerText = String(core[core.startIndex..<split])
        // 小于 1 的值（0.1→尾数 core "1"、fractionDigits 1）整数部分为空，必须
        // 显式补一个整数位 "0"：0.1→"0.1"、0.05 经一位小数舍入为 0.1；负数在
        // 自递归层已剥符号，这里产出 "0.1" 后由上层拼成 "-0.1"。
        var text = (integerText.isEmpty ? "0" : integerText) + "." + String(core[split...])
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }


    struct Segment {
        let value: String
        let color: Color
        init(_ stateError: AFPError?, _ week: WhamWindow?) {
            guard stateError == nil, let week, week.usedPercent.isFinite else {
                value = MenuBarLabel.unavailableMark
                color = .secondary
                return
            }
            value = MenuBarLabel.percentText(week.usedPercent) + "%"
            color = week.band.indicator
        }
    }
    var segments: [Segment] {
        [Segment(codex.error, codex.snapshot?.wham?.windows.first { $0.windowSeconds == 604800 }),
         Segment(claude.error, claude.snapshot?.claude?.weekly),
         Segment(gemini.error, gemini.snapshot?.antigravity?.weekly)]
    }
    var body: some View {
        let items = segments
        let label = items.enumerated().reduce(Text("已用 ")) { result, entry in
            result + Text(verbatim: entry.offset == 0 ? "" : Self.separator).foregroundColor(.secondary.opacity(0.7))
                   + Text(verbatim: entry.element.value).foregroundColor(entry.element.color)
        }
        label.font(.system(size: 12, weight: .regular).monospacedDigit())
            .accessibilityLabel("Codex 周用量、Claude 周用量、Gemini 周用量")
            .accessibilityValue(items.map { $0.value }.joined(separator: Self.separator))
            .help("已用额度：Codex 本周 │ Claude 本周 │ Gemini 本周")
    }
}

#if !UI_TESTS
@main
#endif
struct PersonalMenuApp: App {
    @StateObject private var store: UsageStore
    init() {
        do { try StartupEnvironment.repair() }
        catch { fputs("无法准备可写临时目录，应用未启动。\\n", stderr); exit(1) }
        _store = StateObject(wrappedValue: UsageStore())
    }
    var body: some Scene {
        MenuBarExtra {
            QuotaPanel(store: store)
        } label: {
            MenuBarLabel(codex: store.platforms[0], claude: store.platforms[1], gemini: store.platforms[2])
        }.menuBarExtraStyle(.window)
    }
}
