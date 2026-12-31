import XCTest
import HarnessKit
import WorkflowProtocol
@testable import ElinkWorkflowService

final class Fixture {
    let root: URL
    let repo: URL
    let execution = Execution(deadline: Date().addingTimeInterval(120))
    let base: String

    static let test = """
    import unittest
    from task import value

    class Goal(unittest.TestCase):
        def test_value(self):
            self.assertEqual(value, 1)
    """
    static let plan = CheckPlan(criteria: "value is one",
        checks: [.init(tool: .unittest, directory: ".", selector: "test_goal", expected: "test_value")],
        regression: nil)

    init() throws {
        root = try FileManager.default.temporaryDirectory.resolvingSymlinksInPath().directory(UUID().uuidString)
        repo = try root.directory("source")
        let work = repo
        let job = execution
        func run(_ args: [String]) throws -> String {
            let out = try job.run("/usr/bin/git", ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid"] + args,
                                  in: work, environment: Sandbox.environment(home: work))
            guard out.code == 0 else { throw WorkflowError(out.diagnostic) }
            return out.text
        }
        _ = try run(["init", "-q", "-b", "main"])
        try Data("value = 0\n".utf8).write(to: repo.appendingPathComponent("task.py"))
        try Data(Self.test.utf8).write(to: repo.appendingPathComponent("test_goal.py"))
        _ = try run(["add", "."])
        _ = try run(["commit", "-qm", "initial"])
        base = try run(["rev-parse", "HEAD"])
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    var card: WorkflowCard {
        WorkflowCard(repository: repo.path, branch: "main", goal: "value is one", paths: ["task.py", "new.py"],
                     agents: [Seat(.claude), Seat(.codex)], planner: Seat(.agy), reviewer: Seat(.grok))
    }

    @discardableResult
    func git(_ args: [String]) throws -> String {
        let out = try execution.run("/usr/bin/git", ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid"] + args,
                                    in: repo, environment: Sandbox.environment(home: repo))
        guard out.code == 0 else { throw WorkflowError(out.diagnostic) }
        return out.text
    }

    func requireSandbox() throws {
        let check = try execution.run(Sandbox.path, Sandbox.arguments(worktree: repo, home: root, binary: "/bin/echo", role: nil)
                                      + ["OK"], in: repo, environment: Sandbox.environment(home: root))
        if check.code == 71 && check.diagnostic.contains("sandbox_apply: Operation not permitted") {
            throw XCTSkip("宿主禁止嵌套 sandbox-exec，需要在 macOS 宿主复核")
        }
        XCTAssertEqual(check.text, "OK", check.diagnostic)
    }
}

final class WorkspaceTests: XCTestCase {
    func testPytestDirectoryDiscoveryProtectsSelectedTestButAllowsImplementation() throws {
        let f = try Fixture()
        let cart = try f.repo.directory("cart")
        try Data("[pytest]\npython_files = *_spec.py\n".utf8).write(to: f.repo.appendingPathComponent("pytest.ini"))
        try Data("value = 0\n".utf8).write(to: cart.appendingPathComponent("task.py"))
        try Data("from cart.task import value\ndef test_value(): assert value == 1\n".utf8)
            .write(to: cart.appendingPathComponent("cart_spec.py"))
        try f.git(["add", "."])
        try f.git(["commit", "-qm", "custom discovery"])
        let card = WorkflowCard(repository: f.repo.path, branch: "main", goal: f.card.goal, paths: ["."],
                                agents: f.card.agents, planner: f.card.planner, reviewer: f.card.reviewer)
        let git = GitWorkspace(root: f.root, run: WorkflowRun(card), execution: f.execution)
        let base = try git.target()
        try git.prepare(base: base)
        let report = f.root.appendingPathComponent("report.xml")
        let xml = """
        <testsuites><testsuite errors="0" failures="1" tests="1">
        <testcase classname="cart.cart_spec" name="test_value"><failure message="assert 0 == 1"/></testcase>
        </testsuite></testsuites>
        """
        try Data(xml.utf8).write(to: report)
        let output = Execution.Output(code: 1, data: Data("cart/cart_spec.py::test_value FAILED".utf8), diagnostic: "")
        func candidate(_ path: String, _ text: String) throws -> String {
            try git.withTree(base) { tree in
                try Data(text.utf8).write(to: tree.appendingPathComponent(path))
                return try git.archive(tree, parent: base, id: UUID())
            }
        }
        let altered = try candidate("cart/cart_spec.py", "from cart.task import value\ndef test_value(): assert value == 0\n")
        let fixed = try candidate("cart/task.py", "value = 1\n")
        for entry in [".", "./", "cart", "./cart", "cart/", "cart/./cart_spec.py::test_value"] {
            let check = CheckPlan.Check(tool: .pytest, directory: ".", selector: entry, expected: "test_value")
            let plan = CheckPlan(criteria: f.card.goal, checks: [check], regression: nil)
            try plan.validate()
            let baseline = try HostVerifier.evidence(for: check, output: output, report: report)
            XCTAssertEqual(baseline.failed, ["cart.cart_spec.test_value"])
            XCTAssertThrowsError(try git.reviewDiff(base, altered, plan: plan, baseline: baseline), entry)
            XCTAssertNoThrow(try git.reviewDiff(base, fixed, plan: plan, baseline: baseline), entry)
        }
    }

