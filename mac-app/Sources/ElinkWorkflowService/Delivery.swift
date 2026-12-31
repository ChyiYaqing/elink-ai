import Foundation
import WorkflowProtocol

enum DeliveryStep: String, Codable {
    case fastForward, push, create, merge

    var title: String {
        switch self {
        case .fastForward: return "本地快进"
        case .push: return "推送分支"
        case .create: return "创建 PR"
        case .merge: return "合并 PR"
        }
    }

    func canFollow(_ previous: DeliveryStep?) -> Bool {
        switch (previous, self) {
        case (nil, _), (.push, .create), (.push, .merge), (.create, .merge): return true
        default: return false
        }
    }
}

struct DeliveryIntent: Codable {
    let binding: DeliveryBinding
    let kind: DeliveryKind
    let step: DeliveryStep
    let pull: Int?
    var rejection: DeliveryRejection?

    func confirmedNotApplied(_ status: DeliveryStatus) -> String? {
        switch step {
        case .fastForward: return status.includesCandidate ? nil : "本地快进未生效"
        case .push:
            guard status.source == nil, status.pull == nil else { return nil }
        case .create:
            guard status.source == binding.head.candidate, status.pull == nil else { return nil }
        case .merge:
            guard status.target == binding.head.base, let current = status.pull,
                  current.number == pull, current.head == binding.head.candidate,
                  !current.merged else { return nil }
        }
        // 目标前进不改变推送或建 PR 的拒绝回执。下次交付仍须重查基线。
        guard let rejection else { return nil }
        return "\(rejection.reason)，已核对「\(step.title)」未生效"
    }

    func isFinal(_ status: DeliveryStatus) -> Bool {
        switch step {
        case .fastForward, .merge: return true
        case .push: return false
        case .create: return kind == .pullRequest || status.pull?.merged == true
        }
    }

    func confirm(_ status: DeliveryStatus) throws {
        let candidate = binding.head.candidate
        let unknown = WorkflowError("无法确认\(step.title)结果，已暂停交付，请先核对目标仓库")
        switch step {
        case .fastForward:
            guard status.target == candidate || status.includesCandidate else { throw unknown }
        case .push:
            guard status.source == candidate else { throw unknown }
        case .create, .merge:
            guard let pr = status.pull, pr.head == candidate, pr.merged || status.source == candidate,
                  pull == nil || pr.number == pull else { throw unknown }
            if step == .merge || pr.merged {
                guard pr.merged, binding.issue == nil || status.issueClosed else {
                    throw WorkflowError("合并或关联 Issue 关闭尚未确认，已暂停交付")
                }
            }
        }
    }
}

private extension Record {
    // 刷新也可能触发重新集成，必须和实际交付核对同一份验收证据与归档。
    func checkedBinding(_ head: VerifiedHead, git: GitWorkspace, remote: DeliveryRemote?) throws -> DeliveryBinding {
        guard view.epoch == head.epoch, view.base == head.base, view.checkpoint == head.candidate,
              archived[head.epoch] == head.base, pendingBest == nil, let plan, let acceptance,
              head == (try acceptance.head(for: view, plan: plan)) else {
            throw WorkflowError("本次交付授权或验收证据已失效")
        }
        guard try git.resolve(git.prefix + "attempts/" + acceptance.attempt.uuidString) == head.candidate else {
            throw WorkflowError("候选归档已变化")
        }
        return try git.deliveryBinding(head, remote: remote)
    }
}

extension WorkflowEngine {
    func refreshDelivery(_ item: Record, job: Execution) async throws {
        let run = item.view
        guard let head = run.verified, let original = item.binding, run.deliveryOptions.isEmpty,
              item.confirmedStep == nil, !item.uncertainDelivery else {
            throw WorkflowError("已有交付回执或缺少原交付目标，无法刷新")
        }
        let git = GitWorkspace(root: store.root, run: run, execution: job)
        let reviewer = harness as? IndependentPullReviewer
        let (binding, target) = try await background {
            let binding = try item.checkedBinding(head, git: git, remote: git.github(reviewer: reviewer))
            return (binding, binding.options.isEmpty ? try git.target() : head.base)
        }
        guard try current(run.id, job).view.revision == run.revision,
              binding.sameLocalTarget(as: original) else { throw WorkflowError("仓库身份或交付状态已变化") }
        // 旧基线的规则可能禁止所有交付。只能把候选带到本地目标的后继重新验收，不能沿用旧授权。
        if target != head.base {
            try await changeBase(target, binding: binding, revision: run.revision, git: git, remote: nil)
            return
        }
        try update(run.id) {
            $0.bind(binding, branch: git.deliveryBranch)
            $0.view.phase = .ready
            $0.note(binding.options.isEmpty ? "仍无可用的交付方式，请检查仓库规则或远端配置" : "交付方式已刷新，请重新核对目标并确认")
        }
    }

