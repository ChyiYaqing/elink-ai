import HarnessKit
import SwiftUI
import WorkflowProtocol
import XCTest
@testable import ElinkAIBridge

final class WorkflowWorkspaceTests: XCTestCase {
    func testNewTaskAfterLostReceiptsDoesNotReuseAnAcceptedCard() throws {
        var sent = draft()
        sent.authorizeModels = true
        let first = WorkflowRun(try sent.card(installed: HarnessID.allCases))
        // 原请求未收到回复时，直接重发仍用原卡片。同步已能看见该运行后，显式新建须换 ID。
        XCTAssertEqual(try sent.card(installed: HarnessID.allCases, runs: [first]), first.card)
        var next = sent
        next.startNew(runs: [first])
        XCTAssertNotEqual(next.id, first.card.id)
        XCTAssertTrue(next.goal.isEmpty)
        XCTAssertFalse(next.authorizeModels)
        XCTAssertFalse(next.acknowledge(sent))
        var edited = sent
        edited.goal = "Task B"
        edited.startNew(runs: [first])
        let second = try edited.card(installed: HarnessID.allCases, runs: [first])
        XCTAssertEqual(second.goal, "Task B")
        XCTAssertNotEqual(second.id, first.card.id)
        XCTAssertFalse(second.authorizeModels)
        XCTAssertFalse(edited.acknowledge(sent))
    }

    func testSubmissionReceiptCannotClearANewerEditOrReuseItsID() {
        let sent = draft()
        var edited = sent
        edited.goal = "B"
        XCTAssertFalse(edited.acknowledge(sent))
        XCTAssertEqual(edited.goal, "B")
        XCTAssertNotEqual(edited.id, sent.id)
        let next = edited
        XCTAssertFalse(edited.acknowledge(sent))
        XCTAssertEqual(edited, next)
        XCTAssertTrue(edited.acknowledge(next))
        XCTAssertTrue(edited.goal.isEmpty)
        XCTAssertNotEqual(edited.id, next.id)
        var configuration = sent
        configuration.executor.models[.grok] = "new"
        XCTAssertFalse(configuration.acknowledge(sent))
        XCTAssertEqual(configuration.executor.models[.grok], "new")
    }

    func testUnavailableDependenciesStayRemovableAndCannotBeSubmitted() throws {
        var input = draft()
        var first = WorkflowRun(try draft().card(installed: HarnessID.allCases))
        input.dependencies = [first.id]
        XCTAssertEqual(try input.card(installed: HarnessID.allCases, runs: [first]).dependsOn, [first.id])
        for phase in [WorkflowPhase.cancelled, .exhausted] {
            first.phase = phase
            XCTAssertEqual(input.dependencyChoices([first]).map(\.id), [first.id])
            XCTAssertThrowsError(try input.card(installed: HarnessID.allCases, runs: [first]))
        }
        XCTAssertThrowsError(try input.card(installed: HarnessID.allCases, runs: []))
        input.dependencies.remove(first.id)
        XCTAssertTrue(input.dependencyChoices([first]).isEmpty)
        XCTAssertTrue(try input.card(installed: HarnessID.allCases, runs: [first]).dependsOn.isEmpty)
    }

    private func draft() -> WorkflowDraft {
        var draft = WorkflowDraft()
        draft.repository = "/tmp/fixture"
        draft.goal = "  Fix refresh counting.\n"
        draft.paths = " Sources/Device \n\n Tests"
        draft.executor.cli = .codex
        draft.executor.models[.codex] = " gpt-5 "
        draft.planner.cli = .agy
        draft.reviewer.cli = .claude
        draft.reviewer.models[.claude] = "opus"
        return draft
    }

    func testBoardSubmitsOneAgentAndAsksBeforeEachCall() throws {
        var input = draft()
        input.members = [.grok, .claude]
        input.issue = "24"
        input.priority = 4
        input.rounds = 3
        let previous = WorkflowRun(try draft().card(installed: HarnessID.allCases))
        let dependency = previous.id
        input.dependencies = [dependency]
        let card = try input.card(installed: [.codex, .agy, .claude], runs: [previous])
        XCTAssertEqual(card.id, input.id)
        XCTAssertEqual(card.goal, "Fix refresh counting.")
        XCTAssertEqual(card.paths, ["Sources/Device", "Tests"])
        XCTAssertEqual(card.agents, [Seat(.codex, model: "gpt-5")])
        XCTAssertEqual(card.planner, Seat(.agy))
        XCTAssertEqual(card.reviewer, Seat(.claude, model: "opus"))
        XCTAssertEqual(card.issue, 24)
        XCTAssertEqual(card.priority, 4)
        XCTAssertEqual(card.dependsOn, [dependency])
        XCTAssertEqual(card.deadline, input.deadline)
        XCTAssertEqual(card.rounds, 3)
        XCTAssertFalse(card.authorizeModels)
    }

