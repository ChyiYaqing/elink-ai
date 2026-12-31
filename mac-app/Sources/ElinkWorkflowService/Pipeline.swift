import Foundation
import WorkflowProtocol
import HarnessKit

private struct NeedsRevision: LocalizedError {
    let errorDescription: String?
    init(_ reason: String) { errorDescription = reason }
}

private struct ReviewUnavailable: LocalizedError {
    let errorDescription: String?
}

private enum AttemptResult {
    case passed(Candidate), retry, stopped(Int), awaitingReview(ReviewUnavailable)
}

private struct Candidate {
    let attempt: AttemptView
    let review: Review
    let lines: Int
    let order: Int

    static func preferred(_ lhs: Candidate, _ rhs: Candidate) -> Bool {
        (lhs.review.risk, lhs.review.complexity, lhs.lines, lhs.order)
            < (rhs.review.risk, rhs.review.complexity, rhs.lines, rhs.order)
    }
}

extension WorkflowEngine {
    func execute(_ id: UUID, job: Execution) async throws {
        let start = try current(id, job)
        let card = start.view.card
        let root = store.root
        let git = GitWorkspace(root: root, run: start.view, execution: job)
        let previous = start.source
        let dependencies = card.dependsOn.compactMap { records[$0]?.view }.filter { $0.phase == .delivered }
        let base = try await background {
            let base = start.view.base.isEmpty ? try git.target() : start.view.base
            func satisfied(at oid: String) throws -> Bool {
                try dependencies.allSatisfy { dependency in
                    let archive = GitWorkspace(root: root, run: dependency, execution: job)
                    guard let head = dependency.verified, head.runID == dependency.id,
                          head.epoch == dependency.epoch else { return false }
                    return try git.includesChange(head.candidate, from: archive, in: oid, imported: previous != nil)
                }
            }
            if try satisfied(at: base) { return base }
            // 重集成可能在冻结基线前就被依赖阻塞。只接受同一目标的后继，不能移动已有归档。
            let blocked = WorkflowError("前置变更还未进入目标分支")
            guard previous != nil, start.view.checkpoint == base, start.plan == nil,
                  !start.view.attempts.contains(where: { $0.epoch == git.epoch }),
                  try git.resolve(git.prefix + "base") == nil else { throw blocked }
            let remote: DeliveryRemote?
            if let expected = start.sourceRemote {
                guard let current = try git.github(), current.repository.lowercased() == expected else {
                    throw WorkflowError("重集成的远端仓库已变化，请先恢复原 origin")
                }
                remote = current
            } else {
                remote = nil
            }
            let latest = try remote?.status().target ?? git.target()
            guard latest != base else { throw blocked }
            try git.importSuccessor(latest, of: base, remote: remote)
            guard try satisfied(at: latest) else { throw blocked }
            return latest
        }
        _ = try current(id, job)
        try update(id) {
            $0.view.base = base
            $0.archived[git.epoch] = base
            if $0.view.checkpoint.isEmpty || base != start.view.base { $0.view.checkpoint = base }
            $0.note("基线 \(base) · 准备隔离工作树")
        }
        try await background { try git.prepare(base: base, previous: previous?.base) }
        _ = try current(id, job)
        if start.pendingBest != nil {
            try await completePromotion(git)
            return
        }

        let verifier = HostVerifier(workspace: git)
        let plan: CheckPlan
        // 旧版可能在预检之前就存下了计划。已有本版候选时必须复用原来的验收标准。
        if let frozen = start.plan, start.view.attempts.contains(where: { $0.epoch == git.epoch }) {
            plan = frozen
        } else {
            let text = try await readOnly(card.planner, role: .plan, prompt: Prompt.plan(card), oid: base, git: git)
            plan = try Prompt.decode(CheckPlan.self, from: text)
            try plan.validate()
            try update(id) {
                $0.note("验收目标 · \(plan.criteria)\n" + plan.checks.map {
                    "\($0.tool.rawValue) · \($0.directory) · \($0.selector) · \($0.expected)"
                }.joined(separator: "\n"))
            }
        }

        let baseline = try await background { try verifier.verify(base, plan: plan) }
        _ = try current(id, job)
        let repeated = try await background { try verifier.verify(base, plan: plan) }
        guard repeated == baseline else { throw WorkflowError("基线结果不稳定，无法复现") }
        _ = try current(id, job)
        try update(id) {
            $0.plan = plan
            $0.note("宿主基线 · \(baseline.description)")
        }
        if baseline.failed.isEmpty {
            try update(id) {
                $0.view.phase = .alreadySatisfied
                $0.note("基线已经满足验收条件 · \(baseline.description)")
            }
            return
        }

        if let previous {
            // 换基线后的独审也可能中断。只重验同一归档，不能再次应用补丁或替换已展示的提交。
            if let saved = start.view.attempts.last(where: { $0.epoch == git.epoch && $0.producer == "Git" }) {
                let archived = try await background { try git.resolve(git.prefix + "attempts/" + saved.id.uuidString) }
                _ = try current(id, job)
                guard saved.oid == nil || saved.oid == archived else { throw WorkflowError("集成候选归档已变化") }
                if let oid = archived {
                    if saved.oid == nil { try saveAttempt(saved.id, in: git, oid: oid, summary: "重新集成") }
                    try await finalize(git, attempt: saved.id, oid: oid, plan: plan, baseline: baseline)
                    return
                }
            }
            let attempt = AttemptView(id: UUID(), epoch: git.epoch, round: start.view.round, producer: "Git")
            try update(id) { $0.view.attempts.append(attempt) }
            let oid = try await background { () throws -> String in
                let tree = try git.open(base, id: attempt.id)
                try git.integrate(previous, into: tree)
                let oid = try git.archive(tree, parent: base, id: attempt.id)
                try git.remove(tree)
                return oid
            }
            try saveAttempt(attempt.id, in: git, oid: oid, summary: "重新集成")
            try await finalize(git, attempt: attempt.id, oid: oid, plan: plan, baseline: baseline)
            return
        }

        var seats = Array(card.agents.indices)
        while true {
            let before = try current(id, job)
            guard before.roundWork != nil || before.view.round < card.rounds else {
                try update(id) {
                    $0.view.phase = .exhausted
                    $0.note("达到尝试上限，保留最后通过的检查点")
                }
                return
            }
            let parent = before.view.checkpoint
            let round: Int
            let attempts: [AttemptView]
            if let work = before.roundWork {
                round = before.view.round
                attempts = before.view.attempts.filter { $0.epoch == git.epoch && $0.round == round }
                seats = attempts.compactMap { work[$0.id]?.index }
                guard !seats.isEmpty, seats.count == attempts.count, seats.allSatisfy(card.agents.indices.contains) else {
                    throw WorkflowError("未完成的席位记录不匹配")
                }
                try update(id) {
                    $0.view.phase = .racing
                    $0.note("继续第 \(round) 轮，核对执行与归档结果")
                }
            } else {
                round = before.view.round + 1
                attempts = seats.map { AttemptView(id: UUID(), epoch: git.epoch, round: round, producer: card.agents[$0].cli.rawValue) }
                try update(id) {
                    $0.view.round = round
                    $0.view.phase = .racing
                    $0.view.attempts += attempts
                    $0.roundWork = Dictionary(uniqueKeysWithValues: zip(attempts.map(\.id), seats.map { SeatWork(index: $0) }))
                    $0.note("第 \(round) 轮 · \(attempts.count) 个候选")
                }
            }
            let prompt = Prompt.implement(card, plan, round: round, feedback: before.retryReason ?? "")
            let outcomes = await withTaskGroup(of: AttemptResult.self) { group in
                var results: [AttemptResult] = []
                for (index, attempt) in zip(seats, attempts) {
                    group.addTask {
                        await self.tryAgent(card.agents[index], index: index, attempt: attempt, parent: parent,
                                            prompt: prompt, git: git, plan: plan, baseline: baseline)
                    }
                    // 用户要求逐次确认时，不得把一次同意广播给其他席位。
                    if !card.authorizeModels || git.epoch != 0, let result = await group.next() { results.append(result) }
                }
                for await result in group { results.append(result) }
                return results
            }
            _ = try current(id, job)
            // 独审没有形成结论。保留本轮的已归档实现和评分，等待用户恢复后再比较。
            for case let .awaitingReview(error) in outcomes { throw error }
            let candidates = outcomes.compactMap { outcome -> Candidate? in
                if case .passed(let candidate) = outcome { return candidate }
                return nil
            }
            for winner in candidates.sorted(by: Candidate.preferred) {
                guard let oid = winner.attempt.oid else { continue }
                do {
                    try await finalize(git, attempt: winner.attempt.id, oid: oid, plan: plan, baseline: baseline)
                    return
                } catch is NeedsRevision {
                    continue
                }
            }
            let after = try current(id, job)
            let results = after.view.attempts.filter { $0.round == round && $0.epoch == git.epoch }
            let reasons = results.map(\.summary).joined(separator: "\n")
            // 失败现场的 Git 引用只用于追溯。登录、协议、权限等异常不能自动触发新的付费调用。
            for case let .stopped(index) in outcomes { seats.removeAll { $0 == index } }
            guard !seats.isEmpty else {
                try update(id) { $0.roundWork = nil }
                throw WorkflowError("本轮无法继续，请检查执行条件 · " + reasons)
            }
            try update(id) {
                $0.roundWork = nil
                $0.retryReason = String(reasons.prefix(2000))
                $0.note("本轮没有通过的方案，保留原检查点")
            }
        }
    }

