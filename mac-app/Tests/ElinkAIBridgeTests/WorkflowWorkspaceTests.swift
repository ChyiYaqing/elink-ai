import HarnessKit
import SwiftUI
import WorkflowProtocol
import XCTest
@testable import ElinkAIBridge

final class WorkflowWorkspaceTests: XCTestCase {
    func testIdleRefreshDoesNotInvalidateTheWorkspace() throws {
        let client = WorkflowClient()
        let run = WorkflowRun(try draft().card(installed: HarnessID.allCases))
        let cursor = WorkflowCursor(store: UUID(), sequence: 1)
        client.apply(installed: [.codex], pages: [BoardPage(runs: [run], cursor: cursor, reset: true, more: false)])
        var changes = 0
        let observer = client.objectWillChange.sink { changes += 1 }
        defer { observer.cancel() }
        let empty = BoardPage(runs: [], cursor: cursor, reset: false, more: false)
        client.apply(installed: [.codex], pages: [empty])
        XCTAssertEqual(changes, 0)
        XCTAssertEqual(client.items.map(\.run), [run])
        client.apply(installed: [.codex, .grok], pages: [empty])
        XCTAssertEqual(client.installed, [.codex, .grok])
        XCTAssertGreaterThan(changes, 0)
    }

    @MainActor
    private func draftEditors(in host: NSView) -> [NSTextView] {
        host.layoutSubtreeIfNeeded()
        return host.descendants.compactMap { $0 as? NSTextView }.filter { $0.isEditable && !$0.isFieldEditor }
            .sorted { ($0.enclosingScrollView?.bounds.height ?? 0) > ($1.enclosingScrollView?.bounds.height ?? 0) }
    }