    func testSmallChangeInLargeIndexOnlyChecksChangedModes() throws {
        let f = try Fixture()
        let job = Execution(deadline: Date().addingTimeInterval(300))
        let git = GitWorkspace(root: f.root, run: WorkflowRun(f.card), execution: job)
        let blob = try f.git(["rev-parse", "HEAD:task.py"])
        // 索引输出超过 4 MB，候选只有一个短路径。
        let directory = String(repeating: String(repeating: "a", count: 178) + "/", count: 4)
        let rows = (0..<5_600).map { "100644 \(blob)\t\(directory)file-\($0).txt\n" }.joined()
        try git.git(["update-index", "--add", "--index-info"], at: f.repo, input: Data(rows.utf8))
        try f.git(["commit", "-qm", "large index"])
        let base = try git.target()
        try git.prepare(base: base)
        let oid = try git.withTree(base) { tree in
            try Data("value = 1\n".utf8).write(to: tree.appendingPathComponent("task.py"))
            return try git.archive(tree, parent: base, id: UUID())
        }
        XCTAssertEqual(try git.git(["diff", "--name-only", base, oid]), "task.py")
        try git.setBest(oid, from: base)
        let head = VerifiedHead(runID: git.runID, epoch: git.epoch, base: base, candidate: oid,
                                planID: "fixture", evidenceDigest: "fixture", reviewID: UUID())
        XCTAssertEqual(try git.deliveryBinding(head, remote: nil).options, [.fastForward])
        try f.git(["restore", "--worktree", "--", directory])
        XCTAssertNoThrow(try git.requireCleanCheckout(base))
        for flag in ["assume-unchanged", "skip-worktree"] {
            try f.git(["update-index", "--" + flag, "task.py"])
            XCTAssertThrowsError(try git.requireCleanCheckout(base))
            try f.git(["update-index", "--no-" + flag, "task.py"])
        }
        try git.fastForward(head)
        XCTAssertEqual(try f.git(["rev-parse", "HEAD"]), oid)
    }

    func testFrozenModuleCannotBeReplacedByPackageWithTheSameName() throws {
        let f = try Fixture()
        let card = WorkflowCard(repository: f.repo.path, branch: "main", goal: f.card.goal, paths: ["."],
                                agents: f.card.agents, planner: f.card.planner, reviewer: f.card.reviewer)
        let git = GitWorkspace(root: f.root, run: WorkflowRun(card), execution: f.execution)
        try git.prepare(base: f.base)
        let oid = try git.withTree(f.base) { tree in
            let module = try tree.directory("test_goal").appendingPathComponent("__init__.py")
            try Data(Fixture.test.replacingOccurrences(of: "value, 1", with: "value, 0").utf8).write(to: module)
            return try git.archive(tree, parent: f.base, id: UUID())
        }
        XCTAssertThrowsError(try git.reviewDiff(f.base, oid, plan: Fixture.plan, baseline: Evidence()))
        XCTAssertFalse(Fixture.plan.protects("test_goal_helper/__init__.py"))
    }

