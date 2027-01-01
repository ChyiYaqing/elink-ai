import XCTest
import HarnessKit
import WorkflowProtocol
@testable import ElinkWorkflowService

private struct RefuseHarness: HarnessRunner {
    func call(_ seat: Seat, role: HarnessRole, prompt: String, in tree: URL,
              workspace: GitWorkspace) throws -> AgentResponse {
        throw WorkflowError("停在新基线规划")
    }
}

private struct Ready {
    let fixture: Fixture
    let git: GitWorkspace
    let root: URL
    let head: VerifiedHead
    var record: Record

    init(rules: Bool = false, remote: TestRemote? = nil, subdirectory: String? = nil, fixture: Fixture? = nil,
         expired: Bool = false, dependency: UUID? = nil) throws {
        let f = try fixture ?? Fixture()
        if rules || subdirectory != nil {
            let target = try subdirectory.map { try f.repo.directory($0) } ?? f.repo
            try Data("修复必须通过 PR".utf8).write(to: target.appendingPathComponent("AGENTS.md"))
            try f.git(["add", "."])
            try f.git(["commit", "-qm", "require PR"])
        }
        let root = try f.root.directory("service")
        var card = f.card
        if subdirectory != nil {
            card = WorkflowCard(repository: f.repo.path, branch: "main", goal: card.goal, paths: ["."],
                                agents: card.agents, planner: card.planner, reviewer: card.reviewer)
        }
        card.authorizeModels = true
        if let dependency { card.dependsOn = [dependency] }
        if expired { card.deadline = Date().addingTimeInterval(-3600) }
        if remote != nil { card.issue = 7 }
        var run = WorkflowRun(card)
        let git = GitWorkspace(root: root, run: run, execution: f.execution)
        let base = try git.target()
        try git.prepare(base: base)
        var attempt = AttemptView(id: UUID(), epoch: 0, round: 1, producer: "fixture")
        let oid = try git.withTree(base) { tree in
            let file = dependency == nil ? "task.py" : "new.py"
            try Data("value = 1\n".utf8).write(to: tree.appendingPathComponent(file))
            if subdirectory != nil {
                try Data("x\n".utf8).write(to: tree.directory("src").appendingPathComponent("new.py"))
            }
            return try git.archive(tree, parent: base, id: attempt.id)
        }
        try git.setBest(oid, from: base)
        attempt.oid = oid
        attempt.passed = true
        run.base = base
        run.checkpoint = oid
        run.attempts = [attempt]
        let acceptance = Acceptance(attempt: attempt.id, baseline: Evidence(failed: ["0/test_value"]),
                                    result: Evidence(passed: ["0/test_value"]),
                                    review: Review(accepted: true, blockers: [], risk: 1, complexity: 2, reason: "ok"),
                                    reviewID: UUID())
        let head = try acceptance.head(for: run, plan: Fixture.plan)
        run.verified = head
        run.round = 1
        run.calls = 4
        run.phase = .ready
        remote?.state.target = base
        let binding = try git.deliveryBinding(head, remote: remote)
        run.deliveryOptions = binding.options
        self.fixture = f
        self.git = git
        self.root = root
        self.head = head
        self.record = Record(view: run, plan: Fixture.plan, acceptance: acceptance, archived: [0: base], binding: binding)
    }

    func engine(capacity: Int = 2) throws -> WorkflowEngine {
        try WorkflowStore(root: root).save(record)
        return try WorkflowEngine(root: root, harness: RefuseHarness(), capacity: capacity)
    }

    func deliver(_ engine: WorkflowEngine, kind: DeliveryKind = .fastForward) async throws -> WorkflowRun {
        let id = head.runID
        _ = try await engine.accept(UUID(), .control(id: id, revision: record.view.revision, action: .deliver(kind, head)))
        return try await settled(engine)
    }

