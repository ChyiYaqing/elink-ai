import Foundation
import WorkflowProtocol

/// 与 VerifiedHead 在同一事务冻结。仅在用户确认的仓库、目标和版本上执行交付。
struct DeliveryBinding: Codable, Equatable {
    let head: VerifiedHead
    let repository: String
    let device: UInt64
    let directoryID: UInt64
    let branch: String
    let issue: Int?
    let github: String?
    let options: [DeliveryKind]

    func sameLocalTarget(as other: DeliveryBinding) -> Bool {
        head == other.head && repository == other.repository && device == other.device && directoryID == other.directoryID
            && branch == other.branch && issue == other.issue
    }
}

extension GitWorkspace {
    var deliveryBranch: String {
        let prefix = card.issue.map { "fix/issue-\($0)" } ?? "elink"
        return "\(prefix)/\(runID.uuidString.lowercased())-v\(epoch)"
    }

    func deliveryBinding(_ head: VerifiedHead, remote: DeliveryRemote?) throws -> DeliveryBinding {
        try checkSourceConfig()
        let path = try git(["rev-parse", "--absolute-git-dir"], at: source)
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        guard let inode = attributes[.systemFileNumber] as? NSNumber,
              let device = attributes[.systemNumber] as? NSNumber,
              head.runID == runID, head.epoch == epoch, head.base != head.candidate,
              Self.isOID(head.base), Self.isOID(head.candidate),
              try resolve(prefix + "base") == head.base, try resolve(prefix + "best") == head.candidate else {
            throw WorkflowError("无法核对仓库、基线或已验收检查点")
        }
        try git(["merge-base", "--is-ancestor", head.base, head.candidate])
        let rules = try git(["ls-tree", head.base, "--", "AGENTS.md"])
        let changed = try git(["diff", "--name-only", "--no-renames", "-z", head.base, head.candidate])
            .lowercased().split(separator: "\0")
        let additionalRules = try containsRecord(["ls-tree", "-r", "--name-only", "-z", head.base]) { path in
            guard path != "AGENTS.md", path.split(separator: "/").last?.lowercased() == "agents.md" else { return false }
            let directory = path.lowercased().dropLast("agents.md".count)
            return changed.contains { $0.hasPrefix(directory) }
        }
        let changedRules = try git(["diff", "--name-only", head.base, head.candidate, "--", ":(icase)AGENTS.md", ":(icase)**/AGENTS.md"])
        let localRules = try git(["status", "--porcelain", "--untracked-files=all", "--ignored=matching",
                                  "--", ":(icase)AGENTS.md", ":(icase)**/AGENTS.md"], at: source)
        // 已人工核对的 elink-ai 规则版本。陌生仓库政策不能由模型自行解释成写入权限。
        let reviewed = "100644 blob cff8ab8544bd6435cf0639dcd8debacaa63e987f\tAGENTS.md"
        let allowedPR = rules.isEmpty || (rules == reviewed && card.issue != nil && card.branch == "main")
        var options: [DeliveryKind] = []
        if !additionalRules && changedRules.isEmpty && localRules.isEmpty {
            if rules.isEmpty && card.issue == nil { options.append(.fastForward) }
            if let remote, allowedPR, card.branch != deliveryBranch {
                options.append(.pullRequest)
                if remote.supportsMerge { options.append(.mergePullRequest) }
            }
        }
        return DeliveryBinding(head: head, repository: source.path, device: device.uint64Value,
                               directoryID: inode.uint64Value, branch: card.branch, issue: card.issue,
                               github: remote?.repository.lowercased(), options: options)
    }

    func requireCleanCheckout(_ expected: String) throws {
        try checkSourceConfig()
        let status = try git(["status", "--porcelain", "--untracked-files=all", "--ignore-submodules=none"], at: source)
        let hidden = try containsRecord(["ls-files", "-v", "-z"], at: source) { !$0.hasPrefix("H ") }
        guard status.isEmpty, !hidden,
              try git(["symbolic-ref", "-q", "HEAD"], at: source) == branchRef,
              try git(["rev-parse", "--verify", "HEAD"], at: source) == expected else {
            throw WorkflowError("请先切换到目标分支并清理工作树、暂存区和未跟踪文件")
        }
        let directory = try git(["rev-parse", "--absolute-git-dir"], at: source)
        for state in ["MERGE_HEAD", "REBASE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "BISECT_LOG",
                      "rebase-apply", "rebase-merge", "sequencer", "index.lock", "HEAD.lock", "info/grafts"] {
            guard !FileManager.default.fileExists(atPath: directory + "/" + state) else {
                throw WorkflowError("请先结束当前 Git 操作")
            }
        }
    }