    func testLegionRequiresMultipleInstalledAgentsAndKeepsEachModel() throws {
        var input = draft()
        input.legion = true
        input.members = [.grok]
        XCTAssertThrowsError(try input.card(installed: HarnessID.allCases))
        input.members.insert(.codex)
        input.executor.models[.grok] = "grok-4"
        input.authorizeModels = true
        XCTAssertThrowsError(try input.card(installed: [.codex, .agy, .claude]))
        let card = try input.card(installed: HarnessID.allCases)
        XCTAssertEqual(card.agents, [Seat(.codex, model: "gpt-5"), Seat(.grok, model: "grok-4")])
        XCTAssertTrue(card.authorizeModels)
    }

    func testRejectsIncompleteOrUnsafeDraft() {
        let invalid: [(inout WorkflowDraft) -> Void] = [
            { $0.repository = "" }, { $0.goal = " " }, { $0.branch = "" }, { $0.paths = "" },
            { $0.paths = "/tmp" }, { $0.paths = "Sources/../Tests" }, { $0.paths = ".git/config" },
            { $0.deadline = .distantPast }, { $0.deadline = .distantFuture }, { $0.issue = "0" },
            { $0.planner.models[.agy] = "--option" },
        ]
        for (index, invalidate) in invalid.enumerated() {
            var input = draft()
            invalidate(&input)
            XCTAssertThrowsError(try input.card(installed: HarnessID.allCases), "Invalid draft \(index)")
        }
    }

    func testApprovalIsBoundToPendingScopeAndExpiry() throws {
        var run = WorkflowRun(try draft().card(installed: HarnessID.allCases))
        let request = PermissionRequest(id: UUID(), scope: "Plan", digest: "digest", expiresAt: Date().addingTimeInterval(60))
        let approve = WorkflowAction.decidePermission(id: request.id, digest: request.digest, decision: .allowOnce)
        run.phase = .waitingPermission
        run.permission = request
        XCTAssertTrue(run.allows(approve))
        XCTAssertTrue(run.allows(.decidePermission(id: request.id, digest: "digest", decision: .deny)))
        XCTAssertFalse(run.allows(.decidePermission(id: UUID(), digest: "digest", decision: .allowOnce)))
        XCTAssertFalse(run.allows(.decidePermission(id: request.id, digest: "changed", decision: .allowOnce)))
        XCTAssertFalse(run.allows(approve, now: request.expiresAt))
        XCTAssertFalse(run.allows(.resume))
        XCTAssertTrue(run.allows(.pause))
        run.phase = .paused
        run.permission = nil
        XCTAssertFalse(run.allows(approve))
        XCTAssertTrue(run.allows(.resume))
        XCTAssertFalse(run.allows(.resume, now: run.card.deadline))
        run.phase = .blocked
        run.uncertainDelivery = true
        XCTAssertFalse(run.allows(.resume))
        XCTAssertFalse(run.allows(.cancel))
    }

    func testOnlyCurrentVerifiedCandidateOffersAuthorizedDelivery() throws {
        var run = WorkflowRun(try draft().card(installed: HarnessID.allCases))
        let head = VerifiedHead(runID: run.id, epoch: 1, base: "base", candidate: "head",
                                planID: "plan", evidenceDigest: "proof", reviewID: UUID())
        let action = WorkflowAction.deliver(.pullRequest, head)
        run.phase = .ready
        run.epoch = 1
        run.verified = head
        run.base = "base"
        run.checkpoint = "head"
        XCTAssertTrue(run.allows(.resume, now: run.card.deadline))
        XCTAssertFalse(run.allows(action))
        run.uncertainDelivery = true
        XCTAssertFalse(run.allows(.resume))
        run.uncertainDelivery = false
        run.deliveryOptions = [.pullRequest]
        XCTAssertFalse(run.allows(.resume))
        XCTAssertTrue(run.allows(action))
        XCTAssertFalse(run.allows(.deliver(.mergePullRequest, head)))
        run.checkpoint = "other"
        XCTAssertFalse(run.allows(action))
        run.checkpoint = "head"
        run.epoch += 1
        XCTAssertFalse(run.allows(action))
        run.epoch = 1
        for phase in [WorkflowPhase.delivering, .delivered, .cancelled, .exhausted, .alreadySatisfied] {
            run.phase = phase
            XCTAssertFalse(run.allows(action))
            XCTAssertFalse(run.allows(.cancel))
            XCTAssertFalse(run.allows(.pause))
        }
    }

