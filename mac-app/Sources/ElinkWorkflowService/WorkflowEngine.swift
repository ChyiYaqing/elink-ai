import Foundation
import WorkflowProtocol
import HarnessKit

actor WorkflowEngine {
    let store: WorkflowStore
    let harness: HarnessRunner
    let capacity: Int
    var records: [UUID: Record]
    var active: [UUID: Execution] = [:]
    private var grants: [UUID: (WorkflowPhase, CheckedContinuation<Void, Error>)] = [:]
    private var reconciling = Set<UUID>()
    private var checked = Set<UUID>()
    private var draining: UUID?
    private var stopExpiry: Date?
    private var stopped: [UUID: Bool] = [:]

    init(root: URL, harness: HarnessRunner = LocalHarness(), capacity: Int = 2) throws {
        let db = try WorkflowStore(root: root)
        self.store = db
        self.harness = harness
        self.capacity = capacity
        var loaded: [UUID: Record] = [:]
        for var item in try db.load() {
            try LocalHarness.reclaimInvocations(root: root, run: item.view.id)
            if item.view.phase.running || item.view.phase == .waitingPermission {
                item.view.revision += 1
                item.view.permission = nil
                item.view.phase = .blocked
                item.delivery = nil
                item.deliveryDeadline = nil
                item.note(item.uncertainDelivery ? "交付中断，须先核对外部结果" : "执行中断，已保留检查点，请确认后继续")
                try db.save(item)
            }
            loaded[item.view.id] = item
        }
        records = loaded
    }

    func handle(_ request: WorkflowRequest) async -> WorkflowReply {
        do {
            switch request {
            case .connect: return .connected(HarnessID.allCases.filter { LocalHarness.executable($0) != nil })
            case let .changes(cursor): return .board(try store.page(after: cursor))
            case let .send(id, command): return .receipt(try accept(id, command))
            case let .receipt(id, hash): return .receipt(try store.receipt(id, digest: hash))
            case let .reconcile(id, revision):
                try await checkDelivery(id, revision: revision)
                return .receipt(id)
            case let .read(id, revision, artifact, offset):
                let data = try await read(id, revision: revision, artifact: artifact)
                guard (0...data.count).contains(offset) else { throw WorkflowError("无效的读取位置") }
                let end = min(offset + 64 * 1024, data.count)
                return .chunk(data.subdata(in: offset..<end), more: end < data.count)
            case let .prepareStop(id, upgrade):
                try await drain(id, upgrade: upgrade)
                return .stopped
            }
        } catch { return .failed(error.localizedDescription) }
    }

    func accept(_ commandID: UUID, _ command: WorkflowCommand) throws -> UUID {
        let hash = try digest(encoded(command))
        if let known = try store.receipt(commandID, digest: hash) { return known }
        guard draining == nil else { throw WorkflowError("服务正在停止") }
        let receipt = (commandID, hash)
        switch command {
        case let .enqueue(card):
            if let existing = records.values.first(where: { $0.view.card.id == card.id && !$0.view.phase.finished }) {
                guard existing.view.card == card else { throw WorkflowError("此卡已有配置不同的运行") }
                try store.save(existing, receipt: receipt, unchanged: true)
                return existing.view.id
            }
            try validate(card)
            var item = Record(view: WorkflowRun(card))
            item.note("已排队")
            try store.save(item, receipt: receipt)
            records[item.view.id] = item
            schedule()
            return item.view.id
        case let .control(id, revision, action):
            guard var item = records[id], item.view.revision == revision, !item.view.phase.finished,
                  !item.uncertainDelivery else { throw WorkflowError("运行状态已变化或交付结果待核对") }
            let phase = item.view.phase
            switch action {
            case .cancel, .pause:
                guard phase != .delivering else { throw WorkflowError("须先核对交付结果") }
                if case .pause = action {
                    item.view.phase = .paused
                    item.note("已暂停")
                } else {
                    item.view.phase = .cancelled
                    item.note("已取消")
                }
                item.view.permission = nil
                item.delivery = nil
            case .resume:
                guard [.blocked, .paused].contains(phase) || item.view.canRefreshDelivery, active[id] == nil,
                      item.view.verified != nil || item.view.card.deadline > Date() else {
                    throw WorkflowError("当前不能继续，授权请求须单独确认")
                }
                let ready = item.view.verified != nil && item.pendingBest == nil && !item.view.deliveryOptions.isEmpty
                item.view.phase = ready ? .ready : .queued
                item.note("已恢复")
            case let .decidePermission(requestID, scope, answer):
                guard let pending = item.view.permission, phase == .waitingPermission, pending.id == requestID,
                      pending.digest == scope, pending.expiresAt > Date(), item.view.card.deadline > Date(),
                      let grant = grants[id] else { throw WorkflowError("授权请求已失效") }
                item.view.permission = nil
                item.view.phase = answer == .allowOnce ? grant.0 : .blocked
                item.note(answer == .allowOnce ? "本次调用已授权" : "用户拒绝了本次调用")
            case let .deliver(kind, head):
                guard phase == .ready, item.view.verified == head, item.view.epoch == head.epoch,
                      item.view.deliveryOptions.contains(kind), active[id] == nil else {
                    throw WorkflowError("交付授权与当前验收结果不符")
                }
                item.delivery = kind
                // 截止时间只限制自动执行。次日仍可显式确认已验收版本，本次交付排队也计入时限。
                item.deliveryDeadline = Date().addingTimeInterval(180)
                item.view.phase = .delivering
                item.note("正在核对目标分支与验收证据")
            }
            item.view.revision += 1
            try store.save(item, receipt: receipt)
            records[id] = item
            if [.paused, .cancelled, .blocked].contains(item.view.phase) { interrupt(id) }
            if item.view.phase == .delivering { checked.remove(id) }
            schedule()
            return id
        }
    }

    private func validate(_ card: WorkflowCard) throws {
        let destination = URL(fileURLWithPath: card.repository).resolvingSymlinksInPath()
        let seats = card.agents + [card.reviewer, card.planner]
        guard card.repository.hasPrefix("/"), !card.repository.utf8.contains(0),
              destination.path != "/", !destination.path.hasPrefix(store.root.path + "/"),
              destination != store.root, !store.root.path.hasPrefix(destination.path + "/"),
              !card.goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, card.goal.utf8.count <= 8000,
              (1...4).contains(card.agents.count), Set(card.agents).count == card.agents.count,
              seats.allSatisfy({ $0.model.map(HarnessID.validID) ?? true }),
              (1...16).contains(card.paths.count),
              card.paths.allSatisfy({ $0 == "." || GitWorkspace.allowedPath($0) }),
              (1...6).contains(card.rounds), (0...9).contains(card.priority),
              !card.branch.isEmpty, card.branch.count <= 200, !card.branch.utf8.contains(0),
              card.deadline > Date(), card.deadline.timeIntervalSinceNow <= 7 * 86400,
              card.dependsOn.count <= 20, !card.dependsOn.contains(card.id),
              card.issue.map({ $0 > 0 }) ?? true else { throw WorkflowError("请检查仓库、分支、目标、路径、执行者和运行限额") }
        for dependency in card.dependsOn {
            guard let run = records[dependency]?.view, run.card.repository == card.repository,
                  run.card.branch == card.branch else { throw WorkflowError("依赖必须指向同仓库同分支的已有运行") }
            guard !run.phase.dependencyUnavailable else { throw WorkflowError("前置任务已取消或已达上限，请移除后再提交") }
        }
    }

    func tick() {
        // 客户端在收到收尾回执后崩溃或注销失败时，不能让仍在运行的服务永久停止接单。
        if let expiry = stopExpiry, expiry < Date() {
            draining = nil
            stopExpiry = nil
        }
        for (id, item) in records {
            let phase = item.view.phase
            if item.uncertainDelivery {
                if phase == .blocked, draining == nil, active[id] == nil, checked.insert(id).inserted {
                    Task { try? await checkDelivery(id, revision: item.view.revision) }
                }
                continue
            }
            if phase == .delivering, active[id] == nil, (item.deliveryDeadline ?? .distantPast) <= Date() {
                try? update(id) {
                    $0.view.phase = .ready
                    $0.delivery = nil
                    $0.deliveryDeadline = nil
                    $0.note("排队期间交付授权已过期，请重新确认")
                }
                continue
            }
            guard !phase.finished, phase != .delivering, item.view.verified == nil else { continue }
            let expired = item.view.card.deadline <= Date()
            if expired || (item.view.permission?.expiresAt ?? .distantFuture) <= Date() {
                interrupt(id)
                try? update(id) { record in
                    record.view.permission = nil
                    record.view.phase = expired ? .exhausted : .blocked
                    record.note(expired ? "已到截止时间" : "授权已过期")
                }
            }
        }
        schedule()
    }

    private func checkDelivery(_ id: UUID, revision: Int) async throws {
        guard draining == nil, let item = records[id], item.view.revision == revision,
              item.view.phase == .blocked, item.uncertainDelivery, active[id] == nil,
              reconciling.insert(id).inserted else { throw WorkflowError("交付状态已更新或正在核对") }
        defer { reconciling.remove(id) }
        try await reconcileDelivery(id)
        schedule()
    }

    private func schedule() {
        guard draining == nil else { return }
        for (id, item) in records where item.view.phase == .queued && active[id] == nil {
            if item.view.card.dependsOn.contains(where: { records[$0]?.view.phase.dependencyUnavailable ?? true }) {
                try? update(id) {
                    $0.view.phase = .blocked
                    $0.note("前置任务已失效，请取消此卡并重新选择前置任务")
                }
            }
        }
        // 授权等待期间让出槽位。获准后与其他可执行的卡片按相同规则排队。
        let queue = records.values.map(\.view).filter { run in
            if active[run.id] != nil { return grants[run.id] != nil && run.phase.running }
            if run.phase == .delivering { return true }
            return run.phase == .queued && run.card.dependsOn.allSatisfy {
                guard let previous = records[$0]?.view else { return false }
                return previous.phase == .alreadySatisfied || previous.phase == .delivered
            }
        }.sorted {
            if $0.card.priority != $1.card.priority { return $0.card.priority > $1.card.priority }
            return $0.createdAt < $1.createdAt
        }
        for run in queue where active.count - grants.count < capacity {
            let id = run.id
            if let grant = grants.removeValue(forKey: id) {
                grant.1.resume()
                continue
            }
            let delivery = run.phase == .delivering
            let deadline = records[id]?.deliveryDeadline ?? .distantPast
            if delivery {
                guard deadline > Date() else { continue }
                if let target = records[id]?.binding, active.keys.contains(where: {
                    guard let other = records[$0], other.view.phase == .delivering,
                          let bound = other.binding, target.branch == bound.branch else { return false }
                    return target.repository == bound.repository || (target.github != nil && target.github == bound.github)
                }) { continue }
            }
            // 次日仍可恢复归档或只读核对交付方式，不延长模型授权。
            let recovery = run.verified != nil
            let job = Execution(deadline: delivery ? deadline : (recovery ? Date().addingTimeInterval(60) : run.card.deadline))
            active[id] = job
            Task { await drive(id, job: job, delivery: delivery) }
        }
    }

    private func interrupt(_ id: UUID) {
        active[id]?.cancel()
        grants.removeValue(forKey: id)?.1.resume(throwing: CancellationError())
    }

    func terminate() async {
        draining = UUID()
        stopExpiry = nil
        // 尽量让已发起的交付先取回回执。超时后由下次启动根据已保存的意图只读核对。
        for id in active.keys where records[id]?.view.phase != .delivering {
            // 先落盘再取消。迟到的调用结果不能把已完成的席位改成失败。
            if let phase = records[id]?.view.phase, phase.running || phase == .waitingPermission {
                try? update(id) {
                    $0.view.phase = .blocked
                    $0.view.permission = nil
                    $0.note("服务停止，已保留检查点，请确认后继续")
                }
            }
            interrupt(id)
        }
        for _ in 0..<80 where !active.isEmpty { try? await Task.sleep(nanoseconds: 100_000_000) }
        for id in active.keys { interrupt(id) }
    }

    private func drain(_ id: UUID, upgrade: Bool) async throws {
        if let previous = stopped[id] {
            guard previous == upgrade, draining == id else { throw WorkflowError("停服请求已失效") }
            return
        }
        guard draining == nil, reconciling.isEmpty, !records.values.contains(where: { $0.view.phase == .delivering }) else {
            throw WorkflowError("交付或停服正在进行，请稍后重试")
        }
        draining = id
        do {
            // 换包期间不得让尚未经过连接自检的新进程抢先派发排队卡片。
            for (key, record) in records where record.view.phase.running
                    || record.view.phase == .queued || record.view.phase == .waitingPermission {
                try update(key) {
                    $0.view.phase = .paused
                    $0.view.permission = nil
                    $0.note("已为停服保存检查点")
                }
                interrupt(key)
            }
            for _ in 0..<100 where !active.isEmpty {
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            guard active.isEmpty else { throw WorkflowError("执行进程尚未收回，已推迟停服") }
            stopped[id] = upgrade
            stopExpiry = Date().addingTimeInterval(30)
        } catch {
            stopped[id] = upgrade
            draining = nil
            schedule()
            throw error
        }
    }

    func update(_ id: UUID, _ mutate: (inout Record) throws -> Void) throws {
        guard var record = records[id] else { throw WorkflowError("找不到运行记录") }
        try mutate(&record)
        record.view.revision += 1
        try store.save(record)
        records[id] = record
    }

    func current(_ id: UUID, _ execution: Execution) throws -> Record {
        try execution.check()
        guard active[id] === execution, let record = records[id],
              record.view.phase.running || record.view.phase == .queued else { throw CancellationError() }
        return record
    }

    func invoke(_ seat: Seat, role: HarnessRole, prompt: String, tree: URL, git: GitWorkspace,
                attempt: UUID? = nil) async throws -> String {
        let id = git.runID
        let record = try current(id, git.execution)
        guard git.epoch == record.view.epoch, record.pendingBest == nil, record.view.card.deadline > Date() else {
            throw CancellationError()
        }
        // 目标已前进时，新工作树可能含有原授权范围外的内容。旧版自动调用授权随基线失效。
        if !record.view.card.authorizeModels || git.epoch != 0 {
            let commit = try await background { try git.git(["rev-parse", "--verify", "HEAD"], at: tree) }
            _ = try current(id, git.execution)
            let scope = """
            \(seat.cli.rawValue) · \(seat.model ?? "default") · \(role.rawValue)
            使用本机 CLI 登录，模型可读取整个工作树，可能产生费用。
            \(record.view.card.repository) @ \(commit.prefix(12))
            可提交范围 · \(role == .implement ? record.view.card.paths.joined(separator: ", ") : "只读")
            """
            let requestID = UUID()
            let expires = min(record.view.card.deadline, Date().addingTimeInterval(900))
            let input = "\(id)/\(git.epoch)/\(requestID)/\(expires.timeIntervalSince1970)/\(commit)/\(scope)/\(prompt)"
            let request = PermissionRequest(id: requestID, scope: scope, digest: digest(Data(input.utf8)), expiresAt: expires)
            guard grants[id] == nil else { throw WorkflowError("已有待处理的授权") }
            try update(id) {
                $0.view.phase = .waitingPermission
                $0.view.permission = request
                $0.note("等待确认向所选模型提供工作树内容")
            }
            try await withCheckedThrowingContinuation {
                grants[id] = (record.view.phase, $0)
                schedule()
            }
            _ = try current(id, git.execution)
            guard request.expiresAt > Date() else { throw WorkflowError("授权已过期") }
        }
        let caller = harness
        try update(id) {
            if let attempt {
                guard case .planned = $0.roundWork?[attempt]?.step else { throw WorkflowError("该席位已经派发") }
                $0.roundWork?[attempt]?.step = .executing
            }
            $0.view.calls += 1
            $0.note("\(role.rawValue) · \(seat.cli.rawValue) · \(seat.model ?? "default")")
        }
        let response = try await background { try caller.call(seat, role: role, prompt: prompt, in: tree, workspace: git) }
        _ = try current(id, git.execution)
        if attempt != nil || response.model != nil {
            try update(id) {
                if let attempt { $0.roundWork?[attempt]?.step = .answered }
                if let model = response.model { $0.note("模型 · \(model.prefix(120))") }
            }
        }
        return response.text
    }

    private func read(_ id: UUID, revision: Int, artifact: Artifact) async throws -> Data {
        guard let item = records[id], item.view.revision == revision else { throw WorkflowError("结果已变化，请刷新") }
        switch artifact {
        case .log: return Data(item.log.joined(separator: "\n").utf8)
        case let .diff(attempt):
            let base: String
            let oid: String
            if let attempt {
                guard let found = item.view.attempts.first(where: { $0.id == attempt }),
                      let candidate = found.oid, let origin = item.archived[found.epoch] else {
                    throw WorkflowError("候选尚未归档")
                }
                base = origin
                oid = candidate
            } else {
                guard let head = item.view.verified else { throw WorkflowError("没有已验收版本") }
                base = head.base
                oid = head.candidate
            }
            let git = GitWorkspace(root: store.root, run: item.view, execution: Execution(deadline: Date().addingTimeInterval(20)))
            return try await background { try Data(git.diff(base, oid).utf8) }
        }
    }

    private func drive(_ id: UUID, job: Execution, delivery: Bool) async {
        defer {
            active[id] = nil
            schedule()
        }
        do {
            let item = try current(id, job)
            let run = item.view
            if delivery {
                try await publish(run, job: job)
            } else if run.verified != nil, item.pendingBest == nil {
                try await refreshDelivery(item, job: job)
            } else {
                try update(id) { $0.view.phase = $0.source == nil ? .preparing : .reintegrating }
                try await execute(id, job: job)
            }
        } catch {
            guard let run = records[id]?.view, run.phase.running || run.phase == .queued else { return }
            try? update(id) {
                $0.view.phase = $0.view.card.deadline <= Date() && $0.view.verified == nil ? .exhausted : .blocked
                $0.delivery = nil
                $0.deliveryDeadline = nil
                $0.note(error.localizedDescription)
            }
        }
    }
}

func background<T>(_ work: @escaping () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .utility).async { continuation.resume(with: Result { try work() }) }
    }
}