    func publish(_ run: WorkflowRun, job: Execution) async throws {
        let git = GitWorkspace(root: store.root, run: run, execution: job)
        let reviewer = harness as? IndependentPullReviewer
        let record = try current(run.id, job)
        let pull = record.delivery == .fastForward ? nil : run.verified
        let count = record.acceptance?.result.passed.count ?? 0
        let remote = try await background { try git.github(reviewer: reviewer, delivery: pull, passedCases: count) }
        try await publish(run, job: job, remote: remote)
    }

    func publish(_ run: WorkflowRun, job: Execution, remote: DeliveryRemote?) async throws {
        let id = run.id
        let item = try current(id, job)
        guard run.phase == .delivering, item.view == run, !item.uncertainDelivery,
              let kind = item.delivery, run.deliveryOptions.contains(kind), let head = run.verified
        else { throw WorkflowError("本次交付授权或验收证据已失效") }
        let git = GitWorkspace(root: store.root, run: run, execution: job)
        let binding = try await background { try item.checkedBinding(head, git: git, remote: remote) }
        guard binding == item.binding, binding.options.contains(kind) else {
            _ = try current(id, job)
            guard let original = item.binding, binding.sameLocalTarget(as: original), item.confirmedStep == nil else {
                throw WorkflowError("仓库身份已变化或已有交付回执，请恢复原仓库配置")
            }
            // 旧授权只用于发现变化。刷新可选目标后终止本次操作，等待用户核对并重新确认。
            try update(id) {
                guard $0.view.revision == run.revision else { throw WorkflowError("交付状态已变化") }
                $0.bind(binding, branch: git.deliveryBranch)
            }
            throw WorkflowError("仓库规则或 origin 已变化，已刷新交付选项，请继续后重新核对目标并确认")
        }

        let steps: [DeliveryStep]
        switch kind {
        case .fastForward: steps = [.fastForward]
        case .pullRequest: steps = [.push, .create]
        case .mergePullRequest: steps = [.push, .create, .merge]
        }
        let destination = kind == .fastForward ? nil : remote
        var revision = run.revision
        for step in steps {
            let status = try await background { try destination?.status() ?? DeliveryStatus(target: git.target()) }
            if status.target != head.base {
                try await changeBase(status.target, binding: binding, revision: revision, git: git, remote: destination)
                return
            }
            var intent = DeliveryIntent(binding: binding, kind: kind, step: step, pull: status.pull?.number)
            switch step {
            case .fastForward:
                try await background { try git.requireCleanCheckout(head.base) }
            case .push:
                if let existing = status.source {
                    guard existing == head.candidate else { throw WorkflowError("远端来源分支已有其他提交，禁止覆盖") }
                    continue
                }
                guard status.pull == nil else { throw WorkflowError("来源分支已删除，请核对已有 PR") }
            case .create:
                guard status.source == head.candidate else { throw WorkflowError("来源分支已变化，请重新确认") }
                if status.pull != nil {
                    try intent.confirm(status)
                    try finishDelivery(intent, status: status, revision: revision)
                    if intent.isFinal(status) { return }
                    revision += 1
                    continue
                }
            case .merge:
                guard let destination, let pull = status.pull, pull.head == head.candidate,
                      status.source == head.candidate else { throw WorkflowError("待合并的 PR 已变化") }
                try await background { try destination.requireMergeApproval(pull, head: head) }
            }
            guard !status.issueClosed else { throw WorkflowError("关联 Issue 已关闭，请先核对") }
            let before = try current(id, job)
            guard before.view.revision == revision, before.delivery == kind, (before.deliveryDeadline ?? .distantPast) > Date(),
                  before.view.verified == head, !before.uncertainDelivery else { throw WorkflowError("交付授权已失效") }
            guard step.canFollow(before.confirmedStep) else {
                throw WorkflowError("已确认的远端结果已变化，请核对仓库，禁止重复写入")
            }
            try update(id) {
                $0.intent = intent
                $0.note("待核对 · \(step.title) · \(head.candidate)")
            }
            revision += 1
            let receipt: DeliveryStatus
            if let destination {
                do {
                    try await background { try destination.apply(step, head: head, pull: status.pull?.number) }
                } catch let rejection as DeliveryRejection {
                    // 先存拒绝回执。即使后续读取失败，重启后仍能只读核对。
                    intent.rejection = rejection
                    try update(id) {
                        guard $0.view.revision == revision else { throw WorkflowError("交付状态已变化") }
                        $0.intent = intent
                        $0.note(rejection.reason + "，等待核对交付结果")
                    }
                    revision += 1
                } catch {
                    // 回执可能在写入后丢失。保留原意图，只能读取结果。
                }
                receipt = try await background { try destination.status() }
            } else {
                receipt = try await background {
                    try? git.fastForward(head)
                    return try git.localReceipt(head)
                }
            }
            if let reason = intent.confirmedNotApplied(receipt) {
                try update(id) {
                    guard $0.view.revision == revision else { throw WorkflowError("交付状态已变化") }
                    $0.intent = nil
                }
                throw WorkflowError(reason + "，继续前须重新授权")
            }
            try intent.confirm(receipt)
            try finishDelivery(intent, status: receipt, revision: revision)
            if intent.isFinal(receipt) { return }
            revision += 1
        }
    }

