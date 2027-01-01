import Foundation
import WorkflowProtocol

struct DeliveryPull {
    let number: Int
    let url: String
    let head: String
    let merged: Bool
}

struct DeliveryStatus {
    var target: String
    var source: String?
    var pull: DeliveryPull?
    var issueClosed = false
    var includesCandidate = false
}

/// 仅由已解析的远端拒绝回执构造。超时、进程故障和普通非零退出都不能排除写入已生效。
struct DeliveryRejection: Error, Codable {
    let reason: String
}

protocol DeliveryRemote {
    var repository: String { get }
    var supportsMerge: Bool { get }
    func fetch(_ oid: String) throws
    func status() throws -> DeliveryStatus
    func apply(_ step: DeliveryStep, head: VerifiedHead, pull: Int?) throws
    func requireMergeApproval(_ pull: DeliveryPull, head: VerifiedHead) throws
}

struct PullReviewReceipt {
    let repository: String
    let number: Int
    let sha: String
    let model: String
    let effort: String
    let round: Int
    let approved: Bool
}

protocol IndependentPullReviewer {
    func latestReview(repository: String, pull: Int) throws -> PullReviewReceipt
}

extension GitWorkspace {
    func github(reviewer: IndependentPullReviewer? = nil, delivery: VerifiedHead? = nil,
                passedCases: Int = 0) throws -> DeliveryRemote? {
        try checkSourceConfig()
        guard try git(["remote"], at: source).split(separator: "\n").contains("origin") else { return nil }
        let fetch = try git(["remote", "get-url", "--all", "origin"], at: source)
        let push = try git(["remote", "get-url", "--push", "--all", "origin"], at: source)
        guard let name = GitHubDelivery.project(fetch), GitHubDelivery.project(push)?.lowercased() == name.lowercased(),
              let cli = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"].first(where: {
                  FileManager.default.isExecutableFile(atPath: $0)
              }) else { return nil }
        let summary = try delivery.map { try pullSummary($0, passedCases: passedCases) }
        return GitHubDelivery(git: self, repository: name, cli: cli, reviewer: reviewer, summary: summary)
    }

    func pullSummary(_ head: VerifiedHead, passedCases: Int) throws -> String {
        guard passedCases > 0, Self.isOID(head.base), Self.isOID(head.candidate) else {
            throw WorkflowError("缺少可发布的验收记录")
        }
        // 只使用 Git 生成的统计及宿主计数，任务正文和模型回复可能含有私密内容。
        let stat = try git(["diff", "--no-ext-diff", "--no-textconv", "--shortstat", head.base, head.candidate])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stat.isEmpty else { throw WorkflowError("没有待提交的改动") }
        return "## 变更\n\n\(stat)\n\n## 验证\n\n宿主验证通过 \(passedCases) 项，工作流独立复审通过。"
    }
}

struct GitHubDelivery: DeliveryRemote {
    let git: GitWorkspace
    let repository: String
    let cli: String
    let reviewer: IndependentPullReviewer?
    var summary: String?
    var supportsMerge: Bool { reviewer != nil }

    static func project(_ url: String) -> String? {
        let prefixes = ["https://github.com/", "git@github.com:", "ssh://git@github.com/"]
        guard let prefix = prefixes.first(where: { url.hasPrefix($0) }) else { return nil }
        var value = String(url.dropFirst(prefix.count))
        if value.hasSuffix(".git") { value.removeLast(4) }
        guard value.range(of: #"\A[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9_-][A-Za-z0-9_.-]{0,99}\z"#,
                          options: .regularExpression) != nil, !value.contains("..") else { return nil }
        return value
    }

    private var branch: String { git.deliveryBranch }
    private var url: String { "https://github.com/" + repository }

    private func matches(_ address: String, path: String) -> Bool {
        let prefix = "https://github.com/"
        return address.hasPrefix(prefix) && address.hasSuffix(path)
            && address.dropFirst(prefix.count).dropLast(path.count).lowercased() == repository.lowercased()
    }

    private var environment: [String: String] {
        var env = Sandbox.environment(home: git.root)
        env["GH_HOST"] = "github.com"
        env["GH_CONFIG_DIR"] = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/gh").path
        env["GH_PROMPT_DISABLED"] = "1"
        env["GH_NO_UPDATE_NOTIFIER"] = "1"
        return env
    }