    private func tryAgent(_ seat: Seat, index: Int, attempt: AttemptView, parent: String, prompt: String,
                          git: GitWorkspace, plan: CheckPlan, baseline: Evidence) async -> AttemptResult {
        var result = attempt
        do {
            let record = try current(git.runID, git.execution)
            guard let work = record.roundWork?[attempt.id] else { throw WorkflowError("找不到执行席位") }
            var failure: Error?
            let tree = git.root.appendingPathComponent("trees/" + attempt.id.uuidString)
            switch work.step {
            case .stopped: return .stopped(index)
            case .retry: return .retry
            case .judged(let review, let lines):
                return .passed(Candidate(attempt: result, review: review, lines: lines, order: index))
            case .planned:
                try await background {
                    if FileManager.default.fileExists(atPath: tree.path) { try git.remove(tree) }
                    _ = try git.open(parent, id: attempt.id)
                }
                do {
                    _ = try await invoke(seat, role: .implement, prompt: prompt, tree: tree, git: git, attempt: attempt.id)
                } catch {
                    if case .planned = records[git.runID]?.roundWork?[attempt.id]?.step {
                        try? await background { try git.remove(tree) }
                        throw error
                    }
                    failure = error
                }
            case .executing:
                // 无法确认写进程已正常退出，已有快照仅供回看，不能重派或送审。
                result.oid = try await background { try git.resolve(git.prefix + "attempts/" + attempt.id.uuidString) }
                throw WorkflowError("实现调用中断，无法确认结果")
            case .answered: break
            }
            let oid = try await background { () throws -> String in
                var archive = git
                archive.execution = Execution(deadline: Date().addingTimeInterval(60))
                let oid = try archive.archive(tree, parent: parent, id: attempt.id)
                if FileManager.default.fileExists(atPath: tree.path) { try archive.remove(tree) }
                return oid
            }
            result.oid = oid
            try saveAttempt(attempt.id, in: git, oid: oid, summary: "已归档 \(oid.prefix(12))")
            if let failure { throw failure }
            guard oid != parent else { throw NeedsRevision("执行者提前结束，未产生改动") }
            let (_, review, lines) = try await judge(git, oid: oid, plan: plan, baseline: baseline)
            let summary = "独审通过 · 风险 \(review.risk) · 复杂度 \(review.complexity) · \(review.reason)"
            try saveAttempt(attempt.id, in: git, oid: oid, summary: summary, step: .judged(review, lines))
            return .passed(Candidate(attempt: result, review: review, lines: lines, order: index))
        } catch let error as ReviewUnavailable {
            try? saveAttempt(attempt.id, in: git, oid: result.oid, summary: error.localizedDescription)
            return .awaitingReview(error)
        } catch {
            try? saveAttempt(attempt.id, in: git, oid: result.oid, summary: error.localizedDescription,
                             step: error is NeedsRevision ? .retry : .stopped)
            return error is NeedsRevision ? .retry : .stopped(index)
        }
    }

