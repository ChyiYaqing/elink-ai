import XCTest
import HarnessKit
import WorkflowProtocol
@testable import ElinkWorkflowService

final class EngineTests: XCTestCase {
    func testResumeReplansAfterAZeroHitBaseline() async throws {
        let f = try Fixture()
        try f.requireSandbox()
        let harness = FakeHarness()
        harness.scenario = .wrongFirstPlan
        var card = WorkflowCard(repository: f.repo.path, branch: "main", goal: f.card.goal, paths: ["task.py"],
                                agents: [Seat(.codex)], planner: f.card.planner, reviewer: f.card.reviewer)
        card.authorizeModels = true
        let engine = try WorkflowEngine(root: f.root.appendingPathComponent("service"), harness: harness)
        let id = try await engine.accept(UUID(), .enqueue(card))
        let blocked = try await waitFor(id, engine, until: [.blocked, .ready])
        XCTAssertEqual(blocked.phase, .blocked)
        XCTAssertEqual(blocked.round, 0)
        let plan = await engine.records[id]?.plan
        XCTAssertNil(plan)
        _ = try await engine.accept(UUID(), .control(id: id, revision: blocked.revision, action: .resume))
        let ready = try await waitFor(id, engine, until: [.blocked, .ready])
        XCTAssertEqual(ready.phase, .ready, ready.detail)
        XCTAssertEqual(harness.events, [.plan, .plan, .implement, .review, .review])
    }