    @discardableResult
    private func transfer(_ arguments: [String]) throws -> String {
        let args = ["-c", "core.hooksPath=/dev/null", "-c", "protocol.allow=never",
                    "-c", "protocol.https.allow=always", "-c", "http.followRedirects=false",
                    "-c", "credential.helper=", "-c", "credential.https://github.com.helper=!" + cli + " auth git-credential"] + arguments
        let out = try git.execution.run("/usr/bin/git", args, in: git.store, environment: environment)
        if arguments.contains("--porcelain"), Self.rejectedPush(out, branch: branch, url: url) {
            throw DeliveryRejection(reason: "远端拒绝推送分支")
        }
        guard out.code == 0 else { throw WorkflowError("GitHub 分支访问失败，请检查账号与网络") }
        return out.text
    }

    static func rejectedPush(_ out: Execution.Output, branch: String, url: String) -> Bool {
        guard out.code != 0 else { return false }
        // git push --porcelain 的 ! 也可能表示未收到回执，只采信明确拒绝本次目标引用的记录。
        for line in out.text.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: "\t")
            if fields.count == 3, fields[0] == "!", fields[1].hasSuffix(":refs/heads/" + branch),
               fields[2].hasPrefix("[remote rejected]") || fields[2].hasPrefix("[rejected]") { return true }
        }
        let prefix = "fatal: unable to access '\(url).git/': The requested URL returned error: "
        return out.diagnostic.split(whereSeparator: \.isNewline).contains { $0 == prefix + "403" || $0 == prefix + "401" }
    }

    private func api(_ endpoint: String, method: String = "GET", fields: [String] = []) throws -> Data {
        var args = ["api", "--hostname", "github.com", "--method", method, "repos/" + repository + endpoint] + fields
        if method != "GET" { args.append("--include") }
        let out = try git.execution.run(cli, args, in: git.root, environment: environment)
        if out.code != 0, method != "GET",
           let status = (out.text.isEmpty ? out.diagnostic : out.text).split(whereSeparator: \.isNewline).first,
           let response = status.wholeMatch(of: #/HTTP(?:/[0-9]+(?:\.[0-9]+)?)? (400|401|403|404|405|409|422)(?: .*)?/#) {
            throw DeliveryRejection(reason: "GitHub 拒绝请求（HTTP \(response.1)）")
        }
        guard out.code == 0 else { throw WorkflowError("GitHub 请求失败，请确认仓库、Issue 及账号权限") }
        return out.data
    }

    func fetch(_ oid: String) throws {
        try transfer(["fetch", "--no-tags", "--no-recurse-submodules", "--no-write-fetch-head", url + ".git", oid])
    }

    func apply(_ step: DeliveryStep, head: VerifiedHead, pull: Int?) throws {
        switch step {
        case .push:
            let hook = """
            #!/bin/sh
            set -eu
            read -r local_ref local_oid remote_ref remote_oid
            case "$remote_oid" in *[!0]*|'') exit 1 ;; esac
            """
            try git.withDeliveryHook("pre-push", script: hook) { hooks in
                try transfer(["-c", "core.hooksPath=" + hooks.path, "push", "--porcelain", "--no-follow-tags", "--no-recurse-submodules",
                              url + ".git", head.candidate + ":refs/heads/" + branch])
            }
        case .create:
            guard let summary else { throw WorkflowError("缺少变更与验证摘要") }
            let issue = git.card.issue.map { "Closes #\($0)\n\n" } ?? ""
            let body = issue + summary + "\n\n验收提交 " + head.candidate + "\n验证摘要 " + head.evidenceDigest
            _ = try api("/pulls", method: "POST", fields: ["-f", "head=" + branch, "-f", "base=" + git.card.branch,
                                                         "-f", "title=工作流交付 " + String(head.candidate.prefix(12)),
                                                         "-f", "body=" + body])
        case .merge:
            guard supportsMerge, let pull else { throw WorkflowError("缺少独立 PR 审查") }
            _ = try api("/pulls/\(pull)/merge", method: "PUT", fields: ["-f", "sha=" + head.candidate])
        case .fastForward:
            throw WorkflowError("当前目标不支持此交付方式")
        }
    }

    func requireMergeApproval(_ pull: DeliveryPull, head: VerifiedHead) throws {
        guard let reviewer, !pull.merged, pull.head == head.candidate else {
            throw WorkflowError("缺少独立 PR 审查或最新提交已变化")
        }
        let proof = try reviewer.latestReview(repository: repository, pull: pull.number)
        guard proof.repository.lowercased() == repository.lowercased(), proof.number == pull.number, proof.sha == head.candidate,
              proof.approved, proof.model == "gpt-6.3-astra", proof.effort == "xhigh", (1...3).contains(proof.round)
        else { throw WorkflowError("独立 PR 审查未通过、已过期或超过三轮") }
        guard let name = git.card.branch.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else {
            throw WorkflowError("无法确认目标分支")
        }
        let protection = try JSONDecoder().decode(Protection.self, from: api("/branches/\(name)/protection"))
        guard protection.required_status_checks.strict, !protection.required_status_checks.contexts.isEmpty,
              protection.enforce_admins.enabled else { throw WorkflowError("无法保证目标版本，请仅创建 PR") }
        let fields = "baseRefOid,headRefOid,isDraft,mergeStateStatus,mergeable,reviewDecision,statusCheckRollup"
        let args = ["pr", "view", String(pull.number), "--repo", "github.com/" + repository, "--json", fields]
        let result = try git.execution.run(cli, args, in: git.root, environment: environment)
        guard result.code == 0, try JSONDecoder().decode(MergeStatus.self, from: result.data).permits(head)
        else { throw WorkflowError("PR 版本、CI、审批或合并条件不满足") }
    }

    func status() throws -> DeliveryStatus {
        let ref = "refs/heads/" + branch
        let lines = try transfer(["ls-remote", "--refs", url + ".git", git.branchRef, ref])
        var refs = [String: String]()
        for line in lines.split(separator: "\n") {
            let pair = line.components(separatedBy: "\t")
            guard pair.count == 2, [git.branchRef, ref].contains(pair[1]), GitWorkspace.isOID(pair[0]),
                  refs.updateValue(pair[0], forKey: pair[1]) == nil else { throw WorkflowError("远端引用不明确") }
        }
        guard let base = refs[git.branchRef] else { throw WorkflowError("远端目标分支不存在") }
        var state = DeliveryStatus(target: base, source: refs[ref])
        let owner = repository.prefix { $0 != "/" }
        let fields = ["-f", "state=all", "-f", "head=\(owner):\(branch)", "-f", "base=" + git.card.branch,
                      "-f", "per_page=2"]
        let pulls = try JSONDecoder().decode([Pull].self, from: api("/pulls", fields: fields))
        guard pulls.count <= 1 else { throw WorkflowError("来源分支对应多个 PR，请先核对") }
        if let pull = pulls.first {
            guard pull.number > 0, matches(pull.html_url, path: "/pull/\(pull.number)"),
                  pull.base.repo.full_name.lowercased() == repository.lowercased(),
                  pull.head.repo.full_name.lowercased() == repository.lowercased(),
                  pull.base.ref == git.card.branch, pull.head.ref == branch,
                  git.card.issue.map({ pull.body?.components(separatedBy: .newlines).contains("Closes #\($0)") == true }) ?? true,
                  pull.state == "open" || pull.merged_at != nil else {
                throw WorkflowError("PR 已关闭或目标与授权不符")
            }
            state.pull = DeliveryPull(number: pull.number, url: pull.html_url, head: pull.head.sha,
                                      merged: pull.merged_at != nil)
        }
        if let issue = git.card.issue {
            let result = try JSONDecoder().decode(Issue.self, from: api("/issues/\(issue)"))
            guard matches(result.html_url, path: "/issues/\(issue)"), ["open", "closed"].contains(result.state) else {
                throw WorkflowError("未找到指定仓库的关联 Issue")
            }
            state.issueClosed = result.state == "closed"
        }
        return state
    }

    private struct Protection: Decodable {
        struct Checks: Decodable { let strict: Bool; let contexts: [String] }
        struct Admins: Decodable { let enabled: Bool }
        let required_status_checks: Checks
        let enforce_admins: Admins
    }

    struct MergeStatus: Decodable {
        struct Check: Decodable {
            let status: String?
            let conclusion: String?
            let state: String?
            var passed: Bool {
                if let state { return state == "SUCCESS" && status == nil && conclusion == nil }
                return status == "COMPLETED" && conclusion == "SUCCESS"
            }
        }
        let baseRefOid: String
        let headRefOid: String
        let isDraft: Bool
        let mergeStateStatus: String
        let mergeable: String
        let reviewDecision: String
        let statusCheckRollup: [Check]

        func permits(_ head: VerifiedHead) -> Bool {
            baseRefOid == head.base && headRefOid == head.candidate && !isDraft
                && mergeStateStatus == "CLEAN" && mergeable == "MERGEABLE" && reviewDecision == "APPROVED"
                && !statusCheckRollup.isEmpty && statusCheckRollup.allSatisfy(\.passed)
        }
    }

    private struct Issue: Decodable {
        let html_url: String
        let state: String
    }

    private struct Pull: Decodable {
        struct Ref: Decodable {
            struct Repo: Decodable { let full_name: String }
            let ref: String
            let sha: String
            let repo: Repo
        }
        let head: Ref
        let base: Ref
        let number: Int
        let body: String?
        let html_url: String
        let state: String
        let merged_at: String?
    }
}