    private func finishDelivery(_ intent: DeliveryIntent, status: DeliveryStatus, revision: Int) throws {
        let head = intent.binding.head
        try update(head.runID) { item in
            guard item.view.revision == revision, item.view.verified == head else {
                throw WorkflowError("交付回执所属版本已变化")
            }
            item.intent = nil
            item.confirmedStep = intent.step
            let final = intent.isFinal(status)
            if let pr = status.pull {
                item.view.published = pr.url
            } else if intent.step == .fastForward {
                item.view.published = head.candidate
            }
            if final {
                item.view.phase = .delivered
                item.view.deliveryOptions = []
                item.delivery = nil
                item.deliveryDeadline = nil
            }
            let outcome = final ? "已交付" : (item.view.phase == .blocked ? "已核对，继续前须重新授权" : "已核对")
            item.note("\(outcome) · \(intent.step.title) · \(status.pull?.url ?? head.candidate)")
        }
    }

    func reconcileDelivery(_ id: UUID, remote: DeliveryRemote? = nil) async throws {
        guard let item = records[id], item.view.phase == .blocked, item.uncertainDelivery, active[id] == nil,
              let head = item.view.verified else { return }
        let git = GitWorkspace(root: store.root, run: item.view, execution: Execution(deadline: Date().addingTimeInterval(45)))
        guard let intent = item.intent, intent.binding == item.binding,
              intent.binding.head == head else { throw WorkflowError("交付意图与当前验收版本不一致") }
        let reviewer = harness as? IndependentPullReviewer
        let status = try await background {
            let destination = try remote ?? git.github(reviewer: reviewer)
            let current = try git.deliveryBinding(head, remote: destination)
            guard current == intent.binding else { throw WorkflowError("交付目标已变化") }
            if intent.step == .fastForward {
                return try git.localReceipt(head)
            }
            guard let destination else { throw WorkflowError("无法连接已授权的远端仓库") }
            return try destination.status()
        }
        if let reason = intent.confirmedNotApplied(status) {
            try update(id) {
                guard $0.view.revision == item.view.revision else { throw WorkflowError("运行已变化") }
                $0.intent = nil
                $0.note(reason + "，继续前须重新授权")
            }
            return
        }
        try intent.confirm(status)
        try finishDelivery(intent, status: status, revision: item.view.revision)
    }

    private func changeBase(_ oid: String, binding: DeliveryBinding, revision: Int, git: GitWorkspace,
                            remote: DeliveryRemote?) async throws {
        let id = git.runID
        guard git.card.deadline > Date() else { throw WorkflowError("已到截止时间，不能重新集成") }
        try await background { try git.importSuccessor(oid, of: binding.head.base, remote: remote) }
        let old = try current(id, git.execution)
        guard old.view.revision == revision, old.view.verified == binding.head, !old.uncertainDelivery,
              old.archived[old.view.epoch + 1] == nil else { throw WorkflowError("基线已切换或交付结果未查明") }
        try update(id) {
            $0.source = binding.head
            $0.sourceRemote = remote?.repository.lowercased()
            $0.view.epoch += 1
            $0.view.base = oid
            $0.view.checkpoint = oid
            $0.view.verified = nil
            $0.view.deliveryOptions = []
            $0.view.destination = nil
            $0.view.published = nil
            $0.view.permission = nil
            $0.delivery = nil
            $0.deliveryDeadline = nil
            $0.confirmedStep = nil
            $0.binding = nil
            $0.plan = nil
            $0.acceptance = nil
            $0.pendingBest = nil
            $0.retryReason = nil
            $0.view.phase = .queued
            $0.note("目标分支已前进，导入新基线并重新集成 · \(oid)")
        }
    }
}
