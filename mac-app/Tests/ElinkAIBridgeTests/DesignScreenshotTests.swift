import AppKit
import SwiftUI
import XCTest
@testable import ElinkAIBridge

/// 用固定的合成数据给每个页面截图，供改版前后对比。只在设置 ELINK_DESIGN_SHOT 时运行。
final class DesignScreenshotTests: XCTestCase {
    @MainActor
    func testDesignScreenshotsWhenRequested() throws {
        guard let path = ProcessInfo.processInfo.environment["ELINK_DESIGN_SHOT"], !path.isEmpty else {
            throw XCTSkip("需要设置 ELINK_DESIGN_SHOT")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let keys = [AppLanguage.defaultsKey, AppTheme.Appearance.defaultsKey]
        let saved = keys.map { UserDefaults.standard.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) { UserDefaults.standard.set(value, forKey: key) } }

        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let runtime = makeWindowRuntime(defaults: defaults)
        let english = ProcessInfo.processInfo.environment["ELINK_DESIGN_LANGUAGE"] == "en"
        AppLanguage.current = english ? .english : .chinese
        runtime.model.language = AppLanguage.current
        fill(runtime)
        // 历史归档要用文件数据库，内存库无法另开只读连接。
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(suite).db")
        defer { try? FileManager.default.removeItem(at: file) }
        let archive = history(UsageStore(path: file.path))
        let scanner = HistoryScanner(archive: archive, home: file, nodeID: "local")
        let mesh = mesh()
        let kiwi = kiwi()
        defer { CloudAPIStub.handler = nil }

        for scheme in [ColorScheme.light, .dark] {
            let name = scheme == .dark ? "dark" : "light"
            UserDefaults.standard.set(name, forKey: AppTheme.Appearance.defaultsKey)
            func shoot<V: View>(_ view: V, _ size: NSSize, _ label: String, wait: TimeInterval = 0.4) throws {
                let host = NSHostingView(rootView: view.environment(\.colorScheme, scheme))
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
                                      backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                window.contentView = host
                host.frame = NSRect(origin: .zero, size: size)
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(wait))
                host.layoutSubtreeIfNeeded()
                let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: image)
                try XCTUnwrap(image.representation(using: .png, properties: [:]))
                    .write(to: directory.appendingPathComponent("\(label)-\(name).png"))
                window.contentView = nil
            }
            func workspace(_ destination: WorkspaceDestination, settings: SettingsSection = .general) -> MainWorkspaceView {
                MainWorkspaceView(model: runtime.model, operations: runtime.operations,
                                  windowModel: MainWindowModel(destination: destination), cluster: runtime.cluster,
                                  mesh: mesh, kiwi: kiwi, settingsModel: SettingsWindowModel(section: settings),
                                  updater: runtime.updater, receiptSessionCounter: { _, _ in 12 }, historyScanner: scanner)
            }
            let size = NSSize(width: 1180, height: 820)
            for section in WorkspaceSection.allCases where section != .settings {
                let provider = section == .usage ? "claude" : nil
                try shoot(workspace(.init(section: section, provider: provider)), size, section.rawValue)
            }
            for section in SettingsSection.allCases {
                try shoot(workspace(.init(section: .settings, settingsSection: section), settings: section), size,
                          "settings-\(section.rawValue)")
            }
            try shoot(workspace(.init(section: .overview)), MainWindowController.minimumSize, "overview-min")
            try shoot(workspace(.init(section: .usage, provider: "claude")), MainWindowController.minimumSize, "usage-min")
            try shoot(workspace(.init(section: .sessions)), MainWindowController.minimumSize, "sessions-min")
            let key = { HistoryKey(nodeID: $0, provider: $1, sessionID: $2) }
            try shoot(workspace(.init(section: .sessions, historyKey: key("local", .claude, "h0"))), size, "sessions-conversation")
            try shoot(workspace(.init(section: .sessions, historyKey: key("studio-mini", .codex, "h1"))),
                      NSSize(width: 1180, height: 1300), "sessions-saved")
            let saved = HistoryWorkspaceModel(reader: .init(archive: archive))
            saved.refresh()
            try shoot(SessionsWorkspaceView(model: runtime.model, windowModel: MainWindowModel(destination: .init(section: .sessions)),
                                            history: saved, theme: PanelTheme(scheme), localID: "local", localName: "", nodes: [],
                                            showChatPreview: true).padding(20).background(PanelTheme(scheme).backgroundGradient),
                      NSSize(width: 980, height: 760), "sessions-input")
            try shoot(workspace(.init(section: .overview)), NSSize(width: 1280, height: 900), "overview-wide")
            let popover = CompactPopoverView(model: runtime.model, operations: runtime.operations, cluster: runtime.cluster,
                                             mesh: mesh, kiwi: kiwi)
            try shoot(popover, NSHostingView(rootView: popover).fittingSize, "popover")
        }
    }

    @MainActor
    private func fill(_ runtime: AppRuntime) {
        let model = runtime.model
        func status(_ five: Double, _ week: Double, _ plan: String, _ tokens: Int, _ models: [(String, Int)]) -> AgentStatus {
            var value = AgentStatus()
            value.primary = UsageWindow(percent: five, resetMinutes: 134)
            value.weekly = UsageWindow(percent: week, resetMinutes: 4_320)
            value.plan = plan
            value.tokensToday = tokens
            value.modelUsageToday = models.map { ModelUsage(model: $0.0, tokens: $0.1) }
            value.usageFetchedAt = Date()
            return value
        }
        model.claude = status(42, 67, "Max 20x", 48_200_000, [("claude-opus-5-6", 39_000_000), ("claude-haiku-5-5", 9_200_000)])
        model.claude.state = "working"
        model.claude.scopedLimits = [ScopedLimit(id: "opus", title: "Opus", window: UsageWindow(percent: 81, resetMinutes: 4_320))]
        model.codex = status(18, 35, "Pro", 21_600_000, [("gpt-6.2-sol", 21_600_000)])
        model.gemini = status(7, 12, "Ultra", 3_100_000, [("gemini-4-pro", 3_100_000)])
        model.grok = status(0, 91, "SuperGrok", 800_000, [("grok-5", 800_000)])
        model.claudeCost = CostSummary(todayCost: 38.4, todayTokens: 48_200_000, monthCost: 912.7, monthTokens: 1_240_000_000)
        model.codexCost = CostSummary(todayCost: 12.1, todayTokens: 21_600_000, monthCost: 301.5, monthTokens: 610_000_000,
                                      hasUnpriced: true, unpricedModels: ["demo-model"])
        model.geminiCost = CostSummary(todayCost: 1.3, todayTokens: 3_100_000, monthCost: 44.2, monthTokens: 92_000_000)
        model.updatedText = tr("刚刚更新", "Updated just now")
        model.deviceConnectionEnabled = true
        model.deviceHealthy = true
        model.deviceBadge = tr("已连接", "Connected")
        model.deviceSummary = tr("7.5 英寸 · 800×480 · 2 分钟前刷新", "7.5-inch · 800×480 · refreshed 2 min ago")
        model.bridgeAddress = "192.0.2.1:8765"
        model.previewImage = NSImage(size: NSSize(width: 800, height: 480), flipped: false) { rect in
            NSColor.white.setFill(); rect.fill()
            NSColor.black.setStroke(); NSBezierPath(rect: rect.insetBy(dx: 24, dy: 24)).stroke()
            return true
        }
        var sessions: [AgentSession] = []
        for (index, item) in [("修复同步重试", AgentKind.claude, true, "atlas"), ("整理导出任务的重试规则与验收步骤，补齐测试", .codex, true, "dispatch"),
                              ("列出文档索引", .gemini, false, "library"), ("重构设置页", .claude, false, "atlas"),
                              ("排查首屏加载慢", .codex, false, "paper")].enumerated() {
            var session = AgentSession(id: "/demo/h\(index * 3).jsonl", kind: item.1, title: item.0, snippet: "已完成检查，等待确认下一步。",
                                       model: ["claude-opus-5-6", "gpt-6.2-sol", "gemini-4-pro"][index % 3],
                                       lastModified: Date().addingTimeInterval(Double(-index * 1_500 - 40)), isLive: item.2)
            session.projectDirectory = "/demo/\(item.3)"
            session.prompt = "请检查这次改动是否覆盖了所有失败场景。"
            session.transcript = [
                TranscriptEntry(id: "1", role: .user, title: "", text: "请检查这次改动是否覆盖了所有失败场景。"),
                TranscriptEntry(id: "2", role: .tool, title: "Read", text: "Sources/Sync.swift"),
                TranscriptEntry(id: "3", role: .assistant, title: "", text: "已覆盖超时与断线两种情况，还缺一条重复提交的测试。")
            ]
            if index == 0 {
                session.turn = .working
                session.transcript = [
                    TranscriptEntry(id: "1", role: .user, title: "", text: "请检查审阅意见和草稿是否还能逐条对应。"),
                    TranscriptEntry(id: "2", role: .tool, title: "Read", text: "Sources/Sync.swift", detail: "Sources/Sync.swift"),
                    TranscriptEntry(id: "3", role: .tool, title: "Bash", text: "swift test --filter SyncTests", detail: "42 tests, 0 failures"),
                    TranscriptEntry(id: "4", role: .assistant, title: "", text: "可以。**归档完成后**会刷新列表，当前会话保持选中。"),
                    TranscriptEntry(id: "5", role: .user, title: "", text: "再补一条重复提交的测试。"),
                    TranscriptEntry(id: "6", role: .assistant, title: "", text: "好，我先看现有的测试，再补上重复提交这一条。"),
                    TranscriptEntry(id: "7", role: .tool, title: "Read", text: "SyncTests.swift", detail: "SyncTests.swift"),
                    TranscriptEntry(id: "8", role: .tool, title: "Edit", text: "SyncTests.swift", detail: "SyncTests.swift")
                ]
            }
            sessions.append(session)
        }
        model.agentSessions = sessions
        model.onInspectSession = { _, _, completion in
            let steps = (1...8).map { n in
                SessionStep(id: "\(n)", index: 9 - n, timestamp: Date().addingTimeInterval(Double(-n * 60)), model: "claude-opus-5-6",
                            inputTokens: 1_200 * n, cacheReadTokens: 82_000, cacheWriteTokens: 2_400, outputTokens: 640 * n,
                            reasoningTokens: 0, contextTokens: 86_000 + n * 900, durationSeconds: Double(4 + n), cost: 0.08 * Double(n))
            }
            completion(SessionInspection(metrics: SessionMetrics(contextTokens: 94_000, contextWindow: 200_000, cacheHitRate: 0.93,
                                                                sessionCost: 4.82, totalTokens: 7_600_000), steps: steps, totalStepCount: 8))
        }

        let store = runtime.cluster.store
        let calendar = StatusService.aggregationCalendar
        for (provider, models) in [("claude", ["claude-opus-5-6", "claude-sonnet-5-6", "claude-haiku-5-5"]), ("codex", ["gpt-6.2-sol"])] {
            for offset in 0..<120 {
                let day = StatusService.dayKey(calendar.date(byAdding: .day, value: -offset, to: Date())!)
                var totals: [String: Int] = [:]
                var categories: [String: [String: Int]] = [:]
                for (index, name) in models.enumerated() {
                    let tokens = (offset * 37 + index * 11) % 23 * 1_900_000 / (index + 1) + 400_000
                    totals[name] = tokens
                    categories[name] = ["input": tokens / 20, "output": tokens / 50, "cache_read": tokens * 9 / 10, "cache_write": tokens * 3 / 100]
                }
                store.record(day: day, provider: provider, models: totals, expectedBucketTimeZone: nil)
                store.recordModelCategories(day: day, provider: provider, usage: categories, expectedBucketTimeZone: nil)
                store.recordCategories(day: day, provider: provider,
                                       categories: categories.values.reduce(into: [:]) { $0.merge($1, uniquingKeysWith: +) },
                                       expectedBucketTimeZone: nil)
            }
        }
    }

    private func history(_ store: UsageStore) -> HistoryArchive {
        let archive = HistoryArchive(store: store)
        for (index, title) in ["同步草稿与审阅意见", "整理导出任务的重试规则", "列出文档索引的验收步骤", "首页加载慢的原因", "发布前检查清单"].enumerated() {
            let date = Date().addingTimeInterval(Double(-index * 40_000 - 300))
            let session = HistorySession(key: HistoryKey(nodeID: index == 1 ? "studio-mini" : "local", provider: [.claude, .codex, .grok][index % 3], sessionID: "h\(index)"),
                                         title: title, projectDirectory: "/demo/atlas", model: "Demo", startedAt: date, updatedAt: date, continuedFrom: nil)
            _ = try? archive.save(.init(session: session, messages: [
                HistoryMessage(seq: 0, role: .user, sentAt: date, text: "请检查审阅意见和草稿是否还能逐条对应。"),
                HistoryMessage(seq: 1, role: .assistant, sentAt: date, text: "可以。**归档完成后**会刷新列表，当前会话保持选中。")
            ]))
        }
        return archive
    }

    private func mesh() -> MeshMonitor {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudAPIStub.self]
        let store = UsageStore(path: ":memory:")
        let hosts = [("lighthouse", "127.0.0.1"), ("studio-mini", "127.0.0.1"), ("nas", "127.0.0.1"), ("edge-pod", "192.0.2.9")]
        let now = Date()
        for (index, host) in hosts.enumerated() {
            for minute in 0..<60 where !(index == 3 && minute < 12) {
                store.recordMeshSample(hostName: host.0, at: now.addingTimeInterval(Double(-minute * 60)),
                                       rttUs: UInt32(9_000 * (index + 1) + (minute * 731) % 5_000))
            }
        }
        CloudAPIStub.handler = { request in
            let list: [[String: Any]] = hosts.map { host in
                if request.url?.path == "/history" {
                    return ["name": host.0, "buckets": (0..<12).map { n in
                        [now.timeIntervalSince1970 - Double(n * 300), 10, 10, 8_000, 14_000 + n * 300, 104_000] as [Any]
                    }]
                }
                return ["name": host.0, "overlay": host.1, "probed_at": Int(now.timeIntervalSince1970), "rtt_us": 9_000]
            }
            let data = try! JSONSerialization.data(withJSONObject: ["hosts": list, "bucket_width_s": 300])
            return (200, String(decoding: data, as: UTF8.self))
        }
        let monitor = MeshMonitor(store: store, lighthouseURL: URL(string: "https://mesh.test/roster"), session: URLSession(configuration: config))
        monitor.runOnce(now: now)
        return monitor
    }

    private func kiwi() -> KiwiVMMonitor {
        let monitor = KiwiVMMonitor(credentials: ["demo-pod-1", "demo-pod-2"].enumerated().map {
            VpsCredential(veid: "100\($0.offset)", label: $0.element, apiKey: String(repeating: "a", count: 64))
        }) { _ in
            let json: [String: Any] = [
                "error": 0, "vm_type": "kvm", "ve_status": "Running", "plan": "KVMV2-20G", "node_location": "US, California",
                "node_alias": "v0001", "node_ip": "192.0.2.1", "ip_addresses": ["192.0.2.20"], "ssh_port": "22",
                "os": "Ubuntu 24.04 x86_64", "hostname": "demo-pod", "live_hostname": "demo-pod",
                "load_average": "0.20 0.16 0.06 1/236 590404", "is_cpu_throttled": "0", "suspended": false,
                "plan_ram": 1_073_741_824, "mem_available_kb": 692_296, "swap_total_kb": 533_504, "swap_available_kb": 431_852,
                "plan_disk": 21_474_836_480, "ve_disk_quota_gb": "20", "ve_used_disk_space_b": 14_312_978_514,
                "data_counter": 289_974_716_989, "plan_monthly_data": 1_181_116_006_400, "monthly_data_multiplier": 1,
                "data_next_reset": Int(Date().timeIntervalSince1970) + 900_000
            ]
            return KiwiVMMonitor.HTTPResult(data: try! JSONSerialization.data(withJSONObject: json), status: 200)
        }
        monitor.runOnce()
        return monitor
    }
}
