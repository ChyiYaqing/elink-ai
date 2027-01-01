import XCTest
import WorkflowProtocol
@testable import ElinkWorkflowService

final class VerificationTests: XCTestCase {
    func testPytestParamIDsAndReportMetadataDoNotChangeTheCaseIdentity() throws {
        let f = try Fixture()
        let report = f.root.appendingPathComponent("cases.xml")
        func inspect(_ id: String, metadata: String = "", body: String = "", console: String? = nil,
                     failed: Bool = false) throws -> Evidence {
            let name = "test_value[\(id)]"
            let check = CheckPlan.Check(tool: .pytest, directory: ".", selector: "test_goal.py", expected: "Goal::" + name)
            let xml = """
            <testsuites><testsuite errors="0" tests="1" failures="\(failed ? 1 : 0)">\(metadata)
            <testcase classname="test_goal.Goal" name="\(name)">\(body)</testcase></testsuite></testsuites>
            """
            try Data(xml.utf8).write(to: report)
            let line = "test_goal.py::Goal::test_value[\(console ?? id)] \(failed ? "FAILED" : "PASSED")"
            let output = Execution.Output(code: failed ? 1 : 0, data: Data(line.utf8), diagnostic: "")
            return try HostVerifier.evidence(for: check, output: output, report: report)
        }
        let properties = #"<properties><property name="part" value="cart"/></properties>"#
        let logs = "<system-out>ok</system-out><system-err>details</system-err>"
        XCTAssertEqual(try inspect("v4", metadata: properties, body: properties + logs).passed, ["test_goal.Goal.test_value[v4]"])
        for id in ["::1", "a::b", "dir/foo.py::case"] {
            let key = "test_goal.Goal.test_value[\(id)]"
            XCTAssertEqual(try inspect(id).passed, [key])
            XCTAssertEqual(try inspect(id, body: #"<failure message="assert 0 == 1"/>"# + logs, failed: true).failed, [key])
        }
        XCTAssertThrowsError(try inspect("a::b", console: "a.b"))
        for invalid in ["<properties><skipped/></properties>", "<system-out><error/></system-out>",
                        "<system-err><failure/></system-err>", "<property/>", "<other/>"] {
            XCTAssertThrowsError(try inspect("v4", body: invalid), invalid)
        }
    }

    func testPytestFailedSubtestsRequireMatchingParentCountsAndOutcomes() throws {
        let f = try Fixture()
        let report = f.root.appendingPathComponent("cases.xml")
        let name = "test_goal.Goal.test_value"
        let check = CheckPlan.Check(tool: .pytest, directory: ".", selector: "test_goal.py", expected: "test_value")
        func inspect(_ messages: [String], failures: Int = 2, total: Int = 4, parent: String = "FAILED",
                     reported: String? = nil, status: Int32 = 1, errors: [String?] = []) throws -> Evidence {
            let body = messages.map { "<failure message=\"\($0)\"/>" }.joined()
            try Data("""
            <testsuites><testsuite errors="0" tests="\(total)" failures="\(messages.count)">
            <testcase classname="test_goal.Goal" name="test_value">\(body)</testcase></testsuite></testsuites>
            """.utf8).write(to: report)
            let line = "test_goal.py::Goal::test_value \(parent)"
            let output = Execution.Output(code: status, data: Data(line.utf8), diagnostic: "")
            let manifest = HostVerifier.PythonManifest(sources: ["test_goal.py"], candidateErrors: [name: errors],
                subtests: [reported ?? name: .init(total: failures + 1, failed: failures)])
            return try HostVerifier.evidence(for: check, output: output, report: report, isBaseline: errors.isEmpty,
                                             collected: manifest)
        }
        let children = ["assert 0 == 1", "AssertionError: 1 != 2"]
        let failed = children + ["contains 2 failed subtests"]
        let baseline = try inspect(failed)
        XCTAssertEqual(baseline.failed, [name])
        XCTAssertNotEqual(try inspect(["assert 0 == 1", "contains 1 failed subtest"], failures: 1, total: 3), baseline)
        XCTAssertFalse(try inspect([], failures: 0, total: 2, parent: "PASSED", status: 0).covers(baseline))
        XCTAssertEqual(try inspect(children, parent: "PASSED").failed, [name])
        XCTAssertEqual(try inspect(children + ["assert False"]).failed, [name])
        XCTAssertThrowsError(try inspect(children))
        XCTAssertThrowsError(try inspect(failed, parent: "PASSED"))
        XCTAssertThrowsError(try inspect(failed, status: 0))
        XCTAssertThrowsError(try inspect(failed, reported: "test_goal.Other.test_value"))
        XCTAssertThrowsError(try inspect(failed, total: 3))
        XCTAssertThrowsError(try inspect(failed, failures: 1))
        XCTAssertThrowsError(try inspect([], failures: 0, total: 2, parent: "PASSED"))
        XCTAssertThrowsError(try inspect(children + ["contains 1 failed subtest"]))
        XCTAssertThrowsError(try inspect(["FileNotFoundError", "assert False", "contains 2 failed subtests"]))
        let arithmetic = ["ValueError: empty", "ZeroDivisionError", "contains 2 failed subtests"]
        XCTAssertEqual(try inspect(arithmetic, errors: ["ValueError", "ZeroDivisionError"]).failed, [name])
        XCTAssertThrowsError(try inspect(arithmetic, errors: ["ZeroDivisionError", "ValueError"]))
        XCTAssertThrowsError(try inspect(["ValueError", "ValueError", "contains 2 failed subtests"],
                                         errors: ["ValueError", nil]))
    }

    func testSubtestCoverageIsPreservedPerParentAcrossRuns() throws {
        let f = try Fixture()
        try f.requireSandbox()
        let source = """
        import task, unittest
        class Goal(unittest.TestCase):
            def test_value(self):
                for i, price in enumerate(task.prices):
                    with self.subTest(row=i):
                        self.assertEqual(price, 1)
            def test_other(self):
                for i, price in enumerate(task.others):
                    with self.subTest(row=i):
                        self.assertEqual(price, 1)
        """
        try Data(source.utf8).write(to: f.repo.appendingPathComponent("test_goal.py"))
        try Data("prices = [1, 0]\nothers = [1]\n".utf8).write(to: f.repo.appendingPathComponent("task.py"))
        try f.git(["commit", "-qam", "two checks with independent rows"])
        let git = GitWorkspace(root: f.root, run: WorkflowRun(f.card), execution: f.execution)
        let base = try git.target()
        try git.prepare(base: base)
        let verifier = HostVerifier(workspace: git)
        let baseline = try verifier.verify(base, plan: Fixture.plan)
        func check(_ prices: [Int], others: [Int] = [1]) throws -> Evidence {
            let oid = try git.withTree(base) { tree in
                let code = "prices = \(prices)\nothers = \(others)\n"
                try Data(code.utf8).write(to: tree.appendingPathComponent("task.py"))
                return try git.archive(tree, parent: base, id: UUID())
            }
            return try verifier.verify(oid, plan: Fixture.plan, changedFrom: base)
        }
        XCTAssertNotEqual(try check([0, 0]), baseline)
        XCTAssertFalse(try check([]).covers(baseline))
        XCTAssertFalse(try check([1], others: [1, 1]).covers(baseline))
        XCTAssertTrue(try check([1, 1]).covers(baseline))
        XCTAssertTrue(try check([1, 1, 1]).covers(baseline))
    }

    func testNestedSubtestsCannotReplaceMissingAssertionsWithOuterSuccesses() throws {
        try checkNestedSubtests(tool: .unittest, selector: "test_goal")
    }

    func testPytestPreservesNestedUnittestAssertions() throws {
        try checkNestedSubtests(tool: .pytest, selector: "test_goal.py")
    }

    private func checkNestedSubtests(tool: CheckPlan.Check.Tool, selector: String) throws {
        let f = try Fixture()
        try f.requireSandbox()
        let source = """
        import task, unittest
        class Goal(unittest.TestCase):
            def test_value(self):
                for batch, rows in enumerate(task.rows):
                    with self.subTest(batch=batch):
                        for value in rows:
                            with self.subTest(value=value):
                                self.assertEqual(value, 1)
        """
        try Data(source.utf8).write(to: f.repo.appendingPathComponent("test_goal.py"))
        try Data("rows = [[0]]\n".utf8).write(to: f.repo.appendingPathComponent("task.py"))
        try f.git(["commit", "-qam", "nested assertions"])
        let git = GitWorkspace(root: f.root, run: WorkflowRun(f.card), execution: f.execution)
        let base = try git.target()
        try git.prepare(base: base)
        let verifier = HostVerifier(workspace: git)
        let plan = CheckPlan(criteria: "check each row", checks: [
            .init(tool: tool, directory: ".", selector: selector, expected: "test_value")
        ], regression: nil)
        let red: Evidence
        do { red = try verifier.verify(base, plan: plan) }
        catch let error as WorkflowError where error.message.contains("缺少 pytest") { throw XCTSkip(error.message) }
        XCTAssertEqual(red.failed, ["0/test_goal.Goal.test_value"])
        XCTAssertEqual(try verifier.verify(base, plan: plan), red)
        for (rows, covered) in [("[[]]", false), ("[[], []]", false), ("[[1]]", true), ("[[1, 1]]", true)] {
            let oid = try git.withTree(base) { tree in
                try Data("rows = \(rows)\n".utf8).write(to: tree.appendingPathComponent("task.py"))
                return try git.archive(tree, parent: base, id: UUID())
            }
            let result = try verifier.verify(oid, plan: plan, changedFrom: base)
            XCTAssertEqual(result.covers(red), covered, rows)
        }
    }

    func testPytestUsesProjectImportsAndCountsPassingSubtests() throws {
        let f = try Fixture()
        try f.requireSandbox()
        let source = """
        import unittest
        from cart import price

        class Cart(unittest.TestCase):
            def test_price(self):
                self.assertEqual(price(), 1)

            def test_types(self):
                for n in (1, 2):
                    with self.subTest(n=n):
                        self.assertIsInstance(price(), int)

            def test_empty(self):
                self.assertEqual(price(False), 0)
        """
        try Data("[pytest]\npythonpath = lib\n".utf8).write(to: f.repo.appendingPathComponent("pytest.ini"))
        try Data(source.utf8).write(to: f.repo.directory("qa").appendingPathComponent("test_cart.py"))
        try Data("def price(full=True): return 0\n".utf8).write(to: f.repo.directory("lib").appendingPathComponent("cart.py"))
        try Data("def price(full=True): return int(full)\n".utf8).write(to: f.repo.directory("src").appendingPathComponent("cart.py"))
        try f.git(["add", "."])
        try f.git(["commit", "-qm", "declared import path and subtests"])
        let card = WorkflowCard(repository: f.repo.path, branch: "main", goal: f.card.goal, paths: ["lib"],
                                agents: f.card.agents, planner: f.card.planner, reviewer: f.card.reviewer)
        let git = GitWorkspace(root: f.root, run: WorkflowRun(card), execution: f.execution)
        let base = try git.target()
        try git.prepare(base: base)
        let verifier = HostVerifier(workspace: git)
        let plan = CheckPlan(criteria: "price", checks: [
            .init(tool: .pytest, directory: ".", selector: "qa/test_cart.py", expected: "test_price")
        ], regression: nil)
        let red: Evidence
        do { red = try verifier.verify(base, plan: plan) }
        catch let error as WorkflowError where error.message.contains("缺少 pytest") { throw XCTSkip(error.message) }
        XCTAssertEqual(red.failed, ["0/qa.test_cart.Cart.test_price"])
        XCTAssertEqual(red.passed, ["0/qa.test_cart.Cart.test_empty", "0/qa.test_cart.Cart.test_types"])
        func candidate(_ operation: String, changed: Bool = true) throws -> Evidence {
            let oid = try git.withTree(base) { tree in
                let code = "def price(full=True):\n    if full: return 1\n    \(operation)\n"
                try Data(code.utf8).write(to: tree.appendingPathComponent("lib/cart.py"))
                return try git.archive(tree, parent: base, id: UUID())
            }
            return try verifier.verify(oid, plan: plan, changedFrom: changed ? base : nil)
        }
        XCTAssertEqual(try candidate("return min([])").failed, ["0/qa.test_cart.Cart.test_empty"])
        XCTAssertThrowsError(try candidate("return min([])", changed: false))
        XCTAssertThrowsError(try candidate("raise FileNotFoundError()"))
        XCTAssertThrowsError(try candidate("raise unittest.SkipTest()"))
        XCTAssertTrue(try candidate("return 0").covers(red))
    }

    func testPytestSubprojectRootKeepsTheFullProtectedPath() throws {
        let f = try Fixture()
        let root = try f.repo.directory("backend")
        let report = f.root.appendingPathComponent("cases.xml")
        let check = CheckPlan.Check(tool: .pytest, directory: ".", selector: "backend/qa", expected: "test_price")
        try Data("""
        <testsuites><testsuite errors="0" failures="0" tests="1">
        <testcase classname="qa.cart" name="test_price"/></testsuite></testsuites>
        """.utf8).write(to: report)
        func inspect(_ file: String, at dir: URL) throws -> Evidence {
            let line = "rootdir: \(dir.path)\n\(file)::test_price PASSED"
            let output = Execution.Output(code: 0, data: Data(line.utf8), diagnostic: "")
            return try HostVerifier.evidence(for: check, output: output, report: report, directory: f.repo)
        }
        let result = try inspect("backend/qa/cart.py", at: root)
        XCTAssertEqual(result.passed, ["qa.cart.test_price"])
        XCTAssertEqual(result.pythonSources, ["backend/qa/cart.py"])
        for path in ["backend.qa/cart.py", "backend2/qa/cart.py", "qa/cart.py", "backend/../qa/cart.py"] {
            XCTAssertThrowsError(try inspect(path, at: root))
        }
        XCTAssertThrowsError(try inspect("qa/cart.py", at: f.root.directory("elsewhere")))
        XCTAssertThrowsError(try inspect("qa/cart.py", at: f.root))
    }

    func testImportedUnittestAndLoadTestsProtectTheDefiningModule() throws {
        let f = try Fixture()
        try f.requireSandbox()
        let card = WorkflowCard(repository: f.repo.path, branch: "main", goal: f.card.goal, paths: ["."],
                                agents: f.card.agents, planner: f.card.planner, reviewer: f.card.reviewer)
        try Data(Fixture.test.utf8).write(to: f.repo.appendingPathComponent("pricing_cases.py"))
        for entry in ["from pricing_cases import Goal\n", """
            def load_tests(loader, tests, pattern):
                from pricing_cases import Goal
                return loader.loadTestsFromTestCase(Goal)
            """] {
            try Data(entry.utf8).write(to: f.repo.appendingPathComponent("test_goal.py"))
            try f.git(["add", "."])
            try f.git(["commit", "-qm", "indirect test entry"])
            let git = GitWorkspace(root: f.root, run: WorkflowRun(card), execution: f.execution)
            let base = try git.target()
            try git.prepare(base: base)
            let verifier = HostVerifier(workspace: git)
            let red = try verifier.verify(base, plan: Fixture.plan)
            XCTAssertEqual(red.failed, ["0/pricing_cases.Goal.test_value"])
            XCTAssertEqual(red.pythonSources, ["pricing_cases.py"])
            func check(_ file: String, _ body: String) throws -> Bool {
                let oid = try git.withTree(base) { tree in
                    try Data(body.utf8).write(to: tree.appendingPathComponent(file))
                    return try git.archive(tree, parent: base, id: UUID())
                }
                _ = try git.reviewDiff(base, oid, plan: Fixture.plan, baseline: red)
                return try verifier.verify(oid, plan: Fixture.plan, changedFrom: base).covers(red)
            }
            let changed = Fixture.test.replacingOccurrences(of: "value, 1", with: "value, 0")
            XCTAssertThrowsError(try check("pricing_cases.py", changed))
            XCTAssertTrue(try check("task.py", "value = 1\n"))
        }
    }

    func testGeneratedRegressionCannotBeShadowedByPackage() throws {
        let f = try Fixture()
        try f.requireSandbox()
        let package = try f.repo.directory("test_elink_goal")
        try Data(Fixture.test.replacingOccurrences(of: "value, 1", with: "value, 0").utf8)
            .write(to: package.appendingPathComponent("__init__.py"))
        try f.git(["add", "."])
        try f.git(["commit", "-qm", "existing package"])
        let git = GitWorkspace(root: f.root, run: WorkflowRun(f.card), execution: f.execution)
        let base = try git.target()
        try git.prepare(base: base)
        let plan = CheckPlan(criteria: f.card.goal, checks: [
            .init(tool: .unittest, directory: ".", selector: "test_elink_goal", expected: "test_value")
        ], regression: Fixture.test)
        XCTAssertThrowsError(try HostVerifier(workspace: git).verify(base, plan: plan))
    }

    func testSubTestAssertionsCountOnceButSkipsAndMissingFilesStillBlock() throws {
        let f = try Fixture()
        try f.requireSandbox()
        let git = GitWorkspace(root: f.root, run: WorkflowRun(f.card), execution: f.execution)
        try git.prepare(base: f.base)
        func run(_ line: String) throws -> Evidence {
            let source = """
            import unittest
            from task import value

            class Goal(unittest.TestCase):
                def test_value(self):
                    for n in (1, 2):
                        with self.subTest(n=n):
                            \(line)
            """
            let plan = CheckPlan(criteria: "value is one", checks: [
                .init(tool: .unittest, directory: ".", selector: "test_elink_goal", expected: "test_value")
            ], regression: source)
            return try HostVerifier(workspace: git).verify(f.base, plan: plan)
        }
        XCTAssertEqual(try run("self.assertEqual(value, n)").failed, ["0/test_elink_goal.Goal.test_value"])
        XCTAssertEqual(try run("self.assertLess(value, n)").passed, ["0/test_elink_goal.Goal.test_value"])
        for body in ["self.skipTest('skip')", "raise FileNotFoundError()", "raise ValueError()"] {
            XCTAssertThrowsError(try run(body))
        }
    }

    func testPytestReconcilesOnlyTheConfiguredSubdirectory() throws {
        let dir = try FileManager.default.temporaryDirectory.directory(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let report = dir.appendingPathComponent("cases.xml")
        let check = CheckPlan.Check(tool: .pytest, directory: "lib", selector: "qa/", expected: "test_value")
        let xml = """
        <testsuites><testsuite errors="0" failures="1" tests="1">
        <testcase classname="lib.qa.test_sub.Goal" name="test_value"><failure message="assert 0 == 1"/></testcase>
        </testsuite></testsuites>
        """
        let line = "rootdir: /fixture/repo\nqa/test_sub.py::Goal::test_value FAILED"
        let output = Execution.Output(code: 1, data: Data(line.utf8), diagnostic: "")
        try Data(xml.utf8).write(to: report)
        let evidence = try HostVerifier.evidence(for: check, output: output, report: report)
        XCTAssertEqual(evidence.failed, ["lib.qa.test_sub.Goal.test_value"])
        XCTAssertEqual(evidence.pythonSources, ["lib/qa/test_sub.py"])
        let moved = Evidence(passed: evidence.failed, pythonSources: ["lib/qa.test_sub.py"])
        XCTAssertFalse(moved.covers(evidence))
        try Data(xml.replacingOccurrences(of: "lib.", with: "other.").utf8).write(to: report)
        XCTAssertThrowsError(try HostVerifier.evidence(for: check, output: output, report: report))
    }

    func testSwiftTestingComparesDisplayNamesAndCountsEachParameterizedFailure() throws {
        let dir = try FileManager.default.temporaryDirectory.directory(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let report = dir.appendingPathComponent("cases.xml")
        let testing = dir.appendingPathComponent("cases-swift-testing.xml")
        try Data(#"<testsuites><testsuite errors="0" failures="0" tests="0"/></testsuites>"#.utf8).write(to: report)
        let check = CheckPlan.Check(tool: .swiftTest, directory: ".", selector: "Goal", expected: "testValue")
        let xml = """
        <testsuites><testsuite errors="0" failures="3" tests="2">
        <testcase classname="Cases.Goal" name="testValue()"><failure message="Expectation failed: value"/></testcase>
        <testcase classname="Cases.Goal" name="testRange(_:)">
        <failure message="Expectation failed: one"/><failure message="Expectation failed: two"/>
        </testcase></testsuite></testsuites>
        """
        let line = """
        ✘ Test "value is one" (aka 'testValue()') failed after 0.001 seconds with 1 issue.
        ✘ Test testRange(_:) with 2 test cases failed after 0.001 seconds with 2 issues.
        """
        func inspect(_ log: String) throws -> Evidence {
            let output = Execution.Output(code: 1, data: Data(log.utf8), diagnostic: "")
            return try HostVerifier.evidence(for: check, output: output, report: report)
        }
        try Data(xml.utf8).write(to: testing)
        XCTAssertEqual(try inspect(line).failed, ["Cases.Goal.testRange(_:)", "Cases.Goal.testValue()"])
        XCTAssertThrowsError(try inspect(line.replacingOccurrences(of: "testValue", with: "other")))
        try Data(xml.replacingOccurrences(of: "failures=\"3\"", with: "failures=\"2\"").utf8).write(to: testing)
        XCTAssertThrowsError(try inspect(line))
        // 目标已通过，另一用例失败。候选需退回重试，该报告不能作为目标失败的基线。
        let regression = xml.replacingOccurrences(of: "failures=\"3\"", with: "failures=\"2\"")
            .replacingOccurrences(of: #"<failure message="Expectation failed: value"/>"#, with: "")
        try Data(regression.utf8).write(to: testing)
        let log = line.replacingOccurrences(of: "✘ Test \"value", with: "✔ Test \"value")
            .replacingOccurrences(of: "failed after 0.001 seconds with 1 issue.", with: "passed after 0.001 seconds.")
        XCTAssertThrowsError(try inspect(log))
        let output = Execution.Output(code: 1, data: Data(log.utf8), diagnostic: "")
        let evidence = try HostVerifier.evidence(for: check, output: output, report: report, isBaseline: false)
        XCTAssertEqual(evidence.passed, ["Cases.Goal.testValue()"])
        XCTAssertEqual(evidence.failed, ["Cases.Goal.testRange(_:)"])
    }

    func testSwiftParameterCoverageCannotShrinkOrMoveBetweenMethods() throws {
        let dir = try FileManager.default.temporaryDirectory.directory(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let report = dir.appendingPathComponent("cases.xml")
        let testing = dir.appendingPathComponent("cases-swift-testing.xml")
        try Data(#"<testsuites><testsuite errors="0" failures="0" tests="0"/></testsuites>"#.utf8).write(to: report)
        let check = CheckPlan.Check(tool: .swiftTest, directory: ".", selector: "Goal", expected: "Goal.testPrice")
        func inspect(_ prices: String?, _ others: Int = 2, failed: Bool = false, other: String = "testOther") throws -> Evidence {
            let issue = failed ? #"<failure message="Expectation failed: price"/>"# : ""
            let xml = """
            <testsuites><testsuite errors="0" failures="\(failed ? 1 : 0)" tests="2">
            <testcase classname="Shop.Goal" name="testPrice(_:)">\(issue)</testcase>
            <testcase classname="Shop.OtherGoal" name="\(other)(_:)"/>
            </testsuite></testsuites>
            """
            try Data(xml.utf8).write(to: testing)
            let outcome = failed ? "failed after 0.001 seconds with 1 issue." : "passed after 0.001 seconds."
            let count = prices.map { " with " + $0 } ?? ""
            let log = """
            \(failed ? "✘" : "✔") Test "one" (aka 'testPrice(_:)')\(count) \(outcome)
            ✔ Test \(other)(_:) with \(others) test cases passed after 0.001 seconds.
            """
            let output = Execution.Output(code: failed ? 1 : 0, data: Data(log.utf8), diagnostic: "")
            return try HostVerifier.evidence(for: check, output: output, report: report)
        }
        let red = try inspect("2 test cases", failed: true)
        XCTAssertNotEqual(try inspect("3 test cases", failed: true), red)
        XCTAssertFalse(try inspect("1 test case", 3).covers(red))
        XCTAssertTrue(try inspect("2 test cases").covers(red))
        XCTAssertTrue(try inspect("3 test cases").covers(red))
        XCTAssertThrowsError(try inspect(nil))
        XCTAssertThrowsError(try inspect("2 test cases", other: "testPrice"))
        XCTAssertThrowsError(try inspect("0 test cases"))
        XCTAssertThrowsError(try inspect("999999999999999999999 test cases"))
    }

    func testSwiftPMProtectsTestTargetSourcesInCustomDirectory() throws {
        let f = try Fixture()
        try f.requireSandbox()
        let package = try f.repo.directory("lib")
        try Data("""
        // swift-tools-version: 5.9
        import PackageDescription
        let package = Package(name: "Shop", targets: [
            .target(name: "Cart"), .testTarget(name: "CartCases", dependencies: ["Cart"], path: "Quality")
        ])
        """.utf8).write(to: package.appendingPathComponent("Package.swift"))
        try Data("let price = 0\n".utf8).write(to: package.directory("Sources/Cart").appendingPathComponent("Cart.swift"))
        try Data("import XCTest\n@testable import Cart\n".utf8)
            .write(to: package.directory("Quality").appendingPathComponent("CartSpec.swift"))
        try f.git(["add", "."])
        try f.git(["commit", "-qm", "custom test target"])
        let card = WorkflowCard(repository: f.repo.path, branch: "main", goal: f.card.goal, paths: ["."],
                                agents: f.card.agents, planner: f.card.planner, reviewer: f.card.reviewer)
        let git = GitWorkspace(root: f.root, run: WorkflowRun(card),
                               execution: Execution(deadline: Date().addingTimeInterval(600)))
        let base = try git.target()
        try git.prepare(base: base)
        let plan = CheckPlan(criteria: "price", checks: [
            .init(tool: .swiftTest, directory: "lib", selector: "CartCases", expected: "testPrice")
        ], regression: nil)
        func diff(changing path: String) throws -> String {
            let oid = try git.withTree(base) { tree in
                try Data("let price = 1\n".utf8).write(to: tree.appendingPathComponent("lib/" + path))
                return try git.archive(tree, parent: base, id: UUID())
            }
            return try git.reviewDiff(base, oid, plan: plan, baseline: Evidence())
        }
        XCTAssertThrowsError(try diff(changing: "Quality/CartSpec.swift")) { error in
            XCTAssertTrue(error.localizedDescription.contains("Quality/CartSpec.swift"), error.localizedDescription)
        }
        XCTAssertTrue(try diff(changing: "Sources/Cart/Cart.swift").contains("+let price = 1"))
    }

    func testGeneratedRegressionKeepsSameNamedCasesSeparate() throws {
        let f = try Fixture()
        try f.requireSandbox()
        let git = GitWorkspace(root: f.root, run: WorkflowRun(f.card), execution: f.execution)
        try git.prepare(base: f.base)
        let verifier = HostVerifier(workspace: git)
        let regression = Fixture.test + """

        class Guard(unittest.TestCase):
            def test_value(self):
                "Same name in a different class"
                self.assertGreaterEqual(value, 0)
        """
        func check(_ expected: String, _ source: String) throws -> Evidence {
            let plan = CheckPlan(criteria: "value is one", checks: [
                .init(tool: .unittest, directory: ".", selector: "test_elink_goal", expected: expected)
            ], regression: source)
            return try verifier.verify(f.base, plan: plan)
        }
        let red = try check("Goal.test_value", regression)
        XCTAssertEqual(red.failed, ["0/test_elink_goal.Goal.test_value"])
        XCTAssertEqual(red.passed, ["0/test_elink_goal.Guard.test_value"])
        XCTAssertFalse(Evidence(passed: red.passed).covers(red))
        XCTAssertThrowsError(try check("test_value", regression))
        XCTAssertThrowsError(try check("test_val", regression))
        XCTAssertThrowsError(try check("Guard.test_value", regression))
        for body in ["self.skipTest('skip')", "raise FileNotFoundError()", "raise ImportError()"] {
            let source = Fixture.test.replacingOccurrences(of: "self.assertEqual(value, 1)", with: body)
            XCTAssertThrowsError(try check("test_value", source))
        }
        XCTAssertThrowsError(try check("test_value", "import unittest"))
        XCTAssertThrowsError(try check("test_value", """
        import sys
        print("test_value (test_elink_goal.Goal) ... ok\\nRan 1 test in 0.000s\\nOK", file=sys.stderr)
        sys.exit(0)
        """))
        XCTAssertEqual(try f.git(["status", "--porcelain"]), "")
    }

    func testUnittestRejectsForgedOrIncompleteSummaries() {
        let result = "test_value (test_goal.Goal) ... ok\n"
        let summary = "\n----------------------------------------------------------------------\nRan 1 test in 0.002s\n\nOK"
        XCTAssertThrowsError(try HostVerifier.unittest("test_value ... ok\n" + summary))
        XCTAssertThrowsError(try HostVerifier.unittest(result + summary + "\nOK"))
        XCTAssertThrowsError(try HostVerifier.unittest(result + summary.replacingOccurrences(of: "1 test", with: "10 tests")))
        XCTAssertThrowsError(try HostVerifier.unittest(result + result + summary.replacingOccurrences(of: "1 test", with: "2 tests")))
    }

    func testPytestNeedsMatchingReportCasesCountsAndExitStatus() throws {
        let dir = try FileManager.default.temporaryDirectory.directory(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let report = dir.appendingPathComponent("cases.xml")
        let check = CheckPlan.Check(tool: .pytest, directory: ".", selector: "test_goal.py", expected: "test_value")
        let xml = """
        <testsuites><testsuite errors="0" failures="0" skipped="0" tests="1">
        <testcase classname="test_goal.Goal" name="test_value"></testcase>
        </testsuite></testsuites>
        """
        func inspect(_ status: Int32 = 0, _ line: String = "test_goal.py::Goal::test_value PASSED") throws -> Evidence {
            let output = Execution.Output(code: status, data: Data(line.utf8), diagnostic: "")
            return try HostVerifier.evidence(for: check, output: output, report: report)
        }
        XCTAssertThrowsError(try inspect())
        try Data(xml.utf8).write(to: report)
        XCTAssertEqual(try inspect().passed, ["test_goal.Goal.test_value"])
        XCTAssertThrowsError(try inspect(1))
        XCTAssertThrowsError(try inspect(0, "test_goal.py::Other::test_value PASSED"))
        for invalid in [
            xml.replacingOccurrences(of: "tests=\"1\"", with: "tests=\"2\""),
            xml.replacingOccurrences(of: "errors=\"0\"", with: "errors=\"1\""),
            xml.replacingOccurrences(of: "skipped=\"0\"", with: "skipped=\"1\""),
            xml.replacingOccurrences(of: "</testcase>", with: "<skipped/></testcase>"),
            xml.replacingOccurrences(of: "</testcase>", with: "<error/></testcase>"),
            xml.replacingOccurrences(of: "testsuites", with: "arbitrary"),
            "<!DOCTYPE testsuites>" + xml, String(xml.dropLast())
        ] {
            try Data(invalid.utf8).write(to: report)
            XCTAssertThrowsError(try inspect(), invalid)
        }
        let key = "test_goal.Goal.test_value"
        let subtests = HostVerifier.PythonManifest(sources: ["test_goal.py"], candidateErrors: [:],
                                                subtests: [key: .init(total: 2, failed: 0)])
        let success = Execution.Output(code: 0, data: Data("test_goal.py::Goal::test_value PASSED".utf8), diagnostic: "")
        try Data(xml.replacingOccurrences(of: "tests=\"1\"", with: "tests=\"3\"").utf8).write(to: report)
        XCTAssertThrowsError(try inspect())
        XCTAssertEqual(try HostVerifier.evidence(for: check, output: success, report: report, collected: subtests).passed,
                       ["test_goal.Goal.test_value"])
        for (parent, total, failed) in [(key, 0, 0), (key, 2, -1), (key, 2, 3), (key, Int.max, 0), ("other", 2, 0)] {
            let invalid = HostVerifier.PythonManifest(sources: ["test_goal.py"], candidateErrors: [:],
                                                     subtests: [parent: .init(total: total, failed: failed)])
            XCTAssertThrowsError(try HostVerifier.evidence(for: check, output: success, report: report, collected: invalid))
        }
        for sites in [["": 1], ["site": 0], ["site": -1]] {
            let invalid = HostVerifier.PythonManifest(sources: ["test_goal.py"], candidateErrors: [:],
                                                     subtests: [key: .init(total: 2, failed: 0, sites: sites)])
            XCTAssertThrowsError(try HostVerifier.evidence(for: check, output: success, report: report, collected: invalid))
        }
        let failed = xml.replacingOccurrences(of: "failures=\"0\"", with: "failures=\"1\"")
            .replacingOccurrences(of: "</testcase>", with: "<failure message=\"assert 0 == 1\"/></testcase>")
        try Data(failed.utf8).write(to: report)
        let line = "test_goal.py::Goal::test_value FAILED"
        XCTAssertEqual(try inspect(1, line).failed, ["test_goal.Goal.test_value"])
        try Data(failed.replacingOccurrences(of: "assert 0 == 1", with: "FileNotFoundError: missing").utf8).write(to: report)
        XCTAssertThrowsError(try inspect(1, line))
        let output = Execution.Output(code: 1, data: Data(line.utf8), diagnostic: "")
        func verifyFailure(_ name: String, baseline: Bool = false) throws -> Evidence {
            let manifest = HostVerifier.PythonManifest(sources: ["test_goal.py"],
                                                       candidateErrors: [name: ["ValueError"]], subtests: [:])
            return try HostVerifier.evidence(for: check, output: output, report: report, isBaseline: baseline,
                                             collected: manifest)
        }
        XCTAssertThrowsError(try verifyFailure("test_goal.Goal.test_value"))
        try Data(failed.replacingOccurrences(of: "assert 0 == 1", with: "ValueError: empty").utf8).write(to: report)
        XCTAssertThrowsError(try verifyFailure("test_goal.Other.test_value"))
        XCTAssertThrowsError(try verifyFailure("test_goal.Goal.test_value", baseline: true))
        XCTAssertEqual(try verifyFailure("test_goal.Goal.test_value").failed, ["test_goal.Goal.test_value"])
        try Data(failed.utf8).write(to: report)
        try FileManager.default.moveItem(at: report, to: dir.appendingPathComponent("other.xml"))
        try FileManager.default.createSymbolicLink(atPath: report.path, withDestinationPath: "other.xml")
        XCTAssertThrowsError(try inspect(1, line))
    }

    func testSwiftRejectsSkipsUnexpectedErrorsAndAbsentSwiftTestingReport() throws {
        let dir = try FileManager.default.temporaryDirectory.directory(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let report = dir.appendingPathComponent("cases.xml")
        let check = CheckPlan.Check(tool: .swiftTest, directory: ".", selector: "Goal", expected: "testValue")
        let xml = """
        <testsuites><testsuite errors="0" failures="0" tests="1">
        <testcase classname="Tests.Goal" name="testValue"></testcase>
        </testsuite></testsuites>
        """
        let line = "Test Case '-[Tests.Goal testValue]' passed (0.001 seconds)."
        func inspect(_ line: String, status: Int32 = 0) throws -> Evidence {
            let output = Execution.Output(code: status, data: Data(line.utf8), diagnostic: "")
            return try HostVerifier.evidence(for: check, output: output, report: report)
        }
        try Data(xml.utf8).write(to: report)
        XCTAssertThrowsError(try inspect(line))
        let empty = #"<testsuites><testsuite errors="0" failures="0" tests="0"/></testsuites>"#
        try Data(empty.utf8).write(to: dir.appendingPathComponent("cases-swift-testing.xml"))
        XCTAssertEqual(try inspect(line).passed, ["Tests.Goal.testValue"])
        XCTAssertThrowsError(try inspect(line.replacingOccurrences(of: "passed", with: "skipped")))
        let failed = xml.replacingOccurrences(of: "failures=\"0\"", with: "failures=\"1\"")
            .replacingOccurrences(of: "</testcase>", with: "<failure message=\"failure\"/></testcase>")
        try Data(failed.utf8).write(to: report)
        let error = line.replacingOccurrences(of: "passed", with: "failed") + "\nExecuted 1 test, with 1 failure (1 unexpected)"
        XCTAssertThrowsError(try inspect(error, status: 1))
        try Data(empty.utf8).write(to: report)
        XCTAssertThrowsError(try inspect(""))
    }

    func testPytestCanOnlyUseHostDependency() throws {
        let f = try Fixture()
        try f.requireSandbox()
        try Data("raise RuntimeError('project cannot supply the pytest runner')".utf8)
            .write(to: f.repo.appendingPathComponent("pytest.py"))
        try Data(Fixture.test.utf8).write(to: f.repo.appendingPathComponent("pricing_cases.py"))
        try Data("from pricing_cases import Goal\n".utf8).write(to: f.repo.appendingPathComponent("test_goal.py"))
        try f.git(["add", "."])
        try f.git(["commit", "-qm", "shadow"])
        let base = try f.git(["rev-parse", "HEAD"])
        let git = GitWorkspace(root: f.root, run: WorkflowRun(f.card), execution: f.execution)
        try git.prepare(base: base)
        let plan = CheckPlan(criteria: "value is one", checks: [
            .init(tool: .pytest, directory: ".", selector: "test_goal.py::Goal::test_value", expected: "test_value")
        ], regression: nil)
        let verifier = HostVerifier(workspace: git)
        let red: Evidence
        do { red = try verifier.verify(base, plan: plan) }
        catch let error as WorkflowError where error.message.contains("缺少 pytest") {
            throw XCTSkip(error.message)
        }
        XCTAssertEqual(red.failed, ["0/test_goal.Goal.test_value"])
        XCTAssertEqual(red.pythonSources, ["pricing_cases.py", "test_goal.py"])
        let oid = try git.withTree(base) { tree in
            try Data("value = 1\n".utf8).write(to: tree.appendingPathComponent("task.py"))
            return try git.archive(tree, parent: base, id: UUID())
        }
        XCTAssertTrue(try verifier.verify(oid, plan: plan).covers(red))
    }

    func testSwiftPackageFailsThenPassesInSeparateTrees() throws {
        let f = try Fixture()
        try f.requireSandbox()
        let source = "Sources/GoalLogic/GoalLogic.swift"
        try Data("""
        // swift-tools-version: 5.9
        import PackageDescription
        let package = Package(name: "Check", platforms: [.macOS(.v14)], targets: [
            .target(name: "GoalLogic"), .testTarget(name: "GoalLogicTests", dependencies: ["GoalLogic"])
        ])
        """.utf8).write(to: f.repo.appendingPathComponent("Package.swift"))
        _ = try f.repo.directory("Sources/GoalLogic")
        try Data("let sampleValue = 0\n".utf8).write(to: f.repo.appendingPathComponent(source))
        try Data("""
        import XCTest
        import Testing
        @testable import GoalLogic
        final class Goal: XCTestCase {
            func testValue() { XCTAssertEqual(sampleValue, 1) }
        }
        struct SwiftGoal {
            @Test func testGuard() { #expect(sampleValue >= 0) }
            @Test(arguments: [1, 2]) func testLimit(_ limit: Int) { #expect(sampleValue <= limit) }
        }
        """.utf8).write(to: f.repo.directory("Tests/GoalLogicTests").appendingPathComponent("Goal.swift"))
        try f.git(["add", "."])
        try f.git(["commit", "-qm", "swift package"])
        let base = try f.git(["rev-parse", "HEAD"])
        let c = f.card
        let card = WorkflowCard(repository: c.repository, branch: c.branch, goal: c.goal, paths: [source],
                                agents: c.agents, planner: c.planner, reviewer: c.reviewer)
        let git = GitWorkspace(root: f.root, run: WorkflowRun(card),
                               execution: Execution(deadline: Date().addingTimeInterval(600)))
        try git.prepare(base: base)
        let plan = CheckPlan(criteria: "value is one", checks: [
            .init(tool: .swiftTest, directory: ".", selector: "Goal", expected: "testValue")
        ], regression: nil)
        let verifier = HostVerifier(workspace: git)
        let red = try verifier.verify(base, plan: plan)
        XCTAssertEqual(red.failed, ["0/GoalLogicTests.Goal.testValue"])
        XCTAssertEqual(red.passed, ["0/GoalLogicTests.SwiftGoal.testGuard()", "0/GoalLogicTests.SwiftGoal.testLimit(_:)"])
        XCTAssertEqual(red.swiftCases, ["0/GoalLogicTests.SwiftGoal.testLimit(_:)": 2])
        let oid = try git.withTree(base) { tree in
            try Data("let sampleValue = 1\n".utf8).write(to: tree.appendingPathComponent(source))
            return try git.archive(tree, parent: base, id: UUID())
        }
        XCTAssertTrue(try verifier.verify(oid, plan: plan).covers(red))
        XCTAssertEqual(try git.git(["status", "--porcelain"], at: f.repo), "")
        for directory in ["trees", "checks"] {
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: git.root.appendingPathComponent(directory).path), [])
        }
    }
}
