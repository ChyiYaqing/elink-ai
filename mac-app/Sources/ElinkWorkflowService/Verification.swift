import Foundation
import WorkflowProtocol

/// 规划模型只能从宿主已实现的测试适配器中选择，不能提交 shell、环境变量或可执行路径。
struct CheckPlan: Codable, Equatable {
    struct Check: Codable, Equatable {
        enum Tool: String, Codable { case unittest, pytest, swiftTest }
        let tool: Tool
        let directory: String
        let selector: String
        let expected: String
    }
    let criteria: String
    let checks: [Check]
    let regression: String?

    func protects(_ file: String) -> Bool {
        let path = file.lowercased()
        return checks.contains { check in
            let root = check.directory == "." ? "" : check.directory.lowercased() + "/"
            guard path.hasPrefix(root) else { return false }
            let relative = path.dropFirst(root.count)
            let selector = check.selector.lowercased()
            switch check.tool {
            case .unittest:
                guard relative.hasSuffix(".py") else { return false }
                let module = selector.replacingOccurrences(of: ".", with: "/")
                var stem = relative.dropLast(3)
                if stem.hasSuffix("/__init__") { stem = stem.dropLast("/__init__".count) }
                return module == stem || module.hasPrefix(stem + "/")
            case .pytest:
                // 目录可以同时包含业务源码。所收集的测试文件由基线的 pythonSources 精确保护。
                let selected = selector.components(separatedBy: "::")[0]
                let entry = selected.split(separator: "/").filter { $0 != "." }.joined(separator: "/")
                return relative == entry
            case .swiftTest:
                return relative.hasSuffix(".xctestplan")
            }
        }
    }

    func validate() throws {
        guard (1...4).contains(checks.count), !criteria.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              criteria.utf8.count <= 3000, (regression?.utf8.count ?? 0) <= 24_000 else {
            throw WorkflowError("验收计划缺少目标或超出限制")
        }
        for c in checks {
            guard (c.directory == "." || GitWorkspace.allowedPath(c.directory)),
                  !c.expected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  c.expected.count <= 180, c.selector.count <= 300,
                  !c.selector.hasPrefix("-"), !c.selector.hasPrefix("/"), !c.selector.contains(".."),
                  c.selector.wholeMatch(of: #/[A-Za-z0-9._:/-]+/#) != nil else {
                throw WorkflowError("验收计划包含无效的测试选择器或路径")
            }
        }
        if regression != nil {
            guard checks.contains(where: { $0.tool == .unittest && $0.selector == "test_elink_goal" }) else {
                throw WorkflowError("生成的回归用例没有对应的验收检查")
            }
        }
    }
}

struct Evidence: Codable, Equatable {
    struct Subtests: Codable, Equatable {
        let total: Int
        let failed: Int
        var sites: [String: Int]?
    }

    var passed: [String] = []
    var failed: [String] = []
    // 冻结测试入口和实际定义测试的模块，覆盖自定义收集、转导入和继承。
    var pythonSources: [String]?
    // 键与父用例一致，包含验收检查序号。两次基线即使同一父用例失败，也要核对失败数。
    var subtests: [String: Subtests]?
    // Swift Testing 的 XML 只列方法，参数用例数来自该方法的控制台结束记录。
    var swiftCases: [String: Int]?
    var description: String {
        let count = "\(passed.count)/\(failed.count + passed.count)"
        return failed.isEmpty ? count + " 通过" : count + " · " + failed.prefix(5).joined(separator: ", ")
    }

    func covers(_ baseline: Evidence) -> Bool {
        failed.isEmpty && !passed.isEmpty && Set(baseline.passed + baseline.failed).isSubset(of: Set(passed))
            && Set(baseline.pythonSources ?? []).isSubset(of: Set(pythonSources ?? []))
            && (baseline.swiftCases ?? [:]).allSatisfy { (swiftCases?[$0.key] ?? 0) >= $0.value }
            && (baseline.subtests ?? [:]).allSatisfy { name, counts in
                guard let current = subtests?[name], current.total >= counts.total else { return false }
                return (counts.sites ?? [:]).allSatisfy { (current.sites?[$0.key] ?? 0) >= $0.value }
            }
    }
}