    func testApprovedCallsCompeteForSlotsByPriorityThenAge() async throws {
        let f = try Fixture()
        let harness = FakeHarness()
        harness.scenario = .holdPlanning
        let engine = try WorkflowEngine(root: f.root.appendingPathComponent("service"), harness: harness, capacity: 1)
        var waiting: [WorkflowRun] = []
        for priority in [0, 0, 9, 9, 4] {
            var card = f.card
            card.priority = priority
            let id = try await engine.accept(UUID(), .enqueue(card))
            waiting.append(try await waitFor(id, engine, until: [.waitingPermission]))
        }
        for run in waiting {
            let request = try XCTUnwrap(run.permission)
            let approve = WorkflowAction.decidePermission(id: request.id, digest: request.digest, decision: .allowOnce)
            _ = try await engine.accept(UUID(), .control(id: run.id, revision: run.revision, action: approve))
        }
        // 第一个授权已占住唯一的槽。释放后两个同优先级的任务应按创建顺序启动。
        for index in [0, 2, 3, 4, 1] {
            var started: WorkflowRun?
            for _ in 0..<300 {
                started = await engine.records.values.map(\.view).first { $0.calls == 1 && $0.phase.running }
                if started != nil { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            let run = try XCTUnwrap(started)
            XCTAssertEqual(run.id, waiting[index].id)
            _ = try await engine.accept(UUID(), .control(id: run.id, revision: run.revision, action: .cancel))
        }
        await engine.terminate()
    }

    func testCandidateThatRegressesAPassingCaseCanRetry() async throws {
        try await assertRegressionRetries(plan: Fixture.plan, guardBody: """
                self.assertFalse(getattr(task, "regression", False))
        """)
    }

    func testPytestSubtestRegressionCanRetry() async throws {
        let plan = CheckPlan(criteria: "value is one", checks: [
            .init(tool: .pytest, directory: ".", selector: "test_goal.py", expected: "test_value")
        ], regression: nil)
        try await assertRegressionRetries(plan: plan, guardBody: """
                for n in (1, 2):
                    with self.subTest(n=n):
                        self.assertFalse(getattr(task, "regression", False))
        """)
    }

    private func assertRegressionRetries(plan: CheckPlan, guardBody: String) async throws {
        let f = try Fixture()
        try f.requireSandbox()
        let test = Fixture.test + """

            def test_guard(self):
                import task
        \(guardBody)
        """
        try Data(test.utf8).write(to: f.repo.appendingPathComponent("test_goal.py"))
        try f.git(["commit", "-qam", "preserve existing behavior"])
        var card = WorkflowCard(repository: f.repo.path, branch: "main", goal: f.card.goal, paths: ["task.py"],
                                agents: [Seat(.codex)], planner: f.card.planner, reviewer: f.card.reviewer)
        card.rounds = 2
        card.authorizeModels = true
        let harness = FakeHarness()
        harness.plan = plan
        harness.firstSource = "value = 1\nregression = True\n"
        let engine = try WorkflowEngine(root: f.root.appendingPathComponent("service"), harness: harness)
        let id = try await engine.accept(UUID(), .enqueue(card))
        let run = try await waitFor(id, engine, until: [.blocked, .ready, .exhausted])
        if run.detail.contains("缺少 pytest") { throw XCTSkip(run.detail) }
        XCTAssertEqual(run.phase, .ready, run.detail)
        XCTAssertEqual(harness.events.filter { $0 == .implement }.count, 2)
        XCTAssertEqual(run.attempts.map(\.passed), [false, true])
        XCTAssertTrue(run.attempts.first?.summary.contains("test_guard") == true)
        XCTAssertEqual(try f.git(["status", "--porcelain"]), "")
    }

    func testInvalidatedDependencyCannotBeQueuedOrWaitForever() async throws {
        for phase in [WorkflowPhase.cancelled, .exhausted] {
            let f = try Fixture()
            let engine = try WorkflowEngine(root: f.root.appendingPathComponent("service"), capacity: 0)
            let first = try await engine.accept(UUID(), .enqueue(f.card))
            var card = f.card
            card.dependsOn = [first]
            let child = try await engine.accept(UUID(), .enqueue(card))
            try await engine.update(first) { $0.view.phase = phase }
            await engine.tick()
            let state = await engine.records[child]?.view
            XCTAssertEqual(state?.phase, .blocked)
            XCTAssertEqual(state?.calls, 0)
            var next = f.card
            next.dependsOn = [first]
            guard case let .failed(message) = await engine.handle(.send(UUID(), .enqueue(next))) else {
                return XCTFail("不应接受失效依赖")
            }
            XCTAssertTrue(message.contains("前置任务"))
        }
    }

    func testOnlyBusinessErrorsInChangedCandidateCodeConsumeAnotherRound() async throws {
        for (operation, subtests) in [("return max([])", false), ("raise FileNotFoundError()", false),
                                      ("raise ImportError()", false), ("return max([])", true),
                                      ("raise FileNotFoundError()", true)] {
            let f = try Fixture()
            try f.requireSandbox()
            if subtests {
                let test = Fixture.test.replacingOccurrences(of: "self.assertEqual(value, 1)",
                    with: "for n in (1, 2):\n            with self.subTest(n=n):\n                self.assertEqual(value, 1)")
                try Data(test.utf8).write(to: f.repo.appendingPathComponent("test_goal.py"))
                try f.git(["commit", "-qam", "repeat the check in subtests"])
            }
            var card = WorkflowCard(repository: f.repo.path, branch: "main", goal: f.card.goal, paths: ["task.py"],
                                    agents: [Seat(.codex)], planner: f.card.planner, reviewer: f.card.reviewer)
            card.authorizeModels = true
            let harness = FakeHarness()
            harness.firstSource = """
            class Value:
                def __eq__(self, other):
                    \(operation)

            value = Value()
            """
            let engine = try WorkflowEngine(root: f.root.appendingPathComponent("service"), harness: harness)
            let id = try await engine.accept(UUID(), .enqueue(card))
            let run = try await waitFor(id, engine, until: [.blocked, .ready, .exhausted])
            let retry = operation == "return max([])"
            XCTAssertEqual(run.phase, retry ? .ready : .blocked, run.detail)
            XCTAssertEqual(harness.events.filter { $0 == .implement }.count, retry ? 2 : 1)
        }
    }

    func testStoreOneWriterReceiptReplayAndStalePermission() async throws {
        let f = try Fixture()
        let root = try f.root.directory("workflow")
        let engine = try WorkflowEngine(root: root, capacity: 0)
        XCTAssertThrowsError(try WorkflowStore(root: root))
        let command = UUID()
        let card = f.card
        let run = try await engine.accept(command, .enqueue(card))
        guard case .failed = await engine.handle(.receipt(command, digest: "different payload")) else {
            return XCTFail("回执摘要不一致")
        }
        let hash = try digest(encoded(WorkflowCommand.enqueue(card)))
        guard case let .receipt(recovered) = await engine.handle(.receipt(command, digest: hash)) else { return XCTFail() }
        XCTAssertEqual(recovered, run)
        let same = try await engine.accept(UUID(), .enqueue(card))
        XCTAssertEqual(same, run)
        var changed = card
        changed.rounds += 1
        for key in [command, UUID()] {
            do {
                _ = try await engine.accept(key, .enqueue(changed))
                XCTFail("conflicting payload accepted")
            } catch {}
        }
        let first = await engine.records[run]?.view
        let revision = try XCTUnwrap(first?.revision)
        let pause = WorkflowCommand.control(id: run, revision: revision, action: .pause)
        let key = UUID()
        _ = try await engine.accept(key, pause)
        _ = try await engine.accept(key, pause)
        do {
            _ = try await engine.accept(UUID(), pause)
            XCTFail("stale revision accepted")
        } catch {}
        guard case let .board(snapshot) = await engine.handle(.changes(nil)) else { return XCTFail() }
        XCTAssertTrue(snapshot.reset)
        XCTAssertEqual(snapshot.runs.map(\.phase), [.paused])
        guard case let .board(empty) = await engine.handle(.changes(snapshot.cursor)) else { return XCTFail() }
        XCTAssertFalse(empty.reset)
        XCTAssertEqual(empty.runs.count, 0)
        guard case let .board(reset) = await engine.handle(.changes(WorkflowCursor(store: UUID(), sequence: 1))) else {
            return XCTFail()
        }
        XCTAssertTrue(reset.reset)
        XCTAssertEqual(reset.runs.count, 1)
    }

    func testRestartAndStaleCallbacksNeverRestoreRunningOrWaiting() async throws {
        let f = try Fixture()
        let root = try f.root.directory("workflow")
        var record = Record(view: WorkflowRun(f.card))
        record.view.phase = .waitingPermission
        record.view.permission = PermissionRequest(id: UUID(), scope: "plan", digest: "d", expiresAt: Date().addingTimeInterval(30))
        let key = UUID()
        do {
            let db = try WorkflowStore(root: root)
            try db.save(record, receipt: (key, "payload"))
            XCTAssertThrowsError(try db.save(record))
            XCTAssertEqual(try db.load().count, 1)
        }
        let engine = try WorkflowEngine(root: root)
        guard case let .receipt(id) = await engine.handle(.receipt(key)) else { return XCTFail() }
        XCTAssertEqual(id, record.view.id)
        let current = await engine.records[record.view.id]
        XCTAssertNil(current?.view.permission)
        XCTAssertEqual(current?.view.phase, .blocked)
        XCTAssertEqual(current?.view.revision, 2)
        let old = try XCTUnwrap(record.view.permission)
        let stale = WorkflowCommand.control(id: record.view.id, revision: 2,
            action: .decidePermission(id: old.id, digest: old.digest, decision: .allowOnce))
        guard case .failed = await engine.handle(.send(UUID(), stale)) else { return XCTFail() }
        let cancel = WorkflowCommand.control(id: record.view.id, revision: 2, action: .cancel)
        _ = try await engine.accept(UUID(), cancel)
        guard case .failed = await engine.handle(.send(UUID(), cancel)) else { return XCTFail() }
        let state = await engine.records[record.view.id]
        XCTAssertEqual(state?.view.phase, .cancelled)
    }

    func testRestartReclaimsOnlyPrivateInvocationHomesForKnownRuns() throws {
        let f = try Fixture()
        let root = try f.root.directory("workflow")
        let run = WorkflowRun(f.card)
        try WorkflowStore(root: root).save(Record(view: run))
        let invocations = try root.directory(run.id.uuidString + "/invocations")
        let abandoned = try invocations.directory(UUID().uuidString)
        let other = try invocations.directory("unrelated")
        let redirected = invocations.appendingPathComponent(UUID().uuidString)
        let original = f.repo.appendingPathComponent("task.py")
        try FileManager.default.createSymbolicLink(at: redirected, withDestinationURL: f.repo)
        try FileManager.default.createSymbolicLink(at: abandoned.appendingPathComponent("auth.json"), withDestinationURL: original)
        try Data("private".utf8).write(to: abandoned.appendingPathComponent("elink-input-123456"))
        _ = try WorkflowEngine(root: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: redirected.path))
        XCTAssertEqual(try String(contentsOf: original), "value = 0\n")
    }

    func testWaitingReleasesOnlyItsOwnSlotAndStopRevokesPendingCalls() async throws {
        let f = try Fixture()
        let probe = FakeHarness()
        let engine = try WorkflowEngine(root: f.root.appendingPathComponent("service"), harness: probe, capacity: 1)
        let id = try await engine.accept(UUID(), .enqueue(f.card))
        let first = try await waitFor(id, engine, until: [.waitingPermission])
        let other = try await engine.accept(UUID(), .enqueue(f.card))
        let second = try await waitFor(other, engine, until: [.waitingPermission])
        XCTAssertNotEqual(first.permission?.id, second.permission?.id)
        let permission = try XCTUnwrap(first.permission)
        let command = WorkflowCommand.control(id: id, revision: first.revision, action:
            .decidePermission(id: permission.id, digest: permission.digest, decision: .allowOnce))
        let commandID = UUID()
        _ = try await engine.accept(commandID, command)
        _ = try await engine.accept(commandID, command)
        for _ in 0..<100 {
            if await engine.records[id]?.plan != nil { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let stop = UUID()
        guard case .stopped = await engine.handle(.prepareStop(stop, upgrade: false)),
              case .stopped = await engine.handle(.prepareStop(stop, upgrade: false)),
              case .failed = await engine.handle(.prepareStop(stop, upgrade: true)),
              case .failed = await engine.handle(.send(UUID(), .enqueue(f.card))) else { return XCTFail() }
        let after = await engine.records[other]?.view
        XCTAssertEqual(after?.phase, .paused)
        XCTAssertNil(after?.permission)
        XCTAssertEqual(probe.events, [.plan])
        let active = await engine.active.count
        XCTAssertEqual(active, 0)
    }

    func testNoImplicitRetryAfterAllHarnessesFail() async throws {
        let f = try Fixture()
        try f.requireSandbox()
        var card = f.card
        card.authorizeModels = true
        let harness = FakeHarness()
        harness.scenario = .unavailable
        let engine = try WorkflowEngine(root: f.root.appendingPathComponent("service"), harness: harness)
        let id = try await engine.accept(UUID(), .enqueue(card))
        let run = try await waitFor(id, engine, until: [.blocked, .exhausted])
        XCTAssertEqual(run.phase, .blocked)
        XCTAssertEqual(run.round, 1)
        XCTAssertEqual(run.calls, 3)
        XCTAssertEqual(run.attempts.count, 2)
        XCTAssertNil(run.verified)
    }

    func testTerminationDuringReviewResumesArchivedImplementationAndKeepsRank() async throws {
        for review in [1, 3] {
            let f = try Fixture()
            try f.requireSandbox()
            let root = try f.root.directory("service")
            var card = WorkflowCard(repository: f.repo.path, branch: "main", goal: f.card.goal, paths: ["task.py"],
                                    agents: review == 1 ? [Seat(.codex)] : f.card.agents,
                                    planner: f.card.planner, reviewer: f.card.reviewer)
            card.authorizeModels = true
            card.rounds = 1
            let harness = FakeHarness()
            harness.scenario = .twoCandidates
            let reviewing = expectation(description: "独审已开始")
            harness.beforeReview = { number, execution in
                guard number == review else { return }
                reviewing.fulfill()
                while true {
                    try execution.check()
                    usleep(20_000)
                }
            }
            func interrupt() async throws -> UUID {
                let engine = try WorkflowEngine(root: root, harness: harness)
                let id = try await engine.accept(UUID(), .enqueue(card))
                await fulfillment(of: [reviewing], timeout: 40)
                await engine.terminate()
                return id
            }
            let id = try await interrupt()
            let engine = try WorkflowEngine(root: root, harness: harness)
            let blocked = try await waitFor(id, engine, until: [.blocked])
            let winner = try XCTUnwrap(blocked.attempts.first { $0.producer == "codex" }?.oid)
            _ = try await engine.accept(UUID(), .control(id: id, revision: blocked.revision, action: .resume))
            let run = try await waitFor(id, engine, until: [.ready, .blocked, .exhausted])
            XCTAssertEqual(run.phase, .ready, run.detail)
            XCTAssertEqual(run.verified?.candidate, winner)
            XCTAssertEqual(harness.events.filter { $0 == .implement }.count, card.agents.count)
            XCTAssertEqual(harness.events.filter { $0 == .review }.count, card.agents.count + 2)
        }
    }

    func testReviewerLoginRecoveryReusesBothCandidatesInTheSameRound() async throws {
        let f = try Fixture()
        try f.requireSandbox()
        var card = f.card
        card.authorizeModels = true
        let harness = FakeHarness()
        harness.scenario = .twoCandidates
        harness.beforeReview = { number, _ in
            if number <= 2 { throw WorkflowError("独审未登录") }
        }
        let engine = try WorkflowEngine(root: f.root.appendingPathComponent("service"), harness: harness)
        let id = try await engine.accept(UUID(), .enqueue(card))
        let blocked = try await waitFor(id, engine, until: [.blocked, .ready, .exhausted])
        XCTAssertEqual(blocked.phase, .blocked)
        XCTAssertTrue(blocked.detail.contains("独审未登录"))
        XCTAssertEqual(blocked.attempts.compactMap(\.oid).count, 2)
        _ = try await engine.accept(UUID(), .control(id: id, revision: blocked.revision, action: .resume))
        let run = try await waitFor(id, engine, until: [.ready, .blocked, .exhausted])
        XCTAssertEqual(run.phase, .ready, run.detail)
        XCTAssertEqual(run.round, 1)
        XCTAssertEqual(run.attempts.map(\.id), blocked.attempts.map(\.id))
        XCTAssertEqual(run.attempts.map(\.oid), blocked.attempts.map(\.oid))
        XCTAssertEqual(harness.events.filter { $0 == .implement }.count, 2)
    }

    func testPauseBeforeImplementationPermissionDoesNotConsumeTheOnlyRound() async throws {
        let f = try Fixture()
        try f.requireSandbox()
        let harness = FakeHarness()
        let engine = try WorkflowEngine(root: f.root.appendingPathComponent("service"), harness: harness)
        var card = f.card
        card.rounds = 1
        let id = try await engine.accept(UUID(), .enqueue(card))
        let planning = try await waitFor(id, engine, until: [.waitingPermission])
        let request = try XCTUnwrap(planning.permission)
        let allow = WorkflowAction.decidePermission(id: request.id, digest: request.digest, decision: .allowOnce)
        _ = try await engine.accept(UUID(), .control(id: id, revision: planning.revision, action: allow))
        let next = try await waitFor(id, engine, until: [.waitingPermission])
        XCTAssertTrue(next.permission?.scope.contains("implement") == true)
        _ = try await engine.accept(UUID(), .control(id: id, revision: next.revision, action: .pause))
        for _ in 0..<500 {
            if await engine.active[id] == nil { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let paused = try await waitFor(id, engine, until: [.paused])
        _ = try await engine.accept(UUID(), .control(id: id, revision: paused.revision, action: .resume))
        let resumed = try await waitFor(id, engine, until: [.waitingPermission, .exhausted, .blocked])
        XCTAssertEqual(resumed.phase, .waitingPermission, resumed.detail)
        XCTAssertTrue(resumed.permission?.scope.contains("implement") == true)
        XCTAssertNotEqual(resumed.permission?.id, next.permission?.id)
        XCTAssertEqual(harness.events, [.plan])
        XCTAssertEqual(resumed.round, 1)
        XCTAssertEqual(resumed.attempts.map(\.id), next.attempts.map(\.id))
        guard case .stopped = await engine.handle(.prepareStop(UUID(), upgrade: false)) else { return XCTFail() }
    }

    func testRestartBetweenArchiveAndDatabaseWriteDoesNotRepeatTheImplementation() async throws {
        for answered in [true, false] {
            let f = try Fixture()
            try f.requireSandbox()
            let root = try f.root.directory("service")
            var card = WorkflowCard(repository: f.repo.path, branch: "main", goal: f.card.goal, paths: ["task.py"],
                                    agents: [Seat(.codex)], planner: Seat(.agy), reviewer: Seat(.grok))
            card.rounds = 1
            card.authorizeModels = true
            var run = WorkflowRun(card)
            let attempt = AttemptView(id: UUID(), epoch: 0, round: 1, producer: "codex")
            run.phase = .racing
            run.round = 1
            run.base = f.base
            run.checkpoint = f.base
            run.attempts = [attempt]
            let git = GitWorkspace(root: root, run: run, execution: f.execution)
            try git.prepare(base: f.base)
            let oid = try git.withTree(f.base) { tree in
                try Data("value = 1\n".utf8).write(to: tree.appendingPathComponent("task.py"))
                return try git.archive(tree, parent: f.base, id: attempt.id)
            }
            let work = SeatWork(index: 0, step: answered ? .answered : .executing)
            let record = Record(view: run, plan: Fixture.plan, roundWork: [attempt.id: work], archived: [0: f.base])
            try WorkflowStore(root: root).save(record)
            let harness = FakeHarness()
            let engine = try WorkflowEngine(root: root, harness: harness)
            _ = try await engine.accept(UUID(), .control(id: run.id, revision: 2, action: .resume))
            let result = try await waitFor(run.id, engine, until: [.blocked, .ready, .exhausted])
            XCTAssertEqual(result.attempts.first?.oid, oid)
            XCTAssertEqual(result.phase, answered ? .ready : .blocked, result.detail)
            XCTAssertEqual(result.verified?.candidate, answered ? oid : nil)
            XCTAssertEqual(harness.events, answered ? [.review, .review] : [])
            guard case .chunk = await engine.handle(.read(run.id, revision: result.revision, .diff(attempt.id), offset: 0))
            else { return XCTFail("已归档的候选必须能查看差异") }
        }
    }

    func testEarlyStopRetriesFromCleanBaseAndSimplerChangeWins() async throws {
        let f = try Fixture()
        try f.requireSandbox()
        var card = f.card
        card.authorizeModels = true
        let harness = FakeHarness()
        harness.scenario = .earlyStop
        let engine = try WorkflowEngine(root: f.root.appendingPathComponent("service"), harness: harness)
        let id = try await engine.accept(UUID(), .enqueue(card))
        let run = try await waitFor(id, engine, until: [.ready, .blocked, .exhausted])
        XCTAssertEqual(run.phase, .ready, run.detail)
        XCTAssertEqual(run.round, 2)
        XCTAssertEqual(run.attempts.count, 4)
        XCTAssertTrue(run.attempts.prefix(2).allSatisfy { !$0.passed && $0.oid == f.base })
        XCTAssertTrue(run.attempts.suffix(2).allSatisfy { $0.passed })
        let best = run.attempts.first { $0.oid == run.verified?.candidate }
        XCTAssertEqual(best?.producer, "codex")
        XCTAssertEqual(try f.git(["rev-parse", "main"]), f.base)
    }

    func testFinalRejectionTriesTheNextVerifiedCandidateWithoutPublishingTheFirst() async throws {
        let f = try Fixture()
        try f.requireSandbox()
        var card = f.card
        card.authorizeModels = true
        let harness = FakeHarness()
        harness.scenario = .secondChoice
        let engine = try WorkflowEngine(root: f.root.appendingPathComponent("service"), harness: harness)
        let id = try await engine.accept(UUID(), .enqueue(card))
        let run = try await waitFor(id, engine, until: [.ready, .blocked, .exhausted])
        XCTAssertEqual(run.phase, .ready, run.detail)
        XCTAssertEqual(run.round, 1)
        XCTAssertTrue(run.attempts[1].summary.contains("second review"))
        XCTAssertFalse(run.attempts[1].passed)
        let git = GitWorkspace(root: f.root.appendingPathComponent("service"), run: run, execution: f.execution)
        XCTAssertEqual(try git.resolve(git.prefix + "best"), run.attempts[0].oid)
        XCTAssertEqual(run.verified?.candidate, run.attempts[0].oid)
        XCTAssertEqual(try f.git(["rev-parse", "main"]), f.base)
    }

    func testChangedTestEntryOrBinaryCannotReachTheReviewer() async throws {
        let f = try Fixture()
        try f.requireSandbox()
        var card = WorkflowCard(repository: f.repo.path, branch: "main", goal: f.card.goal, paths: ["."],
                                agents: f.card.agents, planner: f.card.planner, reviewer: f.card.reviewer)
        card.authorizeModels = true
        card.rounds = 1
        let harness = FakeHarness()
        harness.scenario = .badEntry
        let engine = try WorkflowEngine(root: f.root.appendingPathComponent("service"), harness: harness)
        let id = try await engine.accept(UUID(), .enqueue(card))
        let run = try await waitFor(id, engine, until: [.ready, .blocked, .exhausted])
        XCTAssertNil(run.verified)
        XCTAssertEqual(run.checkpoint, f.base)
        XCTAssertTrue(run.attempts.allSatisfy { !$0.passed && $0.oid != nil })
        XCTAssertFalse(harness.events.contains(.review))
    }

    func testPermissionSurvivesReconnectAndResumeDoesNotGrant() async throws {
        let f = try Fixture()
        let probe = FakeHarness()
        let engine = try WorkflowEngine(root: f.root.appendingPathComponent("service"), harness: probe)
        let id = try await engine.accept(UUID(), .enqueue(f.card))
        let run = try await waitFor(id, engine, until: [.waitingPermission])
        let pending = try XCTUnwrap(run.permission)
        XCTAssertTrue(probe.events.isEmpty)
        for action in [WorkflowAction.resume,
                       .decidePermission(id: pending.id, digest: "wrong", decision: .allowOnce),
                       .decidePermission(id: UUID(), digest: pending.digest, decision: .allowOnce)] {
            do {
                _ = try await engine.accept(UUID(), .control(id: id, revision: run.revision, action: action))
                XCTFail("granted without matching permission")
            } catch {}
        }
        let decision = WorkflowCommand.control(id: id, revision: run.revision,
            action: .decidePermission(id: pending.id, digest: pending.digest, decision: .deny))
        let key = UUID()
        _ = try await engine.accept(key, decision)
        _ = try await engine.accept(key, decision)
        let blocked = try await waitFor(id, engine, until: [.blocked])
        XCTAssertNil(blocked.permission)
        XCTAssertTrue(probe.events.isEmpty)
    }

    func testRunRealGitAndHostWithIndependentReviewAndFreshEvidence() async throws {
        let f = try Fixture()
        try f.requireSandbox()
        var card = f.card
        card.authorizeModels = true
        let harness = FakeHarness()
        let engine = try WorkflowEngine(root: f.root.appendingPathComponent("service"), harness: harness)
        let id = try await engine.accept(UUID(), .enqueue(card))
        let run = try await waitFor(id, engine, until: [.ready, .blocked, .exhausted])
        XCTAssertEqual(run.phase, .ready, run.detail + run.attempts.map(\.summary).joined())
        let head = try XCTUnwrap(run.verified)
        XCTAssertEqual(head.base, f.base)
        XCTAssertEqual(run.checkpoint, head.candidate)
        XCTAssertEqual(run.attempts.count, 2)
        XCTAssertEqual(run.attempts.filter(\.passed).count, 1)
        XCTAssertEqual(run.attempts.first(where: \.passed)?.producer, "codex")
        XCTAssertEqual(harness.events.filter { $0 == .review }.count, 2)
        XCTAssertEqual(harness.paths.count, Set(harness.paths).count)
        guard case let .chunk(diff, _) = await engine.handle(.read(id, revision: run.revision, .diff(nil), offset: 0)) else {
            return XCTFail()
        }
        XCTAssertTrue(String(decoding: diff, as: UTF8.self).contains("+value = 1"))
        XCTAssertEqual(try f.git(["rev-parse", "HEAD"]), f.base)
        XCTAssertEqual(try f.git(["status", "--porcelain"]), "")
    }

    func testLegionRunsAllFourCLIAdaptersConcurrentlyWithSyntheticAccounts() async throws {
        let f = try Fixture()
        try f.requireSandbox()
        let root = try f.root.directory("service")
        let harness = try SyntheticCLIs(root: f.root)
        let engine = try WorkflowEngine(root: root, harness: harness)
        var card = WorkflowCard(repository: f.repo.path, branch: "main", goal: f.card.goal, paths: ["task.py"],
                                agents: HarnessID.allCases.map { Seat($0) }, planner: Seat(.agy), reviewer: Seat(.grok))
        card.authorizeModels = true
        card.rounds = 1
        let id = try await engine.accept(UUID(), .enqueue(card))
        let run = try await waitFor(id, engine, until: [.ready, .blocked, .exhausted])
        XCTAssertEqual(run.phase, .ready, run.detail + run.attempts.map(\.summary).joined())
        XCTAssertEqual(run.attempts.filter(\.passed).count, 4)
        XCTAssertEqual(Set(run.attempts.compactMap(\.oid)).count, 4)
        XCTAssertEqual(run.calls, 10) // 规划 + 4 次实现 + 4 次独审 + 1 次复审
        XCTAssertEqual(run.verified?.candidate, run.attempts.first(where: { $0.producer == "codex" })?.oid)
        XCTAssertEqual(try f.git(["rev-parse", "HEAD"]), f.base)
        XCTAssertEqual(try f.git(["status", "--porcelain"]), "")
        let git = GitWorkspace(root: root, run: run, execution: f.execution)
        for name in ["trees", "checks", "invocations"] {
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: git.root.appendingPathComponent(name).path).isEmpty)
        }
    }

    func testSuccessiveBaseChangesRequireNewPermissionsDiffAndEvidenceBeforeFastForward() async throws {
        let f = try Fixture()
        try f.requireSandbox()
        var card = f.card
        card.authorizeModels = true
        let root = f.root.appendingPathComponent("service")
        let harness = FakeHarness()
        let engine = try WorkflowEngine(root: root, harness: harness)
        let id = try await engine.accept(UUID(), .enqueue(card))
        var run = try await waitFor(id, engine, until: [.ready, .blocked])
        let deadline = card.deadline
        for version in 1...2 {
            let previous = try XCTUnwrap(run.verified)
            let original = GitWorkspace(root: root, run: run, execution: f.execution)
            let path = "upstream-\(version)"
            try Data("unrelated".utf8).write(to: f.repo.appendingPathComponent(path))
            try f.git(["add", path])
            try f.git(["commit", "-qm", path])
            let upstream = try f.git(["rev-parse", "main"])
            let oldAction = WorkflowAction.deliver(.fastForward, previous)
            _ = try await engine.accept(UUID(), .control(id: id, revision: run.revision, action: oldAction))
            func allow(_ role: String) async throws -> WorkflowRun {
                let pending = try await waitFor(id, engine, until: [.waitingPermission, .blocked, .ready])
                XCTAssertEqual(pending.phase, .waitingPermission, pending.detail)
                XCTAssertNil(pending.verified)
                let request = try XCTUnwrap(pending.permission)
                XCTAssertTrue(request.scope.contains(role))
                guard case .failed = await engine.handle(.send(UUID(), .control(id: id, revision: pending.revision,
                                                                               action: oldAction))) else {
                    throw WorkflowError("换基线后仍允许旧交付请求")
                }
                let approve = WorkflowAction.decidePermission(id: request.id, digest: request.digest, decision: .allowOnce)
                _ = try await engine.accept(UUID(), .control(id: id, revision: pending.revision, action: approve))
                return pending
            }
            _ = try await allow("plan")
            if version == 1 { harness.beforeReview = { _, _ in throw WorkflowError("模拟独审未登录") } }
            let review = try await allow("review")
            if version == 1 {
                let blocked = try await waitFor(id, engine, until: [.blocked, .ready])
                XCTAssertTrue(blocked.detail.contains("模拟独审未登录"), blocked.detail)
                harness.beforeReview = nil
                _ = try await engine.accept(UUID(), .control(id: id, revision: blocked.revision, action: .resume))
                let retry = try await allow("review")
                XCTAssertEqual(retry.attempts.map(\.id), review.attempts.map(\.id))
                XCTAssertEqual(retry.attempts.map(\.oid), review.attempts.map(\.oid))
            }
            run = try await waitFor(id, engine, until: [.ready, .blocked])
            let next = try XCTUnwrap(run.verified, run.detail)
            XCTAssertEqual(run.phase, .ready)
            XCTAssertEqual(run.id, id)
            XCTAssertEqual(run.card.deadline, deadline)
            XCTAssertEqual(run.round, 1)
            XCTAssertEqual(next.epoch, version)
            XCTAssertEqual(next.base, upstream)
            XCTAssertNotEqual(next.planID, previous.planID)
            XCTAssertNotEqual(next.evidenceDigest, previous.evidenceDigest)
            XCTAssertNotEqual(next.reviewID, previous.reviewID)
            XCTAssertEqual(try original.resolve(original.prefix + "best"), previous.candidate)
            XCTAssertEqual(try original.git(["diff", "--name-only", next.base, next.candidate]), "task.py")
            XCTAssertEqual(try f.git(["rev-parse", "main"]), upstream)
            XCTAssertEqual(try f.git(["status", "--porcelain"]), "")
        }
        let final = try XCTUnwrap(run.verified)
        _ = try await engine.accept(UUID(), .control(id: id, revision: run.revision, action: .deliver(.fastForward, final)))
        let outcome = try await waitFor(id, engine, until: [.delivered, .blocked])
        XCTAssertEqual(outcome.phase, .delivered, outcome.detail)
        XCTAssertEqual(try f.git(["rev-parse", "main"]), final.candidate)
        XCTAssertEqual(try f.git(["status", "--porcelain"]), "")
    }

    func testWireRoundTripsRejectUnknownVersion() throws {
        let bytes = try WorkflowWire.encode(WorkflowRequest.connect)
        guard case .connect = try WorkflowWire.decode(WorkflowRequest.self, bytes) else { return XCTFail() }
        let data = Data(String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "\"version\":1", with: "\"version\":2").utf8)
        XCTAssertThrowsError(try WorkflowWire.decode(WorkflowRequest.self, data))
        XCTAssertThrowsError(try WorkflowWire.decode(WorkflowRequest.self, Data(repeating: 0, count: 4_194_305)))
    }

    private func waitFor(_ id: UUID, _ engine: WorkflowEngine, until: Set<WorkflowPhase>) async throws -> WorkflowRun {
        for _ in 0..<600 {
            if let run = await engine.records[id]?.view, until.contains(run.phase) { return run }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw WorkflowError("等待运行状态超时")
    }
}

/// 四个合成子进程复用真实适配器，屏障确保串行派工无法误通过。
private final class SyntheticCLIs: HarnessRunner {
    let user: URL
    private let ready = DispatchGroup()

    init(root: URL) throws {
        user = try root.directory("fixture-user")
        for provider in ["codex", "grok"] {
            try Data("fixture".utf8).write(to: user.directory("." + provider).appendingPathComponent("auth.json"))
        }
        for _ in HarnessID.allCases { ready.enter() }
    }

    func call(_ seat: Seat, role: HarnessRole, prompt: String, in tree: URL, workspace: GitWorkspace) throws -> AgentResponse {
        var script = "#!/bin/sh\nset -eu\n"
        let reply: String
        switch role {
        case .plan:
            reply = String(decoding: try encoded(Fixture.plan), as: UTF8.self)
        case .implement:
            ready.leave()
            guard ready.wait(timeout: .now() + 15) == .success else { throw WorkflowError("未并发派发四个席位") }
            let extra = seat.cli == .codex ? "" : "# \(seat.cli.rawValue)\n"
            script += "printf '%s' 'value = 1\n\(extra)' > task.py\n"
            reply = "done"
        case .review:
            guard prompt.contains("+value = 1") else { throw WorkflowError("缺少候选 Diff") }
            reply = #"{"accepted":true,"risk":1,"complexity":1,"blockers":[],"reason":"OK"}"#
        }
        let body = String(decoding: try encoded(reply), as: UTF8.self)
        let rows: [String]
        switch seat.cli {
        case .claude: rows = [#"{"type":"result","is_error":false,"result":\#(body)}"#]
        case .codex:
            script += CodexFixture.handshake + "\n"
            rows = [CodexFixture.answer.replacingOccurrences(of: #""OK""#, with: body), CodexFixture.end]
        case .agy: rows = [#"{"event":"result","result":{"status":"SUCCESS","response":\#(body)}}"#]
        case .grok: rows = [#"{"type":"result","subtype":"success","is_error":false,"result":\#(body)}"#]
        }
        for row in rows { script += "printf '%s\\n' '\(row)'\n" }
        let binary = user.appendingPathComponent(UUID().uuidString)
        try Data(script.utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        return try LocalHarness().invoke(seat, role: role, prompt: prompt, in: tree, workspace: workspace,
                                         binary: binary.path, user: user)
    }
}

private final class FakeHarness: HarnessRunner {
    enum Scenario { case race, unavailable, earlyStop, secondChoice, badEntry, twoCandidates, wrongFirstPlan, holdPlanning }
    var beforeReview: ((Int, Execution) throws -> Void)?
    var firstSource: String?
    var plan = Fixture.plan
    var scenario = Scenario.race
    private let lock = NSLock()
    private(set) var events: [HarnessRole] = []
    private(set) var paths: [String] = []

    func call(_ seat: Seat, role: HarnessRole, prompt: String, in tree: URL, workspace: GitWorkspace) throws -> AgentResponse {
        let reviews = lock.withLock {
            events.append(role)
            paths.append(tree.path)
            return events.filter { $0 == .review }.count
        }
        switch role {
        case .plan:
            if scenario == .holdPlanning {
                while true { try workspace.execution.check(); usleep(10_000) }
            }
            if scenario == .wrongFirstPlan && events.count == 1 {
                let plan = CheckPlan(criteria: "value", checks: [
                    .init(tool: .unittest, directory: ".", selector: "test_goal", expected: "test_missing")
                ], regression: nil)
                return AgentResponse(text: String(decoding: try encoded(plan), as: UTF8.self))
            }
            return AgentResponse(text: String(decoding: try encoded(plan), as: UTF8.self))
        case .implement:
            if scenario == .unavailable { throw WorkflowError("模拟未登录") }
            if let firstSource, prompt.contains("Round 1.") {
                try Data(firstSource.utf8).write(to: tree.appendingPathComponent("task.py"))
                return AgentResponse(text: "done")
            }
            if scenario == .earlyStop, prompt.contains("Round 1.") { return AgentResponse(text: "done") }
            let source = seat.cli == .codex ? "value = 1\n" : (scenario == .race ? "value = 2\n" : "value = 1\nextra = 2\n")
            try Data(source.utf8).write(to: tree.appendingPathComponent("task.py"))
            if scenario == .badEntry {
                if seat.cli == .codex {
                    try Data([0, 0, 1]).write(to: tree.appendingPathComponent("image.bin"))
                } else {
                    try Data("# new".utf8).write(to: tree.appendingPathComponent("conftest.py"))
                }
            }
            return AgentResponse(text: "done")
        case .review:
            try beforeReview?(reviews, workspace.execution)
            XCTAssertTrue(prompt.contains("+value = 1"))
            XCTAssertFalse(prompt.contains("Earlier verification"))
            if scenario == .secondChoice, reviews == 3 {
                XCTAssertFalse(prompt.contains("+extra"))
                return AgentResponse(text: #"{"accepted":false,"risk":3,"complexity":2,"blockers":["second review"],"reason":"fix"}"#)
            }
            return AgentResponse(text: #"{"accepted":true,"risk":1,"complexity":1,"blockers":[],"reason":"ok"}"#)
        }
    }
}