    @MainActor
    func testEmptyBoardGivesMultilineEditorsTheFullWorkspace() throws {
        let host = NSHostingView(rootView: WorkflowWorkspaceView(client: WorkflowClient(), active: false,
                                                                  theme: PanelTheme(.dark, .violet)))
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 0, width: 880, height: 910)
        let editors = draftEditors(in: host)
        XCTAssertGreaterThanOrEqual(editors.count, 2)
        let goal = try XCTUnwrap(editors.first)
        let frame = try XCTUnwrap(goal.enclosingScrollView).bounds
        XCTAssertGreaterThan(frame.width, host.bounds.width * 0.78)
        XCTAssertGreaterThan(frame.height, 90)
    }

    @MainActor
    func testModeChangeAndFirstQueueRefreshKeepMultilineDraft() throws {
        let client = WorkflowClient()
        let host = NSHostingView(rootView: WorkflowWorkspaceView(client: client, active: false, theme: PanelTheme(.dark)))
        let rect = NSRect(x: 0, y: 0, width: 800, height: 730)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        host.sizingOptions = []
        window.contentView = host
        defer { window.contentView = nil }
        host.frame = rect

        let input = ["Check totals\n保持现有折扣逻辑。", "Sources/App\nTests"]
        for (editor, value) in zip(draftEditors(in: host), input) {
            editor.insertText(value, replacementRange: NSRange(location: 0, length: 0))
        }
        let mode = try XCTUnwrap(host.descendants.compactMap { $0 as? NSSegmentedControl }.first)
        mode.selectedSegment = 1
        mode.sendAction(mode.action, to: mode.target)
        host.layoutSubtreeIfNeeded()
        let run = WorkflowRun(try draft().card(installed: HarnessID.allCases))
        let page = BoardPage(runs: [run], cursor: WorkflowCursor(store: UUID(), sequence: 1), reset: true, more: false)
        client.apply(installed: HarnessID.allCases, pages: [page])
        XCTAssertEqual(draftEditors(in: host).map(\.string), input)
        XCTAssertEqual(host.descendants.compactMap { $0 as? NSSegmentedControl }.first?.selectedSegment, 1)
    }

    @MainActor
    func testResetDoesNotReselectAnOldTaskWhileWritingANewDraft() throws {
        let run = WorkflowRun(try draft().card(installed: HarnessID.allCases))
        let client = WorkflowClient()
        let original = UUID()
        func switchStore(to store: UUID, runs: [WorkflowRun]) {
            let cursor = WorkflowCursor(store: store, sequence: Int64(runs.count))
            client.apply(installed: [.codex], pages: [BoardPage(runs: runs, cursor: cursor, reset: true, more: false)])
        }
        switchStore(to: original, runs: [run])
        let host = NSHostingView(rootView: WorkflowWorkspaceView(client: client, active: false, theme: PanelTheme(.dark)))
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 0, width: 840, height: 700)
        XCTAssertTrue(draftEditors(in: host).isEmpty)
        switchStore(to: UUID(), runs: [])
        let field = try XCTUnwrap(draftEditors(in: host).first)
        field.insertText("Unsubmitted draft", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(draftEditors(in: host).first?.string, "Unsubmitted draft")
        switchStore(to: original, runs: [run])
        XCTAssertEqual(draftEditors(in: host).first?.string, "Unsubmitted draft")
    }

    @MainActor
    func testReadOnlyEvidencePreservesLongLinesAndTheEndOfALargeDiff() throws {
        let long = String(repeating: "x", count: 480)
        let content = "+ \(long)\n" + String(repeating: " context\n", count: 8_000) + "- end"
        let host = NSHostingView(rootView: WorkflowArtifactText(text: content))
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 0, width: 640, height: 400)
        host.layoutSubtreeIfNeeded()
        let text = try XCTUnwrap(host.descendants.compactMap { $0 as? NSTextView }.first)
        XCTAssertEqual(text.string, content)
        XCTAssertFalse(text.isEditable)
        XCTAssertTrue(text.isSelectable)
        let scroll = try XCTUnwrap(text.enclosingScrollView)
        text.scrollRangeToVisible(NSRange(location: 450, length: 1))
        XCTAssertGreaterThan(scroll.contentView.bounds.minX, 0)
        text.scrollRangeToVisible(NSRange(location: content.utf16.count - 3, length: 3))
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, 0)
        host.rootView = WorkflowArtifactText(text: "Updated")
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(text.string, "Updated")
    }

    func testChangingOneTaskKeepsOrderAndOnlyUpdatesItsRow() throws {
        let client = WorkflowClient()
        let first = WorkflowRun(try draft().card(installed: HarnessID.allCases))
        var second = WorkflowRun(try draft().card(installed: HarnessID.allCases))
        let store = UUID()
        func update(_ runs: [WorkflowRun], _ sequence: Int64) {
            let page = BoardPage(runs: runs, cursor: WorkflowCursor(store: store, sequence: sequence),
                                 reset: sequence == 2, more: false)
            client.apply(installed: [.codex], pages: [page])
        }
        update([second, first], 2)
        let item = try XCTUnwrap(client.item(second.id))
        var changes = 0, rowChanges = 0
        let board = client.objectWillChange.sink { changes += 1 }
        let row = item.objectWillChange.sink { rowChanges += 1 }
        defer { board.cancel(); row.cancel() }
        second.phase = .racing
        second.revision += 1
        update([second], 3)
        XCTAssertEqual(changes, 0)
        XCTAssertEqual(rowChanges, 1)
        XCTAssertTrue(item === client.item(second.id))
        XCTAssertEqual(client.items.map(\.run), [second, first])
        second.phase = .delivering
        update([second], 4)
        XCTAssertEqual(client.delivering, 1)
        second.phase = .delivered
        update([second], 5)
        XCTAssertEqual(client.delivering, 0)
    }

    func testPagedBoardMergesByCreationAndDiscardsEverythingBeforeLastReset() throws {
        let client = WorkflowClient()
        var old = WorkflowRun(try draft().card(installed: HarnessID.allCases))
        old.phase = .delivering
        let middle = WorkflowRun(try draft().card(installed: HarnessID.allCases))
        var recent = WorkflowRun(try draft().card(installed: HarnessID.allCases))
        let original = UUID(), replacement = UUID()
        func page(_ runs: [WorkflowRun], store: UUID, reset: Bool = false, sequence: Int64) -> BoardPage {
            BoardPage(runs: runs, cursor: WorkflowCursor(store: store, sequence: sequence), reset: reset, more: false)
        }
        client.apply(installed: [], pages: [page([recent, old], store: original, reset: true, sequence: 2)])
        client.apply(installed: [], pages: [page([middle], store: original, sequence: 3)])
        XCTAssertEqual(client.items.map(\.createdAt), [recent.createdAt, middle.createdAt, old.createdAt])
        XCTAssertEqual(Set(client.items.map(\.id)), [recent.id, middle.id, old.id])
        var delivered = recent
        delivered.phase = .delivered
        delivered.revision += 1
        recent.phase = .delivering
        client.apply(installed: [], pages: [page([old], store: original, sequence: 4),
            page([recent], store: replacement, reset: true, sequence: 1),
            page([middle, delivered], store: replacement, sequence: 3)])
        XCTAssertEqual(client.items.map(\.run), [delivered, middle])
        XCTAssertNil(client.item(old.id))
        XCTAssertEqual(client.delivering, 0)
        client.apply(installed: [], pages: [page([], store: UUID(), reset: true, sequence: 0)])
        XCTAssertTrue(client.items.isEmpty)
        XCTAssertNil(client.item(middle.id))
    }

    func testPickingPathsIsRelativeAndRejectsInvalidSelectionsAsAGroup() throws {
        let manager = FileManager.default
        let tmp = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let repo = tmp.appendingPathComponent("repo", isDirectory: true)
        try manager.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: tmp) }
        let sources = repo.appendingPathComponent("Sources/App")
        try manager.createDirectory(at: sources, withIntermediateDirectories: true)
        let link = repo.appendingPathComponent("outside")
        try manager.createSymbolicLink(at: link, withDestinationURL: tmp)
        var input = draft()
        input.repository = repo.path
        input.paths = "Tests"
        try input.addPaths([sources, sources])
        XCTAssertEqual(input.paths, "Tests\nSources/App")
        for invalid in [tmp.appendingPathComponent("repo-2/file"), repo, link,
                        repo.appendingPathComponent(".git/config"), repo.appendingPathComponent("head\n.")] {
            XCTAssertThrowsError(try input.addPaths([repo.appendingPathComponent("readme"), invalid]))
            XCTAssertEqual(input.paths, "Tests\nSources/App")
        }
        XCTAssertThrowsError(try input.addPaths((0..<15).map { repo.appendingPathComponent("file\($0)") }))
        XCTAssertEqual(input.paths, "Tests\nSources/App")
    }

    func testPickerAndManualInputUseTheServicePathRules() throws {
        for path in ["-option", ".env.dev", "Sources/.aws/key", ".gitmodules", "certs/test.pem",
                     "x\tfile", String(repeating: "a", count: 1024)] {
            var entry = draft()
            entry.paths = path
            XCTAssertThrowsError(try entry.card(installed: HarnessID.allCases), path)
            let file = URL(fileURLWithPath: entry.repository).appendingPathComponent(path)
            entry.paths = "Sources"
            XCTAssertThrowsError(try entry.addPaths([file]), path)
            XCTAssertEqual(entry.paths, "Sources")
        }
        var entry = draft()
        entry.paths = "."
        XCTAssertEqual(try entry.card(installed: HarnessID.allCases).paths, ["."])
    }

    func testAddingPathsPreservesManualTextAndSkipsDuplicates() throws {
        var entry = draft()
        let original = entry.paths
        let repo = URL(fileURLWithPath: entry.repository)
        try entry.addPaths([repo.appendingPathComponent("Tests")])
        XCTAssertEqual(entry.paths, original)
        try entry.addPaths([repo.appendingPathComponent("Package.swift")])
        XCTAssertEqual(entry.paths, original + "\nPackage.swift")
        XCTAssertEqual(try entry.card(installed: HarnessID.allCases).paths, ["Sources/Device", "Tests", "Package.swift"])
    }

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
        let client = WorkflowClient()
        let store = UUID()
        func publish() {
            let page = BoardPage(runs: [first], cursor: WorkflowCursor(store: store, sequence: Int64(first.revision)),
                                 reset: false, more: false)
            client.apply(installed: [.codex], pages: [page])
        }
        publish()
        XCTAssertTrue(input.target.unavailable(input.dependencies, in: client).isEmpty)
        var changes = 0
        let observer = client.objectWillChange.sink { changes += 1 }
        defer { observer.cancel() }
        for phase in [WorkflowPhase.cancelled, .exhausted] {
            first.phase = phase
            first.revision += 1
            publish()
            XCTAssertEqual(changes, 1)
            XCTAssertEqual(input.target.unavailable(input.dependencies, in: client), [first.id])
            XCTAssertThrowsError(try input.card(installed: HarnessID.allCases, runs: [first]))
        }
        XCTAssertThrowsError(try input.card(installed: HarnessID.allCases, runs: []))
        input.dependencies.remove(first.id)
        XCTAssertTrue(input.target.unavailable(input.dependencies, in: client).isEmpty)
        XCTAssertFalse(input.target.accepts(first))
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
        host.frame = NSRect(x: 0, y: 0, width: 564, height: 500)
        host.layoutSubtreeIfNeeded()
        let mode = try XCTUnwrap(host.descendants.compactMap { $0 as? NSSegmentedControl }.first)
        for index in [0, 1] {
            mode.selectedSegment = index
            mode.sendAction(mode.action, to: mode.target)
            host.layoutSubtreeIfNeeded()
            for control in host.descendants where control is NSControl || control is NSScrollView {
                let rect = host.convert(control.bounds, from: control)
                XCTAssertGreaterThanOrEqual(rect.minX, -0.5)
                XCTAssertLessThanOrEqual(rect.maxX, host.bounds.width + 0.5)
            }
        }
        XCTAssertFalse(client.enabled)
        XCTAssertTrue(client.items.isEmpty)
    }
}

