import Foundation
import os
import WorkflowProtocol

struct GitWorkspace {
    let root: URL
    let runID: UUID
    let card: WorkflowCard
    let epoch: Int
    var execution: Execution
    // Git 枚举 worktrees 时会读取同库其他工作树的 commondir。只串行登记和移除，执行与验收仍可并行。
    private let worktreeLock = NSLock()
    // 同次执行的所有候选与最终复验共用一份基线清单。不同检查目录和提交分别核对。
    private let swiftSources = OSAllocatedUnfairLock(initialState: [String: Set<String>]())
    var source: URL { URL(fileURLWithPath: card.repository, isDirectory: true).resolvingSymlinksInPath() }
    var store: URL { root.appendingPathComponent("objects.git") }
    var prefix: String { "refs/elink/runs/\(runID.uuidString)/bases/\(epoch)/" }
    var branchRef: String { "refs/heads/" + card.branch }

    init(root: URL, run: WorkflowRun, execution: Execution) {
        self.root = root.appendingPathComponent(run.id.uuidString, isDirectory: true)
        runID = run.id
        card = run.card
        epoch = run.epoch
        self.execution = execution
    }

    static func allowedPath(_ path: String) -> Bool {
        let parts = path.lowercased().split(separator: "/", omittingEmptySubsequences: false)
        return !path.isEmpty && path.utf8.count < 1024 && !path.hasPrefix("-")
            && path.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
            && parts.allSatisfy {
                !["", ".", "..", ".git", ".gitmodules", ".ssh", ".aws", ".env", ".netrc", "credentials.json"].contains($0)
                    && !$0.hasPrefix(".env.") && !$0.hasSuffix(".pem") && !$0.hasSuffix(".key")
            }
    }

    static func allowed(_ path: String, under paths: [String]) -> Bool {
        allowedPath(path) && paths.contains { $0 == "." || $0 == path || path.hasPrefix($0 + "/") }
    }