struct HostVerifier {
    let workspace: GitWorkspace

    private struct SwiftPackage: Decodable {
        struct Target: Decodable {
            let type: String
            let path: String
            let sources: [String]
        }
        let path: String
        let targets: [Target]
    }

    // 从冻结基线读取实际测试源，包括自定义路径和不含 Tests 字样的辅助文件。
    func swiftTestSources(base: String, directory: String) throws -> Set<String> {
        let swift = try developerTool("swift")
        return try workspace.withTree(base) { tree in
            let rootPath = tree.physicalPath
            let cwd = tree.appendingPathComponent(directory).standardizedFileURL
            guard cwd.resolvingSymlinksInPath().path == cwd.path else { throw WorkflowError("测试目录不可用") }
            let home = try workspace.root.directory("checks/" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: home) }
            let args = Sandbox.arguments(worktree: tree, home: home, binary: swift, role: nil)
                + ["package", "--disable-automatic-resolution", "--disable-sandbox", "--scratch-path",
                   home.appendingPathComponent("build").path, "describe", "--type", "json"]
            let output = try workspace.execution.run(Sandbox.path, args, in: cwd,
                                                     environment: swiftEnvironment(home: home), timeout: 600)
            guard output.code == 0, let package = try? JSONDecoder().decode(SwiftPackage.self, from: output.data),
                  package.path == rootPath || package.path.hasPrefix(rootPath + "/"),
                  package.targets.contains(where: { $0.type == "test" }) else {
                throw WorkflowError("无法核对基线的 SwiftPM 测试目标")
            }
            var files: Set<String> = []
            for target in package.targets where target.type == "test" {
                let root = URL(fileURLWithPath: package.path).appendingPathComponent(target.path)
                for source in target.sources {
                    let path = root.appendingPathComponent(source).physicalPath
                    guard path.hasPrefix(rootPath + "/") else { throw WorkflowError("测试源文件超出工作树") }
                    files.insert(String(path.dropFirst(rootPath.count + 1)))
                }
            }
            return files
        }
    }

    private func swiftEnvironment(home: URL) -> [String: String] {
        var env = Sandbox.environment(home: home)
        let developer = "/Applications/Xcode.app/Contents/Developer"
        env["DEVELOPER_DIR"] = developer
        env["SDKROOT"] = developer + "/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
        env["xcrun_nocache"] = "1"
        env["CLANG_MODULE_CACHE_PATH"] = home.appendingPathComponent("modules").path
        return env
    }

    func verify(_ oid: String, plan: CheckPlan, changedFrom base: String? = nil) throws -> Evidence {
        try plan.validate()
        var changed: [String] = []
        if let base, plan.checks.contains(where: { $0.tool != .swiftTest }) {
            changed = try workspace.git(["diff", "--name-only", "--no-renames", "--diff-filter=AM", "-z", base, oid])
                .split(separator: "\0").map(String.init)
        }
        var result = Evidence()
        for (index, check) in plan.checks.enumerated() {
            let evidence = try workspace.withTree(oid) { tree in
                try run(check, in: tree, regression: plan.regression, changed: changed, isBaseline: base == nil)
            }
            result.passed += evidence.passed.map { "\(index)/" + $0 }
            result.failed += evidence.failed.map { "\(index)/" + $0 }
            if let files = evidence.pythonSources { result.pythonSources = (result.pythonSources ?? []) + files }
            if let subtests = evidence.subtests {
                if result.subtests == nil { result.subtests = [:] }
                for (name, counts) in subtests { result.subtests?["\(index)/" + name] = counts }
            }
            if let cases = evidence.swiftCases {
                if result.swiftCases == nil { result.swiftCases = [:] }
                for (name, count) in cases { result.swiftCases?["\(index)/" + name] = count }
            }
        }
        return result
    }

    struct PythonManifest: Decodable {
        let sources: [String]
        let candidateErrors: [String: [String?]]
        let subtests: [String: Evidence.Subtests]
    }

    private static let pythonCollector = """
        import contextlib, functools, inspect, json, os, sys, unittest
        root, manifest = sys.argv.pop(1), sys.argv.pop(1)
        changed = {os.path.realpath(path) for path in json.load(sys.stdin)}
        def candidate_error(kind, frame):
            while frame and frame.tb_next:
                frame = frame.tb_next
            return (frame and kind in (ValueError, TypeError, IndexError, KeyError, ZeroDivisionError)
                    and os.path.realpath(frame.tb_frame.f_code.co_filename) in changed)

        sources = set()
        def record(obj):
            path = inspect.getsourcefile(inspect.unwrap(obj))
            if not path or not os.path.isfile(path):
                raise RuntimeError("unknown test source")
            sources.add(os.path.relpath(os.path.realpath(path), root))

        subtests = {}
        # 内层失败会使 unittest 省略外层成功回调。另按嵌套位置统计实际进入次数，不冻结业务参数值。
        active = []
        @contextlib.contextmanager
        def entered(manager, site):
            with manager as value:
                active.append(site)
                try:
                    counts = subtests.setdefault(parent, dict(total=0, failed=0))
                    sites = counts.setdefault("sites", {})
                    key = json.dumps(active)
                    sites[key] = sites.get(key, 0) + 1
                    yield value
                finally:
                    active.pop()

        def tracked(method):
            @functools.wraps(method)
            def invoke(*args, **kwargs):
                caller = sys._getframe(1)
                path = os.path.relpath(os.path.realpath(caller.f_code.co_filename), root)
                return entered(method(*args, **kwargs), (path, caller.f_lineno))
            return invoke

        unittest.TestCase.subTest = tracked(unittest.TestCase.subTest)

        def record_subtest(name, failed):
            counts = subtests.setdefault(name, dict(total=0, failed=0))
            counts["total"] += 1
            if failed:
                counts["failed"] += 1

        def finish(status, errors=None):
            for counts in subtests.values():
                entries = sum(counts.get("sites", {}).values())
                if counts["total"] > entries or (not counts["failed"] and counts["total"] != entries):
                    raise RuntimeError("subtest results do not match entered scopes")
            with open(manifest, "x", encoding="utf-8") as file:
                json.dump(dict(sources=sorted(sources), subtests=subtests, candidateErrors=errors or {}), file)
            sys.exit(status)

        """

    private func run(_ check: CheckPlan.Check, in tree: URL, regression: String?, changed: [String],
                     isBaseline: Bool) throws -> Evidence {
        let directory = tree.appendingPathComponent(check.directory).standardizedFileURL
        guard directory.resolvingSymlinksInPath().path == directory.path,
              FileManager.default.fileExists(atPath: directory.path) else { throw WorkflowError("测试目录不可用") }
        let home = try workspace.root.directory("checks/" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let report = home.appendingPathComponent(check.tool == .unittest ? "cases.txt" : "cases.xml")
        let manifest = home.appendingPathComponent("sources.json")
        let binary: String
        let args: [String]
        var env = Sandbox.environment(home: home)
        let input = check.tool == .swiftTest ? Data() : try encoded(changed.map { tree.appendingPathComponent($0).path })
        switch check.tool {
        case .unittest:
            let generated = check.selector == "test_elink_goal" ? regression : nil
            if let generated {
                try Data(generated.utf8).write(to: directory.appendingPathComponent("test_elink_goal.py"),
                                               options: .withoutOverwriting)
            }
            binary = try developerTool("python3")
            // 按父用例统计 subTest。仅将明确起源于本次改动的计算异常视作候选失败。
            args = ["-I", "-B", "-c", Self.pythonCollector + """
                import importlib.util
                class Result(unittest.TextTestResult):
                    def startTest(self, test):
                        global parent
                        parent = test.id()
                        record(type(test))
                        record(getattr(test, test._testMethodName))
                        super().startTest(test)

                    def addFailure(self, test, err):
                        if not any(case is test for case, _ in self.failures):
                            super().addFailure(test, err)

                    def addSubTest(self, test, subtest, err):
                        record_subtest(test.id(), err is not None)
                        if err is None:
                            return
                        if issubclass(err[0], test.failureException):
                            self.addFailure(test, err)
                        else:
                            self.addError(test, err)

                    def addError(self, test, err):
                        kind, _, frame = err
                        if candidate_error(kind, frame):
                            self.addFailure(test, err)
                        else:
                            super().addError(test, err)

                sys.path.insert(0, ".")
                if sys.argv.pop(1) == "generated":
                    spec = importlib.util.find_spec("test_elink_goal")
                    if not spec or not spec.origin or not os.path.samefile(spec.origin, "test_elink_goal.py"):
                        raise ImportError("generated unittest is shadowed")
                with open(sys.argv.pop(1), "x", encoding="utf-8") as report:
                    runner = unittest.TextTestRunner(stream=report, verbosity=2, descriptions=False, resultclass=Result)
                    program = unittest.main(module=None, testRunner=runner, exit=False)
                finish(not program.result.wasSuccessful())
                """, tree.physicalPath, manifest.path, generated == nil ? "module" : "generated", report.path, check.selector]
        case .pytest:
            binary = FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/python3")
                ? "/opt/homebrew/bin/python3" : try developerTool("python3")
            args = ["-I", "-B", "-c", Self.pythonCollector + """
                import pytest
                if hasattr(pytest, "Subtests"):
                    pytest.Subtests.test = tracked(pytest.Subtests.test)

                def case_name(nodeid):
                    path, case = nodeid.split("::", 1)
                    method, bracket, params = case.partition("[")
                    return path.removesuffix(".py").replace("/", ".") + "." + method.replace("::", ".") + bracket + params

                class Sources:
                    candidate_errors = {}

                    @pytest.hookimpl(tryfirst=True)
                    def pytest_load_initial_conftests(self, early_config):
                        paths = early_config.getini("pythonpath")
                        if not paths:
                            paths = [early_config.rootpath / p for p in (".", "src", "elink-agent/src")]
                            sys.path[:0] = [str(p) for p in paths if p.is_dir()]
                        if any(os.path.commonpath([root, os.path.realpath(p)]) != root for p in paths):
                            raise pytest.UsageError("pythonpath outside worktree")

                    def pytest_collection_finish(self, session):
                        for item in session.items:
                            record(item.obj)
                            if item.cls is not None:
                                record(item.cls)

                    @pytest.hookimpl(tryfirst=True)
                    def pytest_runtest_setup(self, item):
                        global parent
                        parent = case_name(item.nodeid)

                    def pytest_runtest_logreport(self, report):
                        if not isinstance(report, getattr(pytest, "SubtestReport", ())):
                            return
                        if report.passed or report.failed:
                            record_subtest(case_name(report.nodeid), report.failed)

                    @pytest.hookimpl(hookwrapper=True)
                    def pytest_runtest_makereport(self, item, call):
                        report = (yield).get_result()
                        error = call.excinfo
                        if call.when == "call" and report.failed:
                            kind = None
                            if error is not None and candidate_error(error.type, error.value.__traceback__):
                                kind = error.type.__name__
                            self.candidate_errors.setdefault(case_name(report.nodeid), []).append(kind)

                collector = Sources()
                status = pytest.main(sys.argv[1:], plugins=[collector])
                finish(status, collector.candidate_errors)
                """, tree.physicalPath, manifest.path, "-p", "no:cacheprovider", "-o", "addopts=",
                    "-o", "console_output_style=classic",
                    "-v", "--color=no", "--junitxml", report.path, check.selector]
        case .swiftTest:
            binary = try developerTool("swift")
            env = swiftEnvironment(home: home)
            // 宿主外层已隔离整个进程组。SwiftPM 再次套用沙箱会失败，Swift Build 会写到独立 TMPDIR 之外。
            args = ["test", "--disable-automatic-resolution", "--disable-sandbox", "--build-system", "native",
                    "--enable-xctest", "--enable-swift-testing", "--parallel", "--num-workers", "1", "--verbose", "--scratch-path",
                    home.appendingPathComponent("build").path, "--filter", check.selector, "--xunit-output", report.path]
        }
        let prefix = Sandbox.arguments(worktree: tree, home: home, binary: binary, role: nil)
        let output = try workspace.execution.run(Sandbox.path, prefix + args, in: directory,
                                                 environment: env, input: input, timeout: 600)
        let collected = check.tool == .swiftTest ? nil
            : try? JSONDecoder().decode(PythonManifest.self, from: Self.read(manifest))
        var evidence = try Self.evidence(for: check, output: output, report: report, directory: directory,
                                         isBaseline: isBaseline, collected: collected)
        if check.tool != .swiftTest {
            guard let files = collected?.sources, !files.isEmpty, files.allSatisfy(GitWorkspace.allowedPath) else {
                throw WorkflowError("无法核对工作树中的 Python 测试源文件")
            }
            evidence.pythonSources = Set(files + (evidence.pythonSources ?? [])).sorted()
        }
        return evidence
    }

    static func evidence(for check: CheckPlan.Check, output: Execution.Output, report: URL,
                         directory: URL? = nil, isBaseline: Bool = true, collected: PythonManifest? = nil) throws -> Evidence {
        if check.tool == .pytest, output.diagnostic.contains("No module named 'pytest'") {
            throw WorkflowError("宿主 Python 缺少 pytest，无法执行验收")
        }
        let subtests = collected?.subtests ?? [:]
        guard subtests.values.allSatisfy({ counts in
            counts.total > 0 && counts.failed >= 0 && counts.failed <= counts.total
                && (counts.sites ?? [:]).allSatisfy { !$0.key.isEmpty && $0.value > 0 }
        }) else {
            throw WorkflowError("子测试计数无效")
        }
        var evidence: Evidence
        switch check.tool {
        case .unittest:
            evidence = try unittest(String(decoding: read(report), as: UTF8.self))
        case .pytest:
            evidence = try Report.parse(read(report), tool: .pytest, subtests: subtests,
                                        candidateErrors: isBaseline ? [:] : collected?.candidateErrors ?? [:])
            // pytest 控制台以执行目录为起点，JUnit classname 以项目 rootdir 为起点。
            var prefix = ""
            var subproject = ""
            if let header = output.text.split(separator: "\n").first(where: { $0.hasPrefix("rootdir: /") }) {
                let root = URL(fileURLWithPath: String(header.dropFirst("rootdir: ".count))).physicalPath
                let cwd = directory?.physicalPath ?? URL(fileURLWithPath: root).appendingPathComponent(check.directory).standardizedFileURL.path
                if cwd.hasPrefix(root + "/") {
                    let nested = String(cwd.dropFirst(root.count + 1))
                    guard check.directory == nested || check.directory.hasSuffix("/" + nested) else {
                        throw WorkflowError("pytest 测试根目录超出工作树")
                    }
                    prefix = nested.replacingOccurrences(of: "/", with: ".") + "."
                } else if root.hasPrefix(cwd + "/") {
                    subproject = String(root.dropFirst(cwd.count + 1)) + "/"
                } else if cwd != root { throw WorkflowError("pytest 测试根目录不符") }
            }
            let files = try confirm(evidence, in: output.text, tool: .pytest, prefix: prefix, subproject: subproject).files
            // pytest 执行 unittest.subTest 时父用例可能显示 PASSED。先核对父用例原始状态，再归并子测试。
            evidence.failed += evidence.passed.filter { (subtests[$0]?.failed ?? 0) > 0 }
            evidence.passed.removeAll { (subtests[$0]?.failed ?? 0) > 0 }
            evidence.pythonSources = files.map { check.directory == "." ? $0 : check.directory + "/" + $0 }
        case .swiftTest:
            evidence = try Report.parse(read(report), tool: .swiftTest)
            let testing = report.deletingLastPathComponent().appendingPathComponent("cases-swift-testing.xml")
            let other = try Report.parse(read(testing), tool: .swiftTest, multipleIssues: true)
            let counts = try confirm(evidence, in: output.text, tool: .swiftTest, testing: other).swiftCases
            if !counts.isEmpty { evidence.swiftCases = counts }
            evidence.passed += other.passed
            evidence.failed += other.failed
        }
        let cases = evidence.passed + evidence.failed
        if !subtests.isEmpty {
            let failures = Set(evidence.failed)
            guard Set(subtests.keys).isSubset(of: Set(cases)),
                  subtests.allSatisfy({ $0.value.failed == 0 || failures.contains($0.key) }) else {
                throw WorkflowError("子测试与父用例不符")
            }
            evidence.subtests = subtests
        }
        let expected = caseName(check.expected)
        func method(_ name: String) -> String { String(name.prefix(while: { $0 != "[" && $0 != "(" })) }
        let target = cases.filter { name in
            name == expected || name.hasSuffix("." + expected)
                || method(name) == expected || method(name).hasSuffix("." + expected)
        }
        guard (1...5000).contains(cases.count), Set(cases).count == cases.count,
              Set(target.map(method)).count == 1,
              !isBaseline || evidence.failed.isEmpty || !Set(target).isDisjoint(with: evidence.failed),
              output.code == (evidence.failed.isEmpty ? 0 : 1) else {
            throw WorkflowError("没有命中预期用例，或报告与退出状态不符")
        }
        evidence.passed.sort()
        evidence.failed.sort()
        return evidence
    }

    private static func read(_ report: URL) throws -> Data {
        let invalid = WorkflowError("未生成有效的测试报告，请检查宿主依赖和隔离权限")
        let fd = open(report.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw invalid }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              (1...2_000_000).contains(info.st_size), let data = try file.read(upToCount: 2_000_001),
              data.count == info.st_size else { throw invalid }
        return data
    }

    // 参数 ID 是用例名的一部分，只有方括号前的分隔符属于模块或方法路径。
    private static func caseName(_ name: String) -> String {
        let end = name.firstIndex(of: "[") ?? name.endIndex
        return name[..<end].replacingOccurrences(of: "::", with: ".").replacingOccurrences(of: "/", with: ".") + name[end...]
    }

    // SwiftPM 的 XCTest XML 会把 XCTSkip 标作通过，抛出的环境异常也只记为 failure。
    private static func confirm(_ report: Evidence, in output: String, tool: CheckPlan.Check.Tool,
                                testing: Evidence = Evidence(), prefix: String = "", subproject: String = "")
        throws -> (files: [String], swiftCases: [String: Int]) {
        var seen = Evidence()
        var swift = Evidence()
        var files: Set<String> = []
        var counts: [String: Int] = [:]
        func shortName(_ name: String) -> String { String(name.split(separator: ".").last ?? "") }
        let qualified = Dictionary(grouping: testing.passed + testing.failed, by: shortName)
        for line in output.split(separator: "\n") {
            if tool == .pytest {
                guard let test = line.wholeMatch(of: #/(.+?)\.py::(.+) (PASSED|FAILED)/#) else { continue }
                let file = String(test.1) + ".py"
                guard GitWorkspace.allowedPath(file), file.hasPrefix(subproject) else {
                    throw WorkflowError("pytest 测试路径无效")
                }
                files.insert(file)
                let name = prefix + test.1.dropFirst(subproject.count).replacingOccurrences(of: "/", with: ".") + "." +
                    caseName(String(test.2))
                if test.3 == "PASSED" { seen.passed.append(name) } else { seen.failed.append(name) }
            } else {
                if line.contains(" skipped (") || line.contains(" test skipped ") || line.contains(" tests skipped ")
                    || (line.contains(" unexpected)") && !line.contains("(0 unexpected)")) {
                    throw WorkflowError("XCTest 跳过用例或执行出现意外错误")
                }
                if let test = line.wholeMatch(of: #/[✔✘] Test (?:".*" \(aka '([^']+\))'\)|(\S+\)))(?: with (\d+) test cases?)? (passed|failed) after .+/#),
                   let method = test.1 ?? test.2 {
                    let name = String(method)
                    if test.3 != nil || !name.hasSuffix("()") {
                        guard let raw = test.3, let count = Int(raw), count > 0,
                              let matches = qualified[name], matches.count == 1 else {
                            throw WorkflowError("无法核对 Swift Testing 参数用例数或所属方法")
                        }
                        counts[matches[0]] = count
                    }
                    if test.4 == "passed" { swift.passed.append(name) } else { swift.failed.append(name) }
                }
                guard let test = line.wholeMatch(of: #/Test Case '-\[([^ ]+) ([^\]]+)\]' (passed|failed) \(.+\)\./#) else { continue }
                let name = "\(test.1).\(test.2)"
                if test.3 == "passed" { seen.passed.append(name) } else { seen.failed.append(name) }
            }
        }
        guard seen == report, swift.passed.sorted() == testing.passed.map(shortName).sorted(),
              swift.failed.sorted() == testing.failed.map(shortName).sorted() else {
            throw WorkflowError("实际执行用例与测试报告不符")
        }
        return (files.sorted(), counts)
    }

    // /usr/bin 的工具包装器需要读写 xcrun 的用户缓存，隔离前先解析实际的系统工具。
    private func developerTool(_ name: String) throws -> String {
        let output = try workspace.execution.run("/usr/bin/xcrun", ["--find", name], in: workspace.root,
                                                 environment: Sandbox.environment(home: workspace.root))
        guard output.code == 0, output.text.hasPrefix("/Applications/Xcode.app/")
                || output.text.hasPrefix("/Library/Developer/") else { throw WorkflowError("宿主缺少开发工具 " + name) }
        return output.text
    }

    static func unittest(_ output: String) throws -> Evidence {
        var result = Evidence()
        let lines = output.split(separator: "\n")
        for line in lines.prefix(while: { !$0.hasPrefix("=") && !$0.hasPrefix("-") }) {
            guard let test = line.wholeMatch(of: #/(\w+) \(([\w.]+)\) \.\.\. (ok|FAIL)/#) else {
                throw WorkflowError("用例跳过或执行异常，不能作为验收依据")
            }
            let method = "." + test.1
            let name = test.2.hasSuffix(method) ? String(test.2) : test.2 + method
            if test.3 == "ok" { result.passed.append(name) } else { result.failed.append(name) }
        }
        let count = result.passed.count + result.failed.count
        let status = result.failed.isEmpty ? "OK" : "FAILED (failures=\(result.failed.count))"
        guard count > 0, Set(result.passed + result.failed).count == count,
              let summary = lines.dropLast().last?.wholeMatch(of: #/Ran (\d+) tests? in [0-9.]+s/#),
              Int(summary.1) == count, lines.last == Substring(status) else {
            throw WorkflowError("未取得完整的 unittest 结果，请检查环境或用例")
        }
        return result
    }
}

private final class Report: NSObject, XMLParserDelegate {
    private var result = Evidence()
    private var stack: [String] = []
    private var tests: Int?
    private var failures: Int?
    private var issues = 0
    private var multipleIssues = false
    private var candidateErrors: [String: [String?]] = [:]
    private var subtests: [String: Evidence.Subtests] = [:]
    private var name: String?
    private var caseIssues = 0
    private let tool: CheckPlan.Check.Tool

    private init(_ tool: CheckPlan.Check.Tool) { self.tool = tool }

    static func parse(_ data: Data, tool: CheckPlan.Check.Tool, multipleIssues: Bool = false,
                      subtests: [String: Evidence.Subtests] = [:],
                      candidateErrors: [String: [String?]] = [:]) throws -> Evidence {
        let report = Report(tool)
        report.multipleIssues = multipleIssues
        report.candidateErrors = candidateErrors
        report.subtests = subtests
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = report
        guard !data.contains(0), data.range(of: Data("<!DOCTYPE".utf8)) == nil,
              parser.parse(), parser.parserError == nil, report.stack.isEmpty,
              report.failures == report.issues, report.subtests.isEmpty,
              report.tests == report.result.passed.count + report.result.failed.count else {
            throw WorkflowError("测试报告损坏、跳过用例或环境出错")
        }
        return report.result
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attrs: [String: String]) {
        switch (stack.last, elementName) {
        case (nil, "testsuites"):
            guard attrs.keys.allSatisfy({ $0 == "name" }) else { parser.abortParsing(); return }
        case ("testsuites", "testsuite"):
            guard tests == nil, attrs["errors"] == "0", (attrs["skipped"] ?? "0") == "0",
                  let total = Int(attrs["tests"] ?? ""), let failed = Int(attrs["failures"] ?? "") else {
                parser.abortParsing(); return
            }
            tests = total
            failures = failed
        case ("testsuite", "testcase"):
            guard let type = attrs["classname"], !type.isEmpty, let value = attrs["name"], !value.isEmpty,
                  attrs["status"] == nil else {
                parser.abortParsing(); return
            }
            name = type + "." + value
            caseIssues = 0
        case ("testsuite", "properties"), ("testcase", "properties"), ("testcase", "system-out"), ("testcase", "system-err"):
            guard tool == .pytest else { parser.abortParsing(); return }
        case ("properties", "property"):
            guard attrs["name"] != nil, attrs["value"] != nil else { parser.abortParsing(); return }
        case ("testcase", "failure"):
            guard let name else { parser.abortParsing(); return }
            let message = attrs["message"] ?? ""
            let assertion = tool == .pytest
                ? message.hasPrefix("assert ") || message.contains("\nassert ")
                    || message.hasPrefix("AssertionError") || message.hasPrefix("Failed:")
                : message == "failure" || message.hasPrefix("Expectation failed:")
            // 逐条核对该父用例的失败。一个子测试的异常不能替另一个子测试证明归因。
            let errors = candidateErrors[name] ?? []
            let kind = errors.indices.contains(caseIssues) ? errors[caseIssues] : nil
            let regression = kind.map { message == $0 || message.hasPrefix($0 + ":") }
            let count = subtests[name]?.failed ?? 0
            let summary = count > 0 && caseIssues == count
                && message == "contains \(count) failed subtest" + (count == 1 ? "" : "s")
            guard caseIssues <= count || multipleIssues, assertion || regression == true || summary else {
                parser.abortParsing(); return
            }
            issues += 1
            caseIssues += 1
        default: parser.abortParsing(); return
        }
        stack.append(elementName)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        _ = stack.popLast()
        guard elementName == "testcase", let name else { return }
        // pytest 9 把子测试计入总数，XML 只为父用例生成 testcase。逐个扣除，避免跨父用例抵消。
        let children = subtests.removeValue(forKey: name)
        let count = children?.failed ?? 0
        guard caseIssues >= count, let remaining = tests, remaining >= (children?.total ?? 0) else {
            parser.abortParsing(); return
        }
        tests = remaining - (children?.total ?? 0)
        if caseIssues > count { result.failed.append(name) } else { result.passed.append(name) }
        self.name = nil
    }
}