    func localReceipt(_ head: VerifiedHead) throws -> DeliveryStatus {
        let current = try target()
        try requireCleanCheckout(current)
        guard try current == head.base || contains(head.base, in: current) else {
            throw WorkflowError("目标历史已变化，无法核对本地快进")
        }
        return DeliveryStatus(target: current, includesCandidate: try contains(head.candidate, in: current))
    }

    func fastForward(_ head: VerifiedHead) throws {
        try requireCleanCheckout(head.base)
        let version = try git(["version"], at: source).split(separator: " ").dropFirst(2).first
        guard let version, version.compare("2.29.0", options: .numeric) != .orderedAscending else {
            throw WorkflowError("本机 Git 不支持引用事务")
        }
        // 已忽略文件不出现在 status 中。仅检查将要新增的路径，保留不相干的构建缓存。
        let additions = try git(["diff", "--name-only", "--diff-filter=A", "--no-renames", "-z", head.base, head.candidate])
        for path in additions.split(separator: "\0") {
            var info = stat()
            guard lstat(source.appendingPathComponent(String(path)).path, &info) != 0 && errno == ENOENT else {
                throw WorkflowError("本地已有同名文件，无法安全快进 · \(path)")
            }
        }
        try git(["fetch", "--no-tags", "--no-recurse-submodules", "--no-write-fetch-head", "--no-auto-maintenance",
                 store.path, head.candidate], at: source)
        try git(["merge-base", "--is-ancestor", head.base, head.candidate], at: source)
        // 仅在 Git 持有目标分支和 HEAD 的锁时更新文件。脚本固定，不拼接分支或仓库输入。
        let hook = """
        #!/bin/sh
        set -eu
        [ "$1" = prepared ] || exit 0
        read -r old new ref
        [ "$old" = "$ELINK_BASE" ] && [ "$new" = "$ELINK_HEAD" ] && [ "$ref" = "$ELINK_REF" ] || exit 1
        [ "$ref" = "$(/usr/bin/git symbolic-ref -q HEAD)" ]
        [ -f "$(/usr/bin/git rev-parse --git-path HEAD.lock)" ]
        status=$(/usr/bin/git status --porcelain --untracked-files=all --ignore-submodules=none)
        [ -z "$status" ]
        # GIT_OPTIONAL_LOCKS=0 时 status 不会刷新干净文件的索引时间戳。
        /usr/bin/git update-index --refresh
        exec /usr/bin/git read-tree --no-recurse-submodules -m -u "$old" "$new"
        """
        try withDeliveryHook("reference-transaction", script: hook) { hooks in
            var env = Sandbox.environment(home: root)
            env["GIT_OPTIONAL_LOCKS"] = "0"
            env["GIT_NO_REPLACE_OBJECTS"] = "1"
            env["ELINK_BASE"] = head.base
            env["ELINK_HEAD"] = head.candidate
            env["ELINK_REF"] = branchRef
            let result = try execution.run("/usr/bin/git", [
                "-c", "core.hooksPath=" + hooks.path, "-c", "core.fsmonitor=false", "-c", "protocol.allow=never",
                "update-ref", "--no-deref", "-m", "Elink fast-forward", branchRef, head.candidate, head.base
            ], in: source, environment: env)
            guard result.code == 0 else { throw WorkflowError("本地快进未完成，请核对工作区和目标版本") }
        }
    }

    func withDeliveryHook(_ name: String, script: String, perform: (URL) throws -> Void) throws {
        let dir = try root.directory("hooks-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent(name)
        try Data((script + "\n").utf8).write(to: file, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        try perform(dir)
    }

    func importSuccessor(_ oid: String, of base: String, remote: DeliveryRemote?) throws {
        guard Self.isOID(oid), Self.isOID(base) else { throw WorkflowError("目标分支不存在") }
        if let remote {
            try remote.fetch(oid)
        } else {
            try git(["fetch", "-q", "--no-tags", "--no-recurse-submodules", "--no-write-fetch-head", source.path, oid])
            if oid != base, try contains(oid, in: base, imported: true) {
                throw WorkflowError("本地分支落后于基线 \(base.prefix(12))，请先同步到该版本，再继续并确认快进")
            }
        }
        guard try resolve(oid + "^{commit}") == oid,
              try contains(base, in: oid, imported: true) else {
            throw WorkflowError("目标历史已改写或无法确认，已保留原基线")
        }
    }
}