    private func saveAttempt(_ attempt: UUID, in git: GitWorkspace, oid: String?, summary: String,
                             step: SeatWork.Step? = nil) throws {
        try update(git.runID) { item in
            guard let n = item.view.attempts.firstIndex(where: { $0.id == attempt && $0.epoch == git.epoch }) else {
                throw WorkflowError("找不到尝试")
            }
            item.view.attempts[n].oid = oid
            item.view.attempts[n].summary = String(summary.prefix(500))
            if item.view.phase.running && item.view.epoch == git.epoch {
                if let step {
                    item.roundWork?[attempt]?.step = step
                    if case .judged = step { item.view.attempts[n].passed = true }
                    else { item.view.attempts[n].passed = false }
                }
                item.note("\(item.view.attempts[n].producer) · \(summary)")
            }
        }
    }

    private func readOnly(_ seat: Seat, role: HarnessRole, prompt: String, oid: String, git: GitWorkspace) async throws -> String {
        let tree = try await background { try git.open(oid) }
        let response: String
        do {
            response = try await invoke(seat, role: role, prompt: prompt, tree: tree, git: git)
        } catch {
            try? await background { try git.remove(tree) }
            throw error
        }
        try await background { try git.remove(tree) }
        _ = try current(git.runID, git.execution)
        return response
    }

