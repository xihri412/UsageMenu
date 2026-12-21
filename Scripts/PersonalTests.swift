import AppKit
import SwiftUI
actor Fixture: UsageProvider {
    nonisolated let id: String, displayName: String
    nonisolated let defaultWindowID = "weekly", loginInstruction = ""
    var failure = false, shortOnly = false
    init(_ real: any UsageProvider) { id = real.id; displayName = real.displayName }
    func configure(_ fail: Bool, short: Bool = false) { failure = fail; shortOnly = short }
    func login() async throws {}
    func fetchUsage() async throws -> PlatformUsage {
        if failure { throw AFPError.offline }
        if id == "codex" {
            let raw = shortOnly ? #"{"rate_limit":{"primary_window":{"used_percent":8,"limit_window_seconds":18000}}}"# : #"{"plan_type":"plus","rate_limit":{"primary_window":{"used_percent":8,"limit_window_seconds":18000},"secondary_window":{"used_percent":35,"limit_window_seconds":604800}}}"#
            return PlatformUsage(subtitle:"ChatGPT · Plus",wham:try WhamParser.parse(Data(raw.utf8),status:200))
        }
        if id == "claude" {
            let raw = shortOnly ? #"{"five_hour":{"utilization":95}}"# : #"{"five_hour":{"utilization":95},"seven_day":{"utilization":62},"seven_day_opus":{"utilization":99}}"#
            return PlatformUsage(subtitle:"Claude · Pro",claude:try ClaudeUsageParser.parse(Data(raw.utf8),status:200))
        }
        let raw = shortOnly ? #"{"groups":[{"buckets":[{"id":"gemini-5h","remainingFraction":0.7}]}]}"# : #"{"groups":[{"buckets":[{"id":"gemini-5h","remainingFraction":0.7},{"id":"gemini-weekly","remainingFraction":0.859},{"id":"gemini-light-weekly","remainingFraction":0.9}]}]}"#
        return PlatformUsage(subtitle:"Google · AI Pro",antigravity:try AntigravityUsageParser.parse(Data(raw.utf8),status:200))
    }
}
@main struct Verify {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        let actual = UsageStore(automaticallyRefresh:false).platforms
        precondition(actual.map(\.id) == ["codex","claude","antigravity-gemini"])
        let mocks = actual.map { Fixture($0.provider) }
        let store = UsageStore(providers:mocks,automaticallyRefresh:false)
        let p = store.platforms
        let bar = MenuBarLabel(codex:p[0],claude:p[1],gemini:p[2])
        let expected = ["35%","62%","14.1%"]
        for mask in 0..<8 {
            for i in 0..<3 { await mocks[i].configure(mask & (1<<i) != 0) }
            await store.refresh()
            let result = bar.segments.map(\.value)
            precondition(result == (0..<3).map { mask & (1<<$0) == 0 ? expected[$0] : "–" }, "\(mask) \(result)")
        }
        for provider in mocks { await provider.configure(false,short:true) }
        await store.refresh()
        precondition(bar.segments.map(\.value) == ["–","–","–"])
        for provider in mocks { await provider.configure(false) }
        await store.refresh()
        precondition(bar.segments.map(\.value) == expected)
        precondition(p[1].headerSummary == "本周 已用 62.0% │ 5 小时 已用 95.0%")
        print("PASS default order, three parsers, 8 combinations, stale suppression, weekly-only, recovery")
        for state in p { state.expanded = false }
        for dark in [false,true] {
            let content = VStack(spacing:14) {
                bar
                Divider()
                ForEach(p) { PlatformRow(platform:$0) }
            }.padding(18).frame(width:390).background(Color(white:dark ? 0.19 : 0.9)).environment(\.colorScheme,dark ? .dark : .light)
            let renderer = ImageRenderer(content:content)
            renderer.scale=2
            let image = NSBitmapImageRep(cgImage:renderer.cgImage!)
            precondition(image.pixelsWide == 780)
            try image.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:"Artifacts/preview-\(dark).png"))
        }
        print("PASS three-card rendering light and dark")
    }
}