    @MainActor
    func testOfflineComposerFitsNarrowPaneInBothModes() throws {
        let client = WorkflowClient()
        let host = NSHostingView(rootView: WorkflowWorkspaceView(client: client, active: false, theme: PanelTheme(.light)))
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 0, width: 586, height: 500)
        host.layoutSubtreeIfNeeded()
        let mode = try XCTUnwrap(host.descendants.compactMap { $0 as? NSSegmentedControl }.first)
        for index in [0, 1] {
            mode.selectedSegment = index
            mode.sendAction(mode.action, to: mode.target)
            host.layoutSubtreeIfNeeded()
            for control in host.descendants where control is NSControl || control is NSScrollView {
                let rect = host.convert(control.bounds, from: control)
                XCTAssertGreaterThanOrEqual(rect.minX, -0.5)
                XCTAssertLessThanOrEqual(rect.maxX, 586.5)
            }
        }
        XCTAssertFalse(client.enabled)
        XCTAssertTrue(client.runs.isEmpty)
    }
}

#if DEBUG
extension WorkflowWorkspaceTests {
    @MainActor
    func testWorkflowScreenshotsWhenRequested() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["ELINK_WORKFLOW_SHOT"], !path.isEmpty else {
            throw XCTSkip("需要设置 ELINK_WORKFLOW_SHOT")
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
        AppLanguage.current = environment["ELINK_DESIGN_LANGUAGE"] == "en" ? .english : .chinese
        runtime.model.language = AppLanguage.current
        let runs = try screenshotRuns()
        for scheme in [ColorScheme.light, .dark] {
            let name = scheme == .dark ? "dark" : "light"
            UserDefaults.standard.set(name, forKey: AppTheme.Appearance.defaultsKey)
            for (layout, size) in [("min", MainWindowController.minimumSize), ("regular", MainWindowController.defaultSize)] {
                for (state, records) in [("create", []), ("detail", runs)] {
                    let client = WorkflowClient(previewRuns: records, installed: HarnessID.allCases)
                    let model = MainWindowModel(destination: .init(section: .workflow))
                    model.isVisible = false
                    let workspace = MainWorkspaceView(model: runtime.model, operations: runtime.operations,
                                                      windowModel: model, cluster: runtime.cluster, mesh: runtime.mesh,
                                                      kiwi: runtime.kiwi, settingsModel: SettingsWindowModel(),
                                                      updater: runtime.updater, workflow: client)
                    let host = NSHostingView(rootView: workspace.environment(\.colorScheme, scheme))
                    host.sizingOptions = []
                    let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
                                          backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false
                    window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                    window.contentView = host
                    host.frame = NSRect(origin: .zero, size: size)
                    host.layoutSubtreeIfNeeded()
                    RunLoop.main.run(until: Date().addingTimeInterval(0.4))
                    host.layoutSubtreeIfNeeded()
                    XCTAssertEqual(host.bounds.size, size, "\(state) \(layout) \(name)")
                    let split = try XCTUnwrap(host.descendants.compactMap { $0 as? NSSplitView }.first)
                    XCTAssertLessThanOrEqual(split.bounds.height, size.height + 0.5, "\(state) \(layout) \(name)")
                    let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: image)
                    let file = directory.appendingPathComponent("workflow-\(state)-\(layout)-\(name).png")
                    try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: file)
                    window.contentView = nil
                }
            }
        }
    }

    private func screenshotRuns() throws -> [WorkflowRun] {
        var input = draft()
        input.repository = "/Users/demo/Projects/elink-ai"
        input.goal = tr("修复墨水屏全刷计数，内容不变时不重复刷新。", "Skip repeated full refreshes when the e-paper content has not changed.")
        input.legion = true
        input.members = [.codex, .claude]
        var run = WorkflowRun(try input.card(installed: HarnessID.allCases))
        run.phase = .ready
        run.detail = tr("7 项验证通过，独立复审通过。", "7 checks passed. Independent review passed.")
        run.round = 1
        run.calls = 5
        run.base = "3416a8c7d0ef"
        run.checkpoint = "7fa90b25ac61"
        run.verified = VerifiedHead(runID: run.id, epoch: 0, base: run.base, candidate: run.checkpoint,
                                    planID: "plan", evidenceDigest: "proof", reviewID: UUID())
        run.deliveryOptions = [.fastForward, .pullRequest]
        var attempt = AttemptView(id: UUID(), epoch: 0, round: 1, producer: "Codex")
        attempt.oid = run.checkpoint
        attempt.passed = true
        attempt.summary = tr("保留刷新策略与测试的改动。", "Changes are limited to refresh policy and tests.")
        run.attempts = [attempt]
        var other = draft()
        other.goal = tr("补充设备断线重连测试", "Test reconnection after a device drops offline")
        var waiting = WorkflowRun(try other.card(installed: HarnessID.allCases))
        waiting.phase = .waitingPermission
        waiting.permission = PermissionRequest(id: UUID(), scope: "Codex · plan", digest: "digest",
                                               expiresAt: Date().addingTimeInterval(600))
        return [run, waiting]
    }
}
#endif