    static func isOID(_ text: String) -> Bool {
        (text.count == 40 || text.count == 64) && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private func invoke(_ args: [String], at cwd: URL? = nil, input: Data = Data(),
                        onChunk: ((Data) -> Void)? = nil) throws -> Execution.Output {
        var env = Sandbox.environment(home: root)
        env["GIT_OPTIONAL_LOCKS"] = "0"
        env["GIT_NO_REPLACE_OBJECTS"] = "1"
        env["GIT_AUTHOR_NAME"] = "Elink Workflow"
        env["GIT_AUTHOR_EMAIL"] = "workflow@localhost"
        env["GIT_COMMITTER_NAME"] = env["GIT_AUTHOR_NAME"]
        env["GIT_COMMITTER_EMAIL"] = env["GIT_AUTHOR_EMAIL"]
        return try execution.run("/usr/bin/git", ["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false",
                                                   "-c", "protocol.allow=never", "-c", "protocol.file.allow=always",
                                                   "-c", "gc.auto=0", "-c", "commit.gpgSign=false"] + args,
                                 in: cwd ?? store, environment: env, input: input, timeout: 90,
                                 limit: onChunk == nil ? 4_000_000 : Int.max, onChunk: onChunk)
    }

    // 交付前须检查整棵树和索引。-z 的记录可能跨读取边界，只保留还没读完的尾部。
    func containsRecord(_ args: [String], at cwd: URL? = nil,
                        matching: @escaping (Substring) -> Bool) throws -> Bool {
        var pending = Data()
        var found = false
        let output = try invoke(args, at: cwd) { chunk in
            guard !found, pending.count <= 4_000_000 else { return }
            pending.append(chunk)
            guard let end = pending.lastIndex(of: 0) else { return }
            let records = String(decoding: pending[..<end], as: UTF8.self)
            found = records.split(separator: "\0").contains(where: matching)
            pending.removeSubrange(...end)
        }
        guard output.code == 0, found || pending.isEmpty else { throw WorkflowError("无法完整核对 Git 文件清单") }
        return found
    }

    @discardableResult
    func git(_ args: [String], at cwd: URL? = nil, input: Data = Data()) throws -> String {
        let output = try invoke(args, at: cwd, input: input)
        guard output.code == 0 else { throw WorkflowError("Git \(args.first ?? "") 失败（\(output.code)）") }
        return output.text
    }

    func target() throws -> String {
        try checkSourceConfig()
        try git(["check-ref-format", branchRef], at: source)
        let base = try git(["rev-parse", "--verify", branchRef + "^{commit}"], at: source)
        let path = try git(["rev-parse", "--show-toplevel"], at: source)
        guard Self.isOID(base), URL(fileURLWithPath: path).resolvingSymlinksInPath().path == source.path else {
            throw WorkflowError("请选择 Git 仓库根目录和已有的本地目标分支")
        }
        return base
    }

    func checkSourceConfig() throws {
        let keys = try git(["config", "--local", "--no-includes", "--name-only", "--list", "-z"], at: source)
        let external = ["filter.", "url.", "include.", "includeif.", "core.worktree", "core.attributesfile",
                        "core.sparsecheckout", "extensions.worktreeconfig", "submodule.", "diff.external"]
        guard !keys.split(separator: "\0").contains(where: { key in
            external.contains(where: key.lowercased().hasPrefix)
        }) else { throw WorkflowError("仓库有无法隔离的本地 Git 配置，已停止操作") }
    }

    func prepare(base: String, previous: String? = nil) throws {
        guard Self.isOID(base) else { throw WorkflowError("无效的基线") }
        _ = try root.directory("trees")
        if !FileManager.default.fileExists(atPath: store.appendingPathComponent("HEAD").path) {
            try git(["init", "-q", "--bare", "--template=", "--object-format=" + (base.count == 64 ? "sha256" : "sha1"),
                     store.path], at: root)
        }
        if try resolve(prefix + "base") == nil, try resolve(base + "^{commit}") != base {
            try git(["fetch", "-q", "--no-tags", "--no-recurse-submodules", "--no-write-fetch-head", source.path, base])
        }
        if let previous, try invoke(["merge-base", "--is-ancestor", previous, base]).code != 0 {
            throw WorkflowError("目标分支历史已改写，请重新选择基线")
        }
        try create(prefix + "base", oid: base)
    }

    func resolve(_ ref: String) throws -> String? {
        let output = try invoke(["rev-parse", "--verify", "--quiet", ref])
        if output.code == 1 { return nil }
        guard output.code == 0, Self.isOID(output.text) else { throw WorkflowError("无法读取已归档的 Git 引用") }
        return output.text
    }

    private func create(_ ref: String, oid: String) throws {
        if try resolve(ref) == nil { try git(["update-ref", ref, oid, ""]) }
        guard try resolve(ref) == oid else { throw WorkflowError("归档引用冲突") }
    }

    func setBest(_ oid: String, from old: String) throws {
        let ref = prefix + "best"
        let current = try resolve(ref)
        if current == oid { return }
        guard current == nil || current == old else { throw WorkflowError("检查点已变化") }
        try git(["update-ref", ref, oid, current ?? ""])
    }

    func open(_ oid: String, id: UUID = UUID()) throws -> URL {
        guard Self.isOID(oid) else { throw WorkflowError("无效的工作树版本") }
        let path = root.appendingPathComponent("trees/" + id.uuidString)
        try worktreeLock.withLock {
            _ = try git(["worktree", "add", "--quiet", "--detach", path.path, oid])
        }
        return path
    }

    func remove(_ tree: URL) throws {
        guard tree.deletingLastPathComponent().standardizedFileURL.path == root.appendingPathComponent("trees").standardizedFileURL.path,
              UUID(uuidString: tree.lastPathComponent) != nil else { throw WorkflowError("不是本次运行的工作树") }
        // 单次调用的取消或到期不能让后续清理命令也立即失效。
        var cleanup = self
        cleanup.execution = Execution(deadline: Date().addingTimeInterval(30))
        try worktreeLock.withLock {
            _ = try cleanup.git(["worktree", "remove", "--force", tree.path])
        }
    }

    func withTree<T>(_ oid: String, _ body: (URL) throws -> T) throws -> T {
        let tree = try open(oid)
        defer { try? remove(tree) }
        return try body(tree)
    }

    func integrate(_ head: VerifiedHead, into tree: URL) throws {
        let patch = try invoke(["diff", "--no-ext-diff", "--no-textconv", "--binary", head.base, head.candidate])
        guard patch.code == 0, !patch.data.isEmpty else { throw WorkflowError("无法加载上一版累计改动") }
        guard try invoke(["apply", "--3way", "--index", "-"], at: tree, input: patch.data).code == 0 else {
            throw WorkflowError("重新集成产生冲突，已保留现场")
        }
    }

    func archive(_ tree: URL, parent: String, id: UUID) throws -> String {
        let ref = prefix + "attempts/" + id.uuidString
        if let existing = try resolve(ref) { return existing }
        guard try git(["rev-parse", "HEAD"], at: tree) == parent else { throw WorkflowError("工作树父版本已变化") }
        // 暂存前只对实际候选计数，但仍流式核对忽略产物，禁止越界内容进入对象库。
        let entries = ["ls-files", "-z", "--modified", "--others"]
        let files = try git(entries + ["--exclude-standard"], at: tree).split(separator: "\0")
        guard files.count <= 200 else { throw WorkflowError("候选超过文件数限制，已隔离现场") }
        let unsafe = try containsRecord(entries, at: tree) { file in
            guard Self.allowed(String(file), under: card.paths), !file.contains("\u{FFFD}") else { return true }
            var info = stat()
            let exists = lstat(tree.appendingPathComponent(String(file)).path, &info) == 0
            return exists ? (info.st_mode & S_IFMT) != S_IFREG || info.st_nlink != 1 : errno != ENOENT
        }
        guard !unsafe else { throw WorkflowError("候选有越界路径、链接或特殊文件，已隔离现场") }
        try git(["add", "--all", "--", "."], at: tree)
        // --raw -z 配合 --no-renames 每项只含一组模式与一个路径，不随整个索引的大小增长。
        let changes = try git(["diff", "--cached", "--no-renames", "--raw", "-z", parent], at: tree)
            .split(separator: "\0")
        guard changes.count.isMultiple(of: 2), changes.count <= 400 else {
            throw WorkflowError("候选超出允许路径或文件数限制，已隔离现场")
        }
        for i in stride(from: 0, to: changes.count, by: 2) {
            let fields = changes[i].split(separator: " ")
            guard fields.count == 5, ["000000", "100644", "100755"].contains(fields[1]) else {
                throw WorkflowError("不允许提交符号链接或子模块")
            }
            let path = String(changes[i + 1])
            guard Self.allowed(path, under: card.paths), !path.contains("\u{FFFD}") else {
                throw WorkflowError("候选超出允许路径，已隔离现场")
            }
        }
        var oid = parent
        if !changes.isEmpty {
            let object = try git(["write-tree"], at: tree)
            oid = try git(["commit-tree", object, "-p", parent, "-m", "Elink candidate \(id.uuidString)"])
        }
        try create(ref, oid: oid)
        return oid
    }

    func diff(_ base: String, _ head: String) throws -> String {
        try git(["diff", "--no-ext-diff", "--no-textconv", "--no-color", base, head])
    }

    func reviewDiff(_ base: String, _ head: String, plan: CheckPlan, baseline: Evidence) throws -> String {
        let args = ["diff", "--no-ext-diff", "--no-textconv", "--no-renames", "-z"]
        let stats = try git(args + ["--numstat", base, head])
        let added = try git(args + ["--name-only", "--diff-filter=A", base, head]).split(separator: "\0")
        let pythonSources = Set((baseline.pythonSources ?? []).map { $0.lowercased() })
        var modified: Set<String> = []
        for row in stats.split(separator: "\0") {
            let fields = row.split(separator: "\t", maxSplits: 2)
            guard fields.count == 3, Int(fields[0]) != nil, Int(fields[1]) != nil else {
                throw WorkflowError("二进制改动无法完整审查")
            }
            let path = fields[2]
            if !added.contains(path) { modified.insert(String(path)) }
            let parts = path.lowercased().split(separator: "/")
            let name = parts.last ?? ""
            let test = parts.contains("tests") || parts.contains("test") || name.hasPrefix("test_")
                || name.hasSuffix("tests.swift") || name.hasSuffix("_test.py")
            let entry = ["package.swift", "package.resolved", "pyproject.toml", "pytest.ini", ".pytest.ini",
                         "pytest.toml", ".pytest.toml", "conftest.py",
                         "setup.cfg", "tox.ini", "sitecustomize.py", "usercustomize.py", "agents.md",
                         ".gitattributes", ".gitignore", "claude.md", "gemini.md"]
            if plan.protects(String(path)) || pythonSources.contains(path.lowercased()) || entry.contains(String(name))
                || (name.hasPrefix("package@") && name.hasSuffix(".swift"))
                || parts.contains(where: { [".github", ".codex", ".claude", ".grok", ".agents"].contains($0) })
                || (test && !added.contains(path)) {
                throw WorkflowError("候选修改了已有测试或验收入口 · \(path)")
            }
        }
        for check in plan.checks where check.tool == .swiftTest && !modified.isEmpty {
            let sources = try swiftSources.withLock { cache in
                let key = base + "/" + check.directory
                if let files = cache[key] { return files }
                let files = try HostVerifier(workspace: self).swiftTestSources(base: base, directory: check.directory)
                cache[key] = files
                return files
            }
            if let path = modified.intersection(sources).sorted().first {
                throw WorkflowError("候选修改了已有测试 · \(path)")
            }
        }
        let output = try diff(base, head)
        guard !output.isEmpty, !output.contains("\u{FFFD}"), output.utf8.count <= 180_000 else {
            throw WorkflowError("改动为空或超出完整审查范围")
        }
        return output
    }

    func contains(_ oid: String, in target: String, imported: Bool = false) throws -> Bool {
        try invoke(["merge-base", "--is-ancestor", oid, target], at: imported ? store : source).code == 0
    }

    func includesChange(_ oid: String, from archive: GitWorkspace, in target: String, imported: Bool) throws -> Bool {
        guard Self.isOID(oid), Self.isOID(target) else { return false }
        if try contains(oid, in: target, imported: imported) { return true }
        // squash 后原提交可能只存在前置任务的私有库。只接受完全相同的树，不推断部分补丁。
        guard try archive.resolve(archive.prefix + "best") == oid,
              let tree = try archive.resolve(oid + "^{tree}") else { return false }
        return try git(["rev-parse", "--verify", target + "^{tree}"], at: imported ? store : source) == tree
    }
}