    func testConcurrentCheckoutsAndCleanupShareOnlyWorktreeMetadata() async throws {
        let f = try Fixture()
        let git = GitWorkspace(root: f.root, run: WorkflowRun(f.card), execution: f.execution)
        try git.prepare(base: f.base)
        let paths = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    try await background {
                        try git.withTree(f.base) { tree in
                            try Data(tree.path.utf8).write(to: tree.appendingPathComponent("new.py"))
                            return try String(contentsOf: tree.appendingPathComponent("new.py"))
                        }
                    }
                }
            }
            var paths: [String] = []
            for try await name in group { paths.append(name) }
            return paths
        }
        XCTAssertEqual(Set(paths).count, 12)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: git.root.appendingPathComponent("trees").path).isEmpty)
        XCTAssertEqual(try f.git(["status", "--porcelain"]), "")
    }

    func testFrozenSelectorsProtectNonstandardFilesEvenWhenTestsWouldPass() throws {
        let f = try Fixture()
        _ = try f.repo.directory("lib/qa")
        let files = ["lib/tests.py", "lib/qa/discount.py"]
        for file in files { try Data(Fixture.test.utf8).write(to: f.repo.appendingPathComponent(file)) }
        try f.git(["add", "."])
        try f.git(["commit", "-qm", "custom tests"])
        let card = WorkflowCard(repository: f.repo.path, branch: "main", goal: f.card.goal, paths: ["."],
                                agents: f.card.agents, planner: f.card.planner, reviewer: f.card.reviewer)
        let git = GitWorkspace(root: f.root, run: WorkflowRun(card), execution: f.execution)
        let base = try git.target()
        try git.prepare(base: base)
        let plan = CheckPlan(criteria: card.goal, checks: [
            .init(tool: .unittest, directory: "lib", selector: "tests.Goal", expected: "test_value"),
            .init(tool: .pytest, directory: "lib", selector: "qa/discount.py::Goal::test_value", expected: "test_value")
        ], regression: nil)
        for file in files + ["lib/pytest.toml", "lib/.pytest.toml", "lib/.pytest.ini"] {
            let oid = try git.withTree(base) { tree in
                let altered = file.hasSuffix(".py")
                    ? Fixture.test.replacingOccurrences(of: "value, 1", with: "value, 0")
                    : "pythonpath = src\n"
                try Data(altered.utf8).write(to: tree.appendingPathComponent(file))
                return try git.archive(tree, parent: base, id: UUID())
            }
            XCTAssertThrowsError(try git.reviewDiff(base, oid, plan: plan, baseline: Evidence()))
        }
    }

    func testIgnoredBuildFilesAreCheckedButDoNotCountTowardTheCandidateLimit() throws {
        let f = try Fixture()
        try Data("build/\n".utf8).write(to: f.repo.appendingPathComponent(".gitignore"))
        try f.git(["add", ".gitignore"])
        try f.git(["commit", "-qm", "ignore products"])
        let card = WorkflowCard(repository: f.repo.path, branch: "main", goal: f.card.goal, paths: ["."],
                                agents: f.card.agents, planner: f.card.planner, reviewer: f.card.reviewer)
        let git = GitWorkspace(root: f.root, run: WorkflowRun(card), execution: f.execution)
        let base = try git.target()
        try git.prepare(base: base)
        try git.withTree(base) { tree in
            let build = try tree.directory("build")
            for i in 0...200 { try Data("synthetic".utf8).write(to: build.appendingPathComponent("\(i).o")) }
            try Data("value = 1\n".utf8).write(to: tree.appendingPathComponent("task.py"))
            let oid = try git.archive(tree, parent: base, id: UUID())
            XCTAssertEqual(try git.git(["diff", "--name-only", base, oid]), "task.py")
        }
        try git.withTree(base) { tree in
            let link = try tree.directory("build").appendingPathComponent("alias")
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "../task.py")
            XCTAssertThrowsError(try git.archive(tree, parent: base, id: UUID()))
        }
        try git.withTree(base) { tree in
            for i in 0...200 { try Data().write(to: tree.appendingPathComponent("\(i).py")) }
            XCTAssertThrowsError(try git.archive(tree, parent: base, id: UUID()))
            XCTAssertEqual(try git.git(["diff", "--cached", "--name-only"], at: tree), "")
        }
    }

    func testUnapprovedAndIgnoredFilesNeverEnterThePrivateObjectStore() throws {
        let f = try Fixture()
        try Data(".env\n".utf8).write(to: f.repo.appendingPathComponent(".gitignore"))
        try f.git(["add", ".gitignore"])
        try f.git(["commit", "-qm", "ignore fixture"])
        let git = GitWorkspace(root: f.root, run: WorkflowRun(f.card), execution: f.execution)
        let base = try git.target()
        try git.prepare(base: base)
        for filename in [".env", "off-limits"] {
            let id = UUID()
            try git.withTree(base) { tree in
                try Data("synthetic".utf8).write(to: tree.appendingPathComponent(filename))
                let oid = try git.git(["hash-object", "--", filename], at: tree)
                XCTAssertThrowsError(try git.archive(tree, parent: base, id: id))
                XCTAssertNil(try git.resolve(git.prefix + "attempts/" + id.uuidString))
                XCTAssertThrowsError(try git.git(["cat-file", "-e", oid]))
            }
        }
    }

    func testCancellationStillReclaimsTheDisposableTree() throws {
        let f = try Fixture()
        let git = GitWorkspace(root: f.root, run: WorkflowRun(f.card), execution: f.execution)
        try git.prepare(base: f.base)
        let url = try git.withTree(f.base) { tree in
            f.execution.cancel()
            return tree
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testArchiveDriftAndConflictsPreserveUserChanges() throws {
        let f = try Fixture()
        var run = WorkflowRun(f.card)
        let git = GitWorkspace(root: f.root, run: run, execution: f.execution)
        XCTAssertEqual(try git.target(), f.base)
        try git.prepare(base: f.base)
        try git.prepare(base: f.base)
        let a = try git.open(f.base)
        let b = try git.open(f.base)
        try Data("value = 1\n".utf8).write(to: a.appendingPathComponent("task.py"))
        let mid = try git.archive(a, parent: f.base, id: UUID())
        try git.remove(a)
        XCTAssertEqual(try String(contentsOf: b.appendingPathComponent("task.py")), "value = 0\n")
        try Data("x".utf8).write(to: b.appendingPathComponent("outside"))
        XCTAssertThrowsError(try git.archive(b, parent: f.base, id: UUID()))
        let c0 = try git.withTree(mid) { tree -> String in
            try Data("x\n".utf8).write(to: tree.appendingPathComponent("new.py"))
            return try git.archive(tree, parent: mid, id: UUID())
        }
        try git.setBest(c0, from: f.base)
        XCTAssertThrowsError(try git.setBest(mid, from: f.base))
        let upstream = f.repo.appendingPathComponent("upstream.txt")
        try Data("upstream\n".utf8).write(to: upstream)
        try f.git(["add", "."])
        try f.git(["commit", "-qm", "other work"])
        let b1 = try git.target()
        try Data("staged".utf8).write(to: upstream)
        try f.git(["add", "."])
        try Data("unstaged".utf8).write(to: upstream)
        try Data("local".utf8).write(to: f.repo.appendingPathComponent("untracked"))
        func snapshot() throws -> [String] {
            try [["show-ref"], ["worktree","list","--porcelain"], ["diff","--cached"], ["diff"], ["status","--porcelain"]].map(f.git)
        }
        let before = try snapshot()
        run.epoch += 1
        let next = GitWorkspace(root: f.root, run: run, execution: f.execution)
        try next.prepare(base: b1, previous: f.base)
        let head = VerifiedHead(runID: run.id, epoch: 0, base: f.base, candidate: c0, planID: "p",
                                evidenceDigest: "e", reviewID: UUID())
        let c1 = try next.withTree(b1) { tree -> String in
            try next.integrate(head, into: tree)
            return try next.archive(tree, parent: b1, id: UUID())
        }
        XCTAssertEqual(try git.resolve(git.prefix + "base"), f.base)
        XCTAssertEqual(try git.resolve(git.prefix + "best"), c0)
        XCTAssertEqual(try next.git(["diff", "--name-only", b1, c1]), "new.py\ntask.py")
        XCTAssertEqual(try snapshot(), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: git.store.appendingPathComponent("objects/info/alternates").path))
        XCTAssertEqual(try git.git(["remote"]), "")
    }

    func testHostTestsRealFrozenCases() throws {
        let f = try Fixture()
        try f.requireSandbox()
        let git = GitWorkspace(root: f.root, run: WorkflowRun(f.card), execution: f.execution)
        try git.prepare(base: f.base)
        let verifier = HostVerifier(workspace: git)
        let red = try verifier.verify(f.base, plan: Fixture.plan)
        XCTAssertEqual(red.failed.count, 1)
        let oid = try git.withTree(f.base) { tree -> String in
            try Data("value = 1\n".utf8).write(to: tree.appendingPathComponent("task.py"))
            return try git.archive(tree, parent: f.base, id: UUID())
        }
        XCTAssertTrue(try verifier.verify(oid, plan: Fixture.plan).covers(red))
        let noMatches = CheckPlan(criteria: "missing", checks: [
            .init(tool: .unittest, directory: ".", selector: "missing", expected: "missing")
        ], regression: nil)
        XCTAssertThrowsError(try verifier.verify(oid, plan: noMatches))
    }

    func testInvalidPlanNeverBecomesACommand() {
        for argument in ["", "../x", "-h", "/tmp/path", "test;touch x", "test|other"] {
            let bad = CheckPlan(criteria: "goal", checks: [.init(tool: .unittest, directory: ".", selector: argument, expected: "case")], regression: nil)
            XCTAssertThrowsError(try bad.validate())
        }
        XCTAssertThrowsError(try HostVerifier.unittest("Ran 0 tests in 0s\nOK"))
        XCTAssertThrowsError(try HostVerifier.unittest("test ... skipped\nRan 1 test in 0s\nOK"))
    }
}