    func settled(_ engine: WorkflowEngine) async throws -> WorkflowRun {
        for _ in 0..<2_000 {
            if let view = await engine.records[head.runID]?.view, !view.phase.running, view.phase != .queued { return view }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw WorkflowError("交付超时")
    }
}

final class DeliveryTests: XCTestCase {
    func testConcurrentDeliveriesToOneBranchUseOneSlotAndRecheckTheNewBase() async throws {
        let first = try Ready()
        let second = try Ready(fixture: first.fixture)
        do {
            let store = try WorkflowStore(root: first.root)
            try store.save(first.record)
            try store.save(second.record)
        }
        let engine = try WorkflowEngine(root: first.root, harness: RefuseHarness())
        let slots = try await engine.submitBoth(first.head, second.head)
        XCTAssertEqual(slots, 1)
        for _ in 0..<1_500 {
            if let phase = await engine.records[second.head.runID]?.view.phase, !phase.running, phase != .queued { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let delivered = await engine.records[first.head.runID]?.view
        let pending = await engine.records[second.head.runID]?.view
        XCTAssertEqual(delivered?.phase, .delivered)
        XCTAssertEqual(pending?.phase, .waitingPermission, pending?.detail ?? "")
        XCTAssertEqual(pending?.base, first.head.candidate)
        XCTAssertEqual(pending?.uncertainDelivery, false)
        XCTAssertEqual(try first.fixture.git(["rev-parse", "HEAD"]), first.head.candidate)
        guard case .stopped = await engine.handle(.prepareStop(UUID(), upgrade: false)) else { return XCTFail() }
    }

    func testExpiredDeliveryLeavesTheQueueWithoutMutatingTheBranch() async throws {
        let ready = try Ready()
        let engine = try ready.engine(capacity: 0)
        let id = ready.head.runID
        _ = try await engine.accept(UUID(), .control(id: id, revision: 1, action: .deliver(.fastForward, ready.head)))
        try await engine.update(id) { $0.deliveryDeadline = .distantPast }
        await engine.tick()
        let item = await engine.records[id]
        XCTAssertEqual(item?.view.phase, .ready)
        XCTAssertNil(item?.delivery)
        XCTAssertNil(item?.deliveryDeadline)
        XCTAssertNil(item?.intent)
        guard case .stopped = await engine.handle(.prepareStop(UUID(), upgrade: false)) else { return XCTFail() }
        XCTAssertEqual(try ready.fixture.git(["rev-parse", "HEAD"]), ready.head.base)
    }

    func testUnmergedDependencyDoesNotFreezeTheWrongBase() async throws {
        var ready = try Ready()
        ready.record.view.phase = .delivered
        ready.record.view.published = "https://github.com/fixture/demo/pull/17"
        let engine = try ready.engine()
        var next = ready.fixture.card
        next.dependsOn = [ready.head.runID]
        let id = try await engine.accept(UUID(), .enqueue(next))
        func state() async throws -> WorkflowRun {
            for _ in 0..<1000 {
                if let run = await engine.records[id]?.view, run.phase == .waitingPermission || run.phase == .blocked {
                    return run
                }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            throw WorkflowError("等待依赖检查超时")
        }
        let blocked = try await state()
        XCTAssertEqual(blocked.phase, .blocked)
        XCTAssertEqual(blocked.base, "")
        try ready.git.fastForward(ready.head)
        _ = try await engine.accept(UUID(), .control(id: id, revision: blocked.revision, action: .resume))
        let resumed = try await state()
        XCTAssertEqual(resumed.phase, .waitingPermission, resumed.detail)
        XCTAssertEqual(resumed.base, ready.head.candidate)
        guard case .stopped = await engine.handle(.prepareStop(UUID(), upgrade: false)) else { return XCTFail() }
    }

    func testSquashedDependencyRequiresTheExactArchivedTreeEvenWithoutTheOriginalCommit() async throws {
        var ready = try Ready()
        ready.record.view.phase = .delivered
        ready.record.view.published = "https://github.com/fixture/demo/pull/17"
        let f = ready.fixture
        try Data("value = 1\n".utf8).write(to: f.repo.appendingPathComponent("task.py"))
        try f.git(["commit", "-qam", "squashed change"])
        XCTAssertThrowsError(try f.git(["cat-file", "-e", ready.head.candidate]))
        let engine = try ready.engine()
        var card = f.card
        card.dependsOn = [ready.head.runID]
        let id = try await engine.accept(UUID(), .enqueue(card))
        for _ in 0..<500 {
            let phase = await engine.records[id]?.view.phase
            if phase == .waitingPermission || phase == .blocked { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let run = await engine.records[id]?.view
        XCTAssertEqual(run?.phase, .waitingPermission, run?.detail ?? "")
        XCTAssertEqual(run?.base, try f.git(["rev-parse", "HEAD"]))
        await engine.terminate()
    }

    private func advancedDependency(remote: TestRemote? = nil) throws -> (Ready, Ready, String) {
        var parent = try Ready()
        parent.record.view.phase = .delivered
        parent.record.view.published = "https://github.com/fixture/demo/pull/17"
        try WorkflowStore(root: parent.root).save(parent.record)
        let f = parent.fixture
        try Data("value = 1\n".utf8).write(to: f.repo.appendingPathComponent("task.py"))
        try f.git(["commit", "-qam", "squash parent"])
        let child = try Ready(remote: remote, fixture: f, dependency: parent.head.runID)
        try Data("unrelated\n".utf8).write(to: f.repo.appendingPathComponent("readme.txt"))
        try f.git(["add", "readme.txt"])
        try f.git(["commit", "-qm", "advance before delivery"])
        return (parent, child, try f.git(["rev-parse", "HEAD"]))
    }

    func testReintegrationRechecksRestoredDependencyWithoutLosingTheCandidate() async throws {
        for restoreTree in [true, false] {
            let (parent, child, drift) = try advancedDependency()
            let f = child.fixture
            let engine = try child.engine()
            let blocked = try await child.deliver(engine)
            XCTAssertEqual(blocked.phase, .blocked)
            XCTAssertEqual(blocked.base, drift)
            XCTAssertTrue(blocked.detail.contains("前置变更"), blocked.detail)
            if restoreTree {
                try f.git(["revert", "--no-edit", drift])
            } else {
                try f.git(["fetch", "-q", "--no-tags", parent.git.store.path, parent.head.candidate])
                try f.git(["merge", "-qm", "include original parent", parent.head.candidate])
            }
            let latest = try f.git(["rev-parse", "HEAD"])
            _ = try await engine.accept(UUID(), .control(id: blocked.id, revision: blocked.revision, action: .resume))
            let resumed = try await child.settled(engine)
            XCTAssertEqual(resumed.phase, .waitingPermission, resumed.detail)
            XCTAssertEqual(resumed.base, latest)
            XCTAssertEqual(resumed.checkpoint, latest)
            XCTAssertTrue(resumed.permission?.scope.contains(String(latest.prefix(12))) == true)
            XCTAssertEqual(resumed.calls, blocked.calls)
            XCTAssertEqual(try child.git.resolve(child.git.prefix + "best"), child.head.candidate)
            let record = await engine.records[blocked.id]
            XCTAssertEqual(record?.source, child.head)
            XCTAssertEqual(record?.archived[resumed.epoch], latest)
            await engine.terminate()
        }
    }

    func testRemoteDependencyCannotSwitchToLocalHeadAfterRestart() async throws {
        let remote = TestRemote()
        let (_, child, drift) = try advancedDependency(remote: remote)
        let f = child.fixture
        remote.state.target = drift
        remote.fetchObject = { oid in
            try child.git.git(["fetch", "-q", "--no-tags", "--no-write-fetch-head", f.repo.path, oid])
        }
        func enqueueIntegration() async throws {
            let engine = try child.engine(capacity: 0)
            try await engine.dispatch(child.head, kind: .pullRequest, remote: remote)
        }
        try await enqueueIntegration()
        try f.git(["revert", "--no-edit", drift])
        let engine = try WorkflowEngine(root: child.root, harness: RefuseHarness())
        await engine.tick()
        let blocked = try await child.settled(engine)
        XCTAssertEqual(blocked.phase, .blocked)
        XCTAssertTrue(blocked.detail.contains("origin"), blocked.detail)
        XCTAssertEqual(blocked.base, drift)
        XCTAssertEqual(blocked.calls, child.record.view.calls)
        XCTAssertTrue(remote.requests.isEmpty)
        await engine.terminate()
    }

    func testInterruptedFastForwardRecognizesALaterDescendantWithoutWriting() async throws {
        var ready = try Ready()
        ready.record.intent = DeliveryIntent(binding: try XCTUnwrap(ready.record.binding), kind: .fastForward,
                                             step: .fastForward, pull: nil)
        ready.record.view.phase = .delivering
        let f = ready.fixture
        try ready.git.fastForward(ready.head)
        try f.git(["commit", "--allow-empty", "-qm", "more"])
        let before = try f.git(["rev-parse", "HEAD"])
        let engine = try ready.engine()
        try await engine.reconcileDelivery(ready.head.runID)
        let item = await engine.records[ready.head.runID]
        XCTAssertEqual(item?.view.phase, .delivered)
        XCTAssertNil(item?.intent)
        XCTAssertEqual(try f.git(["rev-parse", "HEAD"]), before)
    }

    func testInterruptedPromotionRepairsTheRefWithTheOriginalEvidenceAndNoModelCalls() async throws {
        for wroteBest in [false, true] {
            var ready = try Ready(expired: wroteBest)
            let head = ready.head
            if !wroteBest { try ready.git.git(["update-ref", "-d", ready.git.prefix + "best", head.candidate]) }
            ready.record.pendingBest = head.base
            ready.record.view.phase = .finalCheck
            ready.record.view.deliveryOptions = []
            ready.record.binding = nil
            let engine = try ready.engine()
            let id = head.runID
            await engine.tick()
            let restored = await engine.records[id]?.view
            XCTAssertEqual(restored?.phase, .blocked)
            _ = try await engine.accept(UUID(), .control(id: id, revision: try XCTUnwrap(restored?.revision), action: .resume))
            for _ in 0..<1_000 {
                if let phase = await engine.records[id]?.view.phase, !phase.running, phase != .queued { break }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            let recovered = await engine.records[id]
            XCTAssertEqual(recovered?.view.verified, head, recovered?.view.detail ?? "")
            XCTAssertEqual(recovered?.view.phase, .ready)
            XCTAssertNil(recovered?.pendingBest)
            XCTAssertEqual(recovered?.view.round, 1)
            XCTAssertEqual(recovered?.view.calls, 4)
            XCTAssertEqual(try ready.git.resolve(ready.git.prefix + "best"), head.candidate)
            XCTAssertEqual(try ready.fixture.git(["rev-parse", "main"]), head.base)
        }
    }

    func testAlteredReviewCannotBePublishedUsingTheOriginalDigest() async throws {
        var ready = try Ready()
        let saved = try XCTUnwrap(ready.record.acceptance)
        ready.record.acceptance = Acceptance(attempt: saved.attempt, baseline: saved.baseline, result: saved.result,
            review: Review(accepted: true, blockers: [], risk: 0, complexity: 0, reason: "changed"), reviewID: saved.reviewID)
        let view = try await ready.deliver(ready.engine())
        XCTAssertEqual(view.phase, .blocked)
        XCTAssertEqual(try ready.fixture.git(["rev-parse", "main"]), ready.head.base)
    }

    func testCleanCheckoutCanFastForwardWithStaleIndexTimestamp() async throws {
        let ready = try Ready()
        let f = ready.fixture
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-500)],
                                               ofItemAtPath: f.repo.appendingPathComponent("task.py").path)
        let engine = try ready.engine()
        let view = try await ready.deliver(engine)
        XCTAssertEqual(view.phase, .delivered, view.detail)
        XCTAssertEqual(try f.git(["rev-parse", "HEAD"]), ready.head.candidate)
        XCTAssertEqual(try String(contentsOf: f.repo.appendingPathComponent("task.py")), "value = 1\n")
    }

    func testRepositoryCaseDoesNotChangeDeliveryBinding() throws {
        let remote = TestRemote()
        let ready = try Ready(remote: remote)
        remote.repository = "Fixture/Demo"
        XCTAssertEqual(try ready.git.deliveryBinding(ready.head, remote: remote), ready.record.binding)
        remote.repository = "other/demo"
        XCTAssertNotEqual(try ready.git.deliveryBinding(ready.head, remote: remote), ready.record.binding)
    }

    func testAddingOriginRefreshesLocalChoicesOnlyAfterReconfirmation() async throws {
        var ready = try Ready()
        let engine = try ready.engine()
        try ready.fixture.git(["remote", "add", "origin", "https://github.com/fixture/demo.git"])
        guard try ready.git.github() != nil else { throw XCTSkip("需要本机已安装 gh，不使用账号或网络") }
        let first = try await ready.deliver(engine)
        XCTAssertEqual(first.phase, .blocked)
        XCTAssertEqual(try ready.fixture.git(["rev-parse", "HEAD"]), ready.head.base)
        _ = try await engine.accept(UUID(), .control(id: first.id, revision: first.revision, action: .resume))
        let refreshed = await engine.records[first.id]
        ready.record = try XCTUnwrap(refreshed)
        XCTAssertEqual(ready.record.view.phase, .ready)
        XCTAssertEqual(ready.record.binding?.github, "fixture/demo")
        XCTAssertTrue(ready.record.view.destination?.contains("fixture/demo") == true)
        let final = try await ready.deliver(engine)
        XCTAssertEqual(final.phase, .delivered, final.detail)
        XCTAssertEqual(try ready.fixture.git(["rev-parse", "HEAD"]), ready.head.candidate)
    }

    func testRestoringRulesRefreshesAnEmptyDeliveryListOnResume() async throws {
        var ready = try Ready(expired: true)
        let f = ready.fixture
        let engine = try ready.engine()
        let rules = f.repo.appendingPathComponent("AGENTS.md")
        try Data("Review before delivery".utf8).write(to: rules)
        let blocked = try await ready.deliver(engine)
        XCTAssertEqual(blocked.phase, .blocked)
        XCTAssertTrue(blocked.deliveryOptions.isEmpty)
        try FileManager.default.removeItem(at: rules)
        _ = try await engine.accept(UUID(), .control(id: blocked.id, revision: blocked.revision, action: .resume))
        let restored = try await ready.settled(engine)
        XCTAssertEqual(restored.phase, .ready, restored.detail)
        XCTAssertEqual(restored.deliveryOptions, [.fastForward])
        XCTAssertEqual(restored.verified, ready.head)
        XCTAssertEqual(restored.calls, blocked.calls)
        XCTAssertEqual(try f.git(["rev-parse", "main"]), f.base)
        let record = await engine.records[restored.id]
        ready.record = try XCTUnwrap(record)
        let final = try await ready.deliver(engine)
        XCTAssertEqual(final.phase, .delivered, final.detail)
        XCTAssertEqual(try f.git(["rev-parse", "main"]), ready.head.candidate)
    }

    func testCommittedRuleRemovalStartsReintegrationWithoutDeliveringOrCallingModels() async throws {
        let ready = try Ready(rules: true)
        let f = ready.fixture
        let engine = try ready.engine()
        let view = ready.record.view
        XCTAssertTrue(view.deliveryOptions.isEmpty)
        try FileManager.default.removeItem(at: f.repo.appendingPathComponent("AGENTS.md"))
        try f.git(["commit", "-qam", "remove old delivery rules"])
        let upstream = try f.git(["rev-parse", "main"])
        _ = try await engine.accept(UUID(), .control(id: view.id, revision: view.revision, action: .resume))
        let pending = try await ready.settled(engine)
        XCTAssertEqual(pending.phase, .waitingPermission, pending.detail)
        XCTAssertEqual(pending.base, upstream)
        XCTAssertEqual(pending.epoch, 1)
        XCTAssertEqual(pending.calls, view.calls)
        XCTAssertNil(pending.verified)
        XCTAssertTrue(pending.deliveryOptions.isEmpty)
        let record = await engine.records[view.id]
        XCTAssertEqual(record?.source, ready.head)
        XCTAssertEqual(try ready.git.resolve(ready.git.prefix + "best"), ready.head.candidate)
        XCTAssertEqual(try f.git(["rev-parse", "main"]), upstream)
        XCTAssertEqual(try f.git(["status", "--porcelain"]), "")
        await engine.terminate()
    }

    func testRefreshingAfterBranchAdvanceRequiresTheApprovedArchive() async throws {
        let ready = try Ready(rules: true)
        let view = ready.record.view
        let attempt = try XCTUnwrap(ready.record.acceptance?.attempt)
        try ready.git.git(["update-ref", "-d", ready.git.prefix + "attempts/" + attempt.uuidString, ready.head.candidate])
        try ready.fixture.git(["commit", "--allow-empty", "-qm", "upstream"])
        let engine = try ready.engine()
        _ = try await engine.accept(UUID(), .control(id: view.id, revision: view.revision, action: .resume))
        let blocked = try await ready.settled(engine)
        XCTAssertEqual(blocked.phase, .blocked)
        XCTAssertTrue(blocked.detail.contains("归档"), blocked.detail)
        XCTAssertEqual(blocked.verified, ready.head)
        XCTAssertEqual(blocked.calls, view.calls)
        XCTAssertEqual(blocked.epoch, 0)
        await engine.terminate()
    }

    func testEmptyDeliveryOptionsCanBeRecheckedWithoutChangingRepositoryIdentity() async throws {
        var ready = try Ready()
        let f = ready.fixture
        let rules = f.repo.appendingPathComponent("AGENTS.md")
        try Data("No delivery".utf8).write(to: rules)
        ready.record.bind(try ready.git.deliveryBinding(ready.head, remote: nil), branch: ready.git.deliveryBranch)
        let engine = try ready.engine()
        let id = ready.head.runID
        _ = try await engine.accept(UUID(), .control(id: id, revision: ready.record.view.revision, action: .resume))
        let unchanged = try await ready.settled(engine)
        XCTAssertTrue(unchanged.deliveryOptions.isEmpty)
        try FileManager.default.removeItem(at: rules)
        let old = f.root.appendingPathComponent("original")
        try FileManager.default.moveItem(at: f.repo, to: old)
        try FileManager.default.copyItem(at: old, to: f.repo)
        _ = try await engine.accept(UUID(), .control(id: id, revision: unchanged.revision, action: .resume))
        let replaced = try await ready.settled(engine)
        XCTAssertEqual(replaced.phase, .blocked, replaced.detail)
        XCTAssertTrue(replaced.deliveryOptions.isEmpty)
        XCTAssertEqual(replaced.verified, ready.head)
        XCTAssertEqual(try f.git(["rev-parse", "main"]), f.base)
    }

    func testOnlyConfirmedFastForwardChangesTheCheckedOutBranch() async throws {
        let ready = try Ready()
        let f = ready.fixture
        let engine = try ready.engine()
        XCTAssertEqual(try f.git(["rev-parse", "HEAD"]), f.base)
        XCTAssertThrowsError(try f.git(["cat-file", "-e", ready.head.candidate]))
        let view = try await ready.deliver(engine)
        XCTAssertEqual(view.phase, .delivered, view.detail)
        XCTAssertEqual(try f.git(["rev-parse", "HEAD"]), ready.head.candidate)
        XCTAssertEqual(try f.git(["symbolic-ref", "HEAD"]), "refs/heads/main")
        XCTAssertEqual(try f.git(["status", "--porcelain"]), "")
        XCTAssertEqual(try String(contentsOf: f.repo.appendingPathComponent("task.py")), "value = 1\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.repo.appendingPathComponent(".git/FETCH_HEAD").path))
    }

    func testDirtyIndexAndUntrackedFilesSurviveRejectedDelivery() async throws {
        let ready = try Ready()
        let f = ready.fixture
        let engine = try ready.engine()
        let task = f.repo.appendingPathComponent("task.py")
        try Data("staged".utf8).write(to: task)
        try f.git(["add", "task.py"])
        try Data("unstaged".utf8).write(to: task)
        try Data("local".utf8).write(to: f.repo.appendingPathComponent("untracked"))
        let before = try f.git(["status", "--porcelain"])
        let view = try await ready.deliver(engine)
        XCTAssertEqual(view.phase, .blocked)
        XCTAssertEqual(try f.git(["status", "--porcelain"]), before)
        XCTAssertEqual(try f.git(["show", ":task.py"]), "staged")
        XCTAssertEqual(try String(contentsOf: task), "unstaged")
        XCTAssertEqual(try f.git(["rev-parse", "HEAD"]), f.base)
        XCTAssertThrowsError(try f.git(["cat-file", "-e", ready.head.candidate]))
    }

    func testCannotDeliverToAnotherCheckedOutBranch() async throws {
        let ready = try Ready()
        try ready.fixture.git(["switch", "-qc", "other"])
        let engine = try ready.engine()
        let view = try await ready.deliver(engine)
        XCTAssertEqual(view.phase, .blocked)
        XCTAssertEqual(try ready.fixture.git(["symbolic-ref", "HEAD"]), "refs/heads/other")
        XCTAssertEqual(try ready.fixture.git(["rev-parse", "main"]), ready.head.base)
    }

    func testPolicyCannotBeOverriddenByStaleOptions() async throws {
        var ready = try Ready(rules: true)
        XCTAssertFalse(ready.record.view.deliveryOptions.contains(.fastForward))
        ready.record.view.deliveryOptions = [.fastForward]
        let engine = try ready.engine()
        let view = try await ready.deliver(engine)
        XCTAssertEqual(view.phase, .blocked)
        XCTAssertEqual(try ready.fixture.git(["rev-parse", "HEAD"]), ready.head.base)
    }

    func testNestedRulesBlockDeliveryOnlyForAffectedDirectories() throws {
        XCTAssertTrue(try Ready(subdirectory: "src").record.view.deliveryOptions.isEmpty)
        XCTAssertTrue(try Ready(subdirectory: "docs").record.view.deliveryOptions.contains(.fastForward))
    }

    func testTargetDriftKeepsRunAndInvalidatesOldApproval() async throws {
        let ready = try Ready()
        let f = ready.fixture
        let engine = try ready.engine()
        try f.git(["commit", "--allow-empty", "-qm", "upstream"])
        let upstream = try f.git(["rev-parse", "HEAD"])
        let view = try await ready.deliver(engine)
        XCTAssertEqual(view.id, ready.head.runID)
        XCTAssertEqual(view.phase, .waitingPermission)
        XCTAssertEqual(view.epoch, 1)
        XCTAssertEqual(view.base, upstream)
        XCTAssertEqual(view.checkpoint, upstream)
        XCTAssertEqual(view.round, 1)
        XCTAssertEqual(view.calls, 4)
        XCTAssertTrue(view.permission?.scope.contains(String(upstream.prefix(12))) == true)
        XCTAssertEqual(view.card.deadline, ready.record.view.card.deadline)
        XCTAssertNil(view.verified)
        XCTAssertTrue(view.deliveryOptions.isEmpty)
        let current = await engine.records[view.id]
        XCTAssertEqual(current?.source, ready.head)
        XCTAssertNil(current?.plan)
        XCTAssertNil(current?.delivery)
        XCTAssertEqual(try ready.git.resolve(ready.git.prefix + "best"), ready.head.candidate)
        let next = GitWorkspace(root: ready.root, run: view, execution: f.execution)
        XCTAssertEqual(try next.resolve(next.prefix + "base"), upstream)
        do {
            _ = try await engine.accept(UUID(), .control(id: view.id, revision: view.revision,
                                                         action: .deliver(.fastForward, ready.head)))
            XCTFail("旧授权不应生效")
        } catch is WorkflowError {}
        guard case .stopped = await engine.handle(.prepareStop(UUID(), upgrade: false)) else { return XCTFail() }
        XCTAssertEqual(try f.git(["rev-parse", "HEAD"]), upstream)
    }

    func testLocalBranchBehindApprovedBaseRequiresSyncBeforeFastForward() async throws {
        let f = try Fixture()
        try f.git(["commit", "--allow-empty", "-qm", "approved base"])
        let ready = try Ready(fixture: f)
        try f.git(["switch", "-qc", "ahead"])
        try f.git(["branch", "-f", "main", f.base])
        try f.git(["switch", "-q", "main"])
        let engine = try ready.engine()
        let blocked = try await ready.deliver(engine)
        XCTAssertEqual(blocked.phase, .blocked)
        XCTAssertTrue(blocked.detail.contains("落后"), blocked.detail)
        XCTAssertTrue(blocked.detail.contains(String(ready.head.base.prefix(12))), blocked.detail)
        XCTAssertEqual(blocked.verified, ready.head)
        XCTAssertEqual(try f.git(["rev-parse", "main"]), f.base)
        try f.git(["merge", "--ff-only", "ahead"])
        _ = try await engine.accept(UUID(), .control(id: blocked.id, revision: blocked.revision, action: .resume))
        let resumed = await engine.records[blocked.id]?.view
        XCTAssertEqual(resumed?.phase, .ready)
        XCTAssertEqual(try f.git(["rev-parse", "main"]), ready.head.base)
        _ = try await engine.accept(UUID(), .control(id: blocked.id, revision: try XCTUnwrap(resumed?.revision),
                                                      action: .deliver(.fastForward, ready.head)))
        let delivered = try await ready.settled(engine)
        XCTAssertEqual(delivered.phase, .delivered, delivered.detail)
        XCTAssertEqual(try f.git(["rev-parse", "main"]), ready.head.candidate)
    }
}

private final class TestRemote: DeliveryRemote {
    var repository = "fixture/demo"
    var supportsMerge = true
    var state = DeliveryStatus(target: "")
    var requests: [DeliveryStep] = []
    var allowMerge = false
    var lostResponse: DeliveryStep?
    var hideReceipt = false
    var removeAfterPush = false
    var beforeApply: ((DeliveryStep, VerifiedHead, Int?) throws -> Void)?

    var fetchObject: ((String) throws -> Void)?
    func fetch(_ oid: String) throws {
        guard let fetchObject else { throw WorkflowError("未提供远端对象") }
        try fetchObject(oid)
    }
    func status() throws -> DeliveryStatus {
        if hideReceipt && !requests.isEmpty && requests.last == lostResponse { throw WorkflowError("连接中断") }
        defer { if removeAfterPush && requests.last == .push { state.source = nil } }
        return state
    }

    func apply(_ step: DeliveryStep, head: VerifiedHead, pull: Int?) throws {
        requests.append(step)
        try beforeApply?(step, head, pull)
        switch step {
        case .push: state.source = head.candidate
        case .create, .merge:
            if step == .merge { XCTAssertEqual(pull, 17) }
            state.pull = DeliveryPull(number: 17, url: "https://github.com/fixture/demo/pull/17",
                                      head: head.candidate, merged: step == .merge)
            state.issueClosed = step == .merge
        case .fastForward: XCTFail("远端不应快进本地仓库")
        }
        if step == lostResponse { throw WorkflowError("回执丢失") }
    }

    func requireMergeApproval(_ pull: DeliveryPull, head: VerifiedHead) throws {
        guard allowMerge else { throw WorkflowError("独立 PR 审查不满足") }
    }
}

private extension WorkflowEngine {
    func submitBoth(_ first: VerifiedHead, _ second: VerifiedHead) throws -> Int {
        for head in [first, second] {
            _ = try accept(UUID(), .control(id: head.runID, revision: 1, action: .deliver(.fastForward, head)))
        }
        return active.count
    }

    func dispatch(_ head: VerifiedHead, kind: DeliveryKind, remote: TestRemote) async throws {
        let id = head.runID
        let revision = try XCTUnwrap(records[id]?.view.revision)
        _ = try accept(UUID(), .control(id: id, revision: revision, action: .deliver(kind, head)))
        let job = Execution(deadline: Date().addingTimeInterval(90))
        active[id] = job
        defer { active[id] = nil }
        let run = try current(id, job).view
        try await publish(run, job: job, remote: remote)
    }
}

extension DeliveryTests {
    func testRejectedPushRequiresAnExplicitRefusalAndFreshAuthorization() async throws {
        let remote = TestRemote()
        let ready = try Ready(remote: remote)
        let target = ready.git.deliveryBranch
        let url = "https://github.com/" + remote.repository
        func refused(_ result: String, branch: String, diagnostic: String = "") -> Bool {
            let line = "To \(url).git\n!\t\(ready.head.candidate):refs/heads/\(branch)\t\(result)\nDone\n"
            let output = Execution.Output(code: 1, data: Data(line.utf8), diagnostic: diagnostic)
            return GitHubDelivery.rejectedPush(output, branch: target, url: url)
        }
        XCTAssertTrue(refused("[remote rejected] (pre-receive hook declined)", branch: target))
        XCTAssertFalse(refused("[remote rejected] (pre-receive hook declined)", branch: "other"))
        XCTAssertFalse(refused("[remote failure] (remote failed to report status)", branch: target))
        XCTAssertFalse(refused("connection lost", branch: target, diagnostic: "remote: HTTP 403"))
        XCTAssertTrue(refused("denied", branch: target,
                              diagnostic: "fatal: unable to access '\(url).git/': The requested URL returned error: 403"))
        remote.beforeApply = { [weak remote] step, _, _ in
            if step == .push {
                remote?.state.target = String(repeating: "a", count: 40)
                throw DeliveryRejection(reason: "拒绝推送")
            }
        }
        do {
            let engine = try ready.engine(capacity: 0)
            try await engine.dispatch(ready.head, kind: .pullRequest, remote: remote)
            XCTFail("被拒绝的推送不能当成成功")
        } catch is WorkflowError {}
        let engine = try WorkflowEngine(root: ready.root, harness: RefuseHarness(), capacity: 0)
        let id = ready.head.runID
        let blocked = await engine.records[id]
        XCTAssertEqual(blocked?.uncertainDelivery, false)
        XCTAssertNil(blocked?.confirmedStep)
        _ = try await engine.accept(UUID(), .control(id: id, revision: try XCTUnwrap(blocked?.view.revision), action: .resume))
        XCTAssertEqual(remote.requests, [.push])
        remote.beforeApply = nil
        remote.state.target = ready.head.base
        try await engine.dispatch(ready.head, kind: .pullRequest, remote: remote)
        XCTAssertEqual(remote.requests, [.push, .push, .create])
        let delivered = await engine.records[id]?.view
        XCTAssertEqual(delivered?.phase, .delivered)
    }

    func testRejectedPRCanBeSettledEvenAfterRestartButUnknownResponsesStayLocked() async throws {
        for (response, rejected, advanced) in [("HTTP/2.0 403 Forbidden", true, true),
                                               ("HTTP/1.1 422 Unprocessable Entity", true, false),
                                               ("HTTP/2.0 503 Unavailable", false, true),
                                               ("timeout after POST", false, false)] {
            let remote = TestRemote()
            let ready = try Ready(remote: remote)
            let cli = ready.git.root.appendingPathComponent("gh-refusal")
            try Data("#!/bin/sh\n[ \"$5\" = POST ] || exit 11\necho '\(response)'\nexit 1\n".utf8).write(to: cli)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
            let api = GitHubDelivery(git: ready.git, repository: remote.repository, cli: cli.path,
                                     reviewer: nil, summary: "synthetic")
            remote.beforeApply = { step, head, pull in
                if step == .create { try api.apply(step, head: head, pull: pull) }
            }
            remote.lostResponse = .create
            remote.hideReceipt = true
            do {
                let engine = try ready.engine(capacity: 0)
                try await engine.dispatch(ready.head, kind: .pullRequest, remote: remote)
                XCTFail("未读到创建结果")
            } catch is WorkflowError {}
            let engine = try WorkflowEngine(root: ready.root, harness: RefuseHarness(), capacity: 0)
            let id = ready.head.runID
            let pending = await engine.records[id]
            XCTAssertEqual(pending?.uncertainDelivery, true)
            if advanced {
                try ready.fixture.git(["commit", "--allow-empty", "-qm", "advance after failed POST"])
                remote.state.target = try ready.fixture.git(["rev-parse", "HEAD"])
            }
            remote.hideReceipt = false
            do {
                try await engine.reconcileDelivery(id, remote: remote)
                XCTAssertTrue(rejected)
            } catch { XCTAssertFalse(rejected, response) }
            let settled = await engine.records[id]
            XCTAssertEqual(settled?.uncertainDelivery, !rejected, response)
            XCTAssertEqual(settled?.confirmedStep, .push)
            let cancel = WorkflowCommand.control(id: id, revision: try XCTUnwrap(settled?.view.revision), action: .cancel)
            if case .receipt = await engine.handle(.send(UUID(), cancel)) {
                XCTAssertTrue(rejected)
            } else { XCTAssertFalse(rejected) }
            XCTAssertEqual(remote.requests, [.push, .create])
        }
    }

    func testRefusalCannotClearConflictingRemoteEvidence() throws {
        let ready = try Ready(remote: TestRemote())
        let binding = try XCTUnwrap(ready.record.binding)
        let rejection = DeliveryRejection(reason: "拒绝")
        let advanced = String(repeating: "b", count: 40)
        let push = DeliveryIntent(binding: binding, kind: .pullRequest, step: .push, pull: nil, rejection: rejection)
        let create = DeliveryIntent(binding: binding, kind: .pullRequest, step: .create, pull: nil, rejection: rejection)
        var status = DeliveryStatus(target: advanced, source: advanced)
        XCTAssertNil(push.confirmedNotApplied(status))
        XCTAssertNil(create.confirmedNotApplied(status))
        status.pull = DeliveryPull(number: 17, url: "https://github.com/fixture/demo/pull/17",
                                   head: ready.head.candidate, merged: false)
        status.source = nil
        XCTAssertNil(push.confirmedNotApplied(status))
        status.source = ready.head.candidate
        XCTAssertNil(create.confirmedNotApplied(status))
    }

    func testConfirmedPushCannotBeReplayedAfterRestartEvenWhenRemoteBranchDisappears() async throws {
        let remote = TestRemote()
        remote.removeAfterPush = true
        let ready = try Ready(remote: remote)
        let id = ready.head.runID
        do {
            let engine = try ready.engine(capacity: 0)
            try await engine.dispatch(ready.head, kind: .pullRequest, remote: remote)
            XCTFail("已确认的来源分支丢失")
        } catch is WorkflowError {}
        XCTAssertEqual(remote.requests, [.push])
        let restored = try WorkflowEngine(root: ready.root, harness: RefuseHarness(), capacity: 0)
        let saved = await restored.records[id]
        XCTAssertEqual(saved?.confirmedStep, .push)
        XCTAssertEqual(saved?.view.phase, .blocked)
        _ = try await restored.accept(UUID(), .control(id: id, revision: try XCTUnwrap(saved?.view.revision), action: .resume))
        do {
            try await restored.dispatch(ready.head, kind: .pullRequest, remote: remote)
            XCTFail("不得重复发送 push")
        } catch is WorkflowError {}
        XCTAssertEqual(remote.requests, [.push])
    }

    func testLostResponseDoesNotDuplicatePRorEscalateToMerge() async throws {
        let remote = TestRemote()
        remote.lostResponse = .create
        remote.allowMerge = true
        let ready = try Ready(remote: remote)
        let engine = try ready.engine(capacity: 0)
        try await engine.dispatch(ready.head, kind: .pullRequest, remote: remote)
        let result = await engine.records[ready.head.runID]
        XCTAssertEqual(result?.view.phase, .delivered)
        XCTAssertEqual(result?.view.published, "https://github.com/fixture/demo/pull/17")
        XCTAssertEqual(remote.requests, [.push, .create])
        XCTAssertEqual(try ready.fixture.git(["rev-parse", "HEAD"]), ready.head.base)
        XCTAssertThrowsError(try ready.fixture.git(["cat-file", "-e", ready.head.candidate]))
    }

    func testInterruptedMergeOnlyReconcilesOnRestart() async throws {
        let remote = TestRemote()
        remote.allowMerge = true
        remote.lostResponse = .merge
        remote.hideReceipt = true
        let ready = try Ready(remote: remote)
        let id = ready.head.runID
        do {
            let engine = try ready.engine(capacity: 0)
            try await engine.dispatch(ready.head, kind: .mergePullRequest, remote: remote)
            XCTFail("未知结果不能当成成功")
        } catch is WorkflowError {}
        let resumed = try WorkflowEngine(root: ready.root, harness: RefuseHarness())
        let blocked = await resumed.records[id]
        XCTAssertEqual(blocked?.view.phase, .blocked)
        XCTAssertEqual(blocked?.uncertainDelivery, true)
        XCTAssertEqual(blocked?.view.published, "https://github.com/fixture/demo/pull/17")
        do {
            _ = try await resumed.accept(UUID(), .control(id: id, revision: blocked?.view.revision ?? 0, action: .resume))
            XCTFail("不能跳过对账")
        } catch is WorkflowError {}
        remote.hideReceipt = false
        remote.state.issueClosed = false
        do {
            try await resumed.reconcileDelivery(id, remote: remote)
            XCTFail("必须核对 Issue 已关闭")
        } catch is WorkflowError {}
        remote.state.issueClosed = true
        try await resumed.reconcileDelivery(id, remote: remote)
        try await resumed.reconcileDelivery(id, remote: remote)
        let result = await resumed.records[id]
        XCTAssertEqual(result?.view.phase, .delivered)
        XCTAssertEqual(result?.uncertainDelivery, false)
        XCTAssertEqual(remote.requests, [.push, .create, .merge])
    }

    func testCandidateReviewCannotAuthorizePRMerge() async throws {
        let remote = TestRemote()
        let ready = try Ready(remote: remote)
        let engine = try ready.engine(capacity: 0)
        do {
            try await engine.dispatch(ready.head, kind: .mergePullRequest, remote: remote)
            XCTFail("没有独立 PR 审查")
        } catch is WorkflowError {}
        XCTAssertEqual(remote.requests, [.push, .create])
        let record = await engine.records[ready.head.runID]
        XCTAssertEqual(record?.view.published, "https://github.com/fixture/demo/pull/17")
        XCTAssertEqual(record?.uncertainDelivery, false)
    }

    func testChangedRepositoryRejectsApprovedHeadBeforePush() async throws {
        let remote = TestRemote()
        let ready = try Ready(remote: remote)
        remote.repository = "fixture/other"
        let engine = try ready.engine(capacity: 0)
        do {
            try await engine.dispatch(ready.head, kind: .pullRequest, remote: remote)
            XCTFail("仓库变化后须重新确认")
        } catch is WorkflowError {}
        XCTAssertTrue(remote.requests.isEmpty)
    }

    func testOnlyCanonicalGitHubOriginIsAccepted() {
        for url in ["git@github.com:fixture/demo.git", "https://github.com/fixture/demo", "ssh://git@github.com/fixture/demo.git"] {
            XCTAssertEqual(GitHubDelivery.project(url), "fixture/demo")
        }
        for url in ["https://github.com.example/a/b", "https://github.com/a/b\n", "git@github.com:a/../c",
                    "https://account@github.com/a/b", "https://github.com/a/b?other", "file:///demo"] {
            XCTAssertNil(GitHubDelivery.project(url))
        }
    }
}

extension DeliveryTests {
    func testMergeRequiresCurrentBaseAndHeadApprovalAndEveryCheck() {
        let head = VerifiedHead(runID: UUID(), epoch: 1, base: "base", candidate: "candidate",
                                planID: "plan", evidenceDigest: "proof", reviewID: UUID())
        let success = GitHubDelivery.MergeStatus.Check(status: "COMPLETED", conclusion: "SUCCESS", state: nil)
        func allowed(_ checks: [GitHubDelivery.MergeStatus.Check], base: String = "base",
                     candidate: String = "candidate", decision: String = "APPROVED") -> Bool {
            GitHubDelivery.MergeStatus(baseRefOid: base, headRefOid: candidate, isDraft: false,
                                       mergeStateStatus: "CLEAN", mergeable: "MERGEABLE",
                                       reviewDecision: decision, statusCheckRollup: checks).permits(head)
        }
        XCTAssertTrue(allowed([success, .init(status: nil, conclusion: nil, state: "SUCCESS")]))
        XCTAssertFalse(allowed([]))
        XCTAssertFalse(allowed([success], base: "moved"))
        XCTAssertFalse(allowed([success], candidate: "stale"))
        XCTAssertFalse(allowed([success], decision: "REVIEW_REQUIRED"))
        XCTAssertFalse(allowed([success, .init(status: "COMPLETED", conclusion: "FAILURE", state: nil)]))
        XCTAssertFalse(allowed([success, .init(status: "IN_PROGRESS", conclusion: nil, state: nil)]))
    }

    func testReplacedApprovalEvidenceIsRejectedBeforeDelivery() async throws {
        var ready = try Ready()
        let head = ready.head
        ready.record.view.verified = VerifiedHead(runID: head.runID, epoch: head.epoch, base: head.base,
                                                  candidate: head.candidate, planID: head.planID,
                                                  evidenceDigest: digest(Data("other".utf8)), reviewID: head.reviewID)
        let engine = try ready.engine()
        do {
            _ = try await engine.accept(UUID(), .control(id: head.runID, revision: 1, action: .deliver(.fastForward, head)))
            XCTFail("旧授权不能复用")
        } catch is WorkflowError {}
        let changed = try XCTUnwrap(ready.record.view.verified)
        _ = try await engine.accept(UUID(), .control(id: head.runID, revision: 1, action: .deliver(.fastForward, changed)))
        for _ in 0..<2_000 {
            if await engine.records[head.runID]?.view.phase != .delivering { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let record = await engine.records[head.runID]
        XCTAssertEqual(record?.view.phase, .blocked)
        XCTAssertEqual(try ready.fixture.git(["rev-parse", "main"]), head.base)
    }

    func testReferenceLockFailureLeavesFilesAndIndexAlone() async throws {
        let ready = try Ready()
        let f = ready.fixture
        try Data().write(to: f.repo.appendingPathComponent(".git/refs/heads/main.lock"), options: .withoutOverwriting)
        let engine = try ready.engine()
        let view = try await ready.deliver(engine)
        XCTAssertEqual(view.phase, .blocked)
        XCTAssertEqual(try f.git(["status", "--porcelain"]), "")
        XCTAssertEqual(try f.git(["rev-parse", "HEAD"]), ready.head.base)
        XCTAssertEqual(try String(contentsOf: f.repo.appendingPathComponent("task.py")), "value = 0\n")
    }
}

extension DeliveryTests {
    func testGitHubRequestsPinIssueAndApprovedHead() throws {
        struct Reviewer: IndependentPullReviewer {
            var oid: String
            func latestReview(repository: String, pull: Int) throws -> PullReviewReceipt {
                PullReviewReceipt(repository: repository.uppercased(), number: pull, sha: oid, model: "gpt-6.3-astra",
                                  effort: "xhigh", round: 3, approved: true)
            }
        }
        let ready = try Ready(remote: TestRemote())
        let git = ready.git
        let summary = try git.pullSummary(ready.head, passedCases: 3)
        XCTAssertThrowsError(try git.pullSummary(ready.head, passedCases: 0))
        let cli = git.root.appendingPathComponent("gh-mock")
        let script = """
        #!/bin/sh
        set -eu
        printf '%s\\n' "$@" >> requests
        case "$*" in
          *branches/main/protection*)
            echo '{"required_status_checks":{"strict":true,"contexts":["ci"]},"enforce_admins":{"enabled":true}}' ;;
          'pr view '*)
            echo '{"baseRefOid":"base","headRefOid":"candidate","isDraft":false,"mergeStateStatus":"CLEAN","mergeable":"MERGEABLE","reviewDecision":"APPROVED","statusCheckRollup":[{"state":"SUCCESS"}]}' ;;
        esac
        """
        XCTAssertTrue(FileManager.default.createFile(atPath: cli.path, contents: Data(script.utf8),
                                                     attributes: [.posixPermissions: 0o700]))
        let head = VerifiedHead(runID: git.runID, epoch: 0, base: "base", candidate: "candidate",
                                planID: "plan", evidenceDigest: "proof", reviewID: UUID())
        let pull = DeliveryPull(number: 17, url: "https://github.com/fixture/demo/pull/17", head: head.candidate, merged: false)
        func api(_ oid: String) -> GitHubDelivery {
            GitHubDelivery(git: git, repository: "fixture/demo", cli: cli.path, reviewer: Reviewer(oid: oid), summary: summary)
        }
        let client = api(head.candidate)
        XCTAssertThrowsError(try api("stale").requireMergeApproval(pull, head: head))
        try client.apply(.create, head: ready.head, pull: nil)
        try client.requireMergeApproval(pull, head: head)
        try client.apply(.merge, head: head, pull: pull.number)
        let requests = try String(contentsOf: git.root.appendingPathComponent("requests"))
        XCTAssertTrue(requests.contains("head=fix/issue-7/" + git.runID.uuidString.lowercased()))
        XCTAssertTrue(requests.contains("base=main\n"))
        XCTAssertTrue(requests.contains("body=Closes #7\n"))
        XCTAssertTrue(requests.contains("1 file changed"))
        XCTAssertTrue(requests.contains("宿主验证通过 3 项"))
        XCTAssertFalse(requests.contains(ready.fixture.card.goal))
        XCTAssertTrue(requests.contains("PUT\nrepos/fixture/demo/pulls/17/merge\n-f\nsha=candidate\n"))
    }
}