#if DEBUG
extension WorkflowWorkspaceTests {
    @MainActor
    func testLateQueueSyncSelectsAcknowledgedTaskOnlyWhileNextDraftIsUntouched() throws {
        let sent = draft()
        let accepted = WorkflowRun(try sent.card(installed: HarnessID.allCases))
        for editing in [false, true] {
            let client = WorkflowClient()
            var next = sent
            XCTAssertTrue(next.acknowledge(sent))
            let workspace = WorkflowWorkspaceView(client: client, acknowledged: accepted.id, nextDraft: next)
            let host = NSHostingView(rootView: workspace)
            host.sizingOptions = []
            host.frame = NSRect(x: 0, y: 0, width: 840, height: 700)
            let editor = try XCTUnwrap(draftEditors(in: host).first)
            if editing {
                editor.insertText("Task B", replacementRange: NSRange(location: 0, length: 0))
                XCTAssertEqual(draftEditors(in: host).first?.string, "Task B")
            }

            let page = BoardPage(runs: [accepted], cursor: WorkflowCursor(store: UUID(), sequence: 1), reset: true, more: false)
            client.apply(installed: HarnessID.allCases, pages: [page])
            if editing { XCTAssertEqual(draftEditors(in: host).first?.string, "Task B") }
            else { XCTAssertTrue(draftEditors(in: host).isEmpty) }
        }
    }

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
            let sizes = [("min", MainWindowController.minimumSize), ("regular", MainWindowController.defaultSize),
                         ("tall", NSSize(width: 1128, height: 1004))]
            for (layout, size) in sizes {
                runtime.model.theme = layout == "tall" ? .violet : .graphite
                for (state, records) in [("create", []), ("legion", []), ("detail", runs), ("approval", [runs[1]])] {
                    let client = layout == "tall" && state == "create"
                        ? WorkflowClient() : WorkflowClient(previewRuns: records, installed: HarnessID.allCases)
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
                    if state == "legion" {
                        let mode = try XCTUnwrap(host.descendants.compactMap { $0 as? NSSegmentedControl }.first)
                        mode.selectedSegment = 1
                        mode.sendAction(mode.action, to: mode.target)
                        host.layoutSubtreeIfNeeded()
                    }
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
        var attempt = AttemptView(id: UUID(), epoch: 0, round: 1, producer: "codex")
        attempt.oid = run.checkpoint
        attempt.passed = true
        attempt.summary = tr("保留刷新策略与测试的改动。", "Changes are limited to refresh policy and tests.")
        var alternate = AttemptView(id: UUID(), epoch: 0, round: 1, producer: "claude")
        alternate.oid = "df19db13673b"
        alternate.summary = tr("重新连接后仍重复刷新，保留原检查点。", "Refresh repeated after reconnect. Kept the prior checkpoint.")
        run.attempts = [alternate, attempt]
        var other = draft()
        other.repository = input.repository
        other.goal = tr("补充设备断线重连测试", "Test reconnection after a device drops offline")
        var waiting = WorkflowRun(try other.card(installed: HarnessID.allCases))
        waiting.phase = .waitingPermission
        let scope = """
        agy · default · plan
        \(tr("使用本机 CLI 登录，模型可读取整个工作树，可能产生费用。", "Uses local CLI sign-ins. Models may read the full worktree and incur charges."))
        \(other.repository) @ \(run.base)
        \(tr("可提交范围 · 只读", "Allowed changes · Read-only"))
        """
        waiting.permission = PermissionRequest(id: UUID(), scope: scope, digest: "digest", expiresAt: Date().addingTimeInterval(600))
        var testing = draft()
        testing.repository = input.repository
        testing.goal = tr("核对离线统计与按日汇总是否一致", "Check that offline metrics match daily totals")
        var active = WorkflowRun(try testing.card(installed: HarnessID.allCases))
        active.phase = .racing
        return [run, waiting, active]
    }
}
#endif