    private func judge(_ git: GitWorkspace, oid: String, plan: CheckPlan,
                       baseline: Evidence) async throws -> (Evidence, Review, Int) {
        let id = git.runID
        let base = try current(id, git.execution).view.base
        let (diff, evidence) = try await background { () throws -> (String, Evidence) in
            let diff = try git.reviewDiff(base, oid, plan: plan, baseline: baseline)
            let evidence = try HostVerifier(workspace: git).verify(oid, plan: plan, changedFrom: base)
            guard evidence.covers(baseline) else {
                let reason = evidence.failed.isEmpty ? "未覆盖全部基线用例、子测试或测试源文件" : evidence.description
                throw NeedsRevision("宿主验证未通过 · \(reason)")
            }
            return (diff, evidence)
        }
        _ = try current(id, git.execution)
        try update(id) { $0.note("宿主复验 · \(oid.prefix(12)) · \(evidence.description)") }
        let review: Review
        do {
            let response = try await readOnly(git.card.reviewer, role: .review,
                prompt: Prompt.review(git.card, plan, evidence: evidence, diff: diff), oid: oid, git: git)
            review = try Prompt.decode(Review.self, from: response)
            guard review.isValid else { throw WorkflowError("独审未提供有效评分和理由") }
        } catch {
            throw ReviewUnavailable(errorDescription: "独审未完成 · " + error.localizedDescription)
        }
        guard review.passes else { throw NeedsRevision("独审阻断 · " + (review.blockers + [review.reason]).joined(separator: " ")) }
        return (evidence, review, diff.split(separator: "\n").count)
    }

    private func finalize(_ git: GitWorkspace, attempt: UUID, oid: String, plan: CheckPlan,
                          baseline: Evidence) async throws {
        let id = git.runID
        _ = try current(id, git.execution)
        try update(id) {
            $0.view.phase = .finalCheck
            $0.note("最终复验与独立复审 · \(oid.prefix(12))")
        }
        let proof: Evidence
        let review: Review
        do {
            (proof, review, _) = try await judge(git, oid: oid, plan: plan, baseline: baseline)
        } catch let error as NeedsRevision {
            try saveAttempt(attempt, in: git, oid: oid, summary: "最终复验未通过 · \(error.localizedDescription)", step: .retry)
            throw error
        }
        _ = try current(id, git.execution)
        let acceptance = Acceptance(attempt: attempt, baseline: baseline, result: proof, review: review, reviewID: UUID())
        try update(id) { item in
            guard let n = item.view.attempts.firstIndex(where: { $0.id == attempt && $0.oid == oid }) else {
                throw WorkflowError("验收版本与归档不符")
            }
            item.view.attempts[n].passed = true
            item.view.attempts[n].summary = "最终复验通过 · \(proof.description) · \(review.reason.prefix(350))"
            let head = try acceptance.head(for: item.view, plan: plan)
            item.acceptance = acceptance
            item.roundWork = nil
            item.pendingBest = item.view.checkpoint
            item.view.checkpoint = oid
            item.view.verified = head
            item.note("复审通过 · \(review.reason) · \(head.evidenceDigest.prefix(12))")
        }
        try await completePromotion(git)
    }

    // 数据库已保存完整证据。重启时只对账私有引用和交付目的地，不能再调一次模型。
    private func completePromotion(_ git: GitWorkspace) async throws {
        let id = git.runID
        let record = try current(id, git.execution)
        guard let previous = record.pendingBest, let acceptance = record.acceptance, let plan = record.plan,
              let head = record.view.verified, head.candidate == record.view.checkpoint,
              head == (try acceptance.head(for: record.view, plan: plan)) else {
            throw WorkflowError("待推进的验收版本已失效")
        }
        let reviewer = harness as? IndependentPullReviewer
        let binding = try await background {
            guard try git.resolve(git.prefix + "attempts/" + acceptance.attempt.uuidString) == head.candidate else {
                throw WorkflowError("候选归档已变化")
            }
            try git.setBest(head.candidate, from: previous)
            return try git.deliveryBinding(head, remote: git.github(reviewer: reviewer))
        }
        _ = try current(id, git.execution)
        try update(id) { item in
            item.pendingBest = nil
            item.source = nil
            item.sourceRemote = nil
            item.view.phase = .ready
            item.bind(binding, branch: git.deliveryBranch)
            item.note("待交付 · \(head.candidate.prefix(12)) · \(acceptance.result.description)")
            if binding.options.isEmpty {
                item.note("验收通过。仓库规则或远端配置未允许自动交付，请查看 Diff 和日志")
            }
        }
    }
}
