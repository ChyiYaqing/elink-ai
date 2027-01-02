import AppKit
import HarnessKit
import SwiftUI
import WorkflowProtocol

struct WorkflowDraft: Equatable {
    struct Role: Equatable {
        var cli = HarnessID.codex
        var models: [HarnessID: String] = [:]

        func seat(for id: HarnessID) -> Seat {
            let model = models[id, default: ""].trimmingCharacters(in: .whitespacesAndNewlines)
            return Seat(id, model: model.isEmpty ? nil : model)
        }
    }

    private(set) var id = UUID()
    var repository = ""
    var branch = "main"
    var goal = ""
    var paths = ""
    var legion = false
    var members = Set<HarnessID>()
    var executor = Role()
    var planner = Role()
    var reviewer = Role()
    var deadline = Date().addingTimeInterval(3600)
    var rounds = 2
    var priority = 0
    var dependencies = Set<UUID>()
    var issue = ""
    var authorizeModels = false

    // 仅由这次提交的回执消费原草稿。看板同步可能更晚到达。
    mutating func acknowledge(_ sent: WorkflowDraft) -> Bool {
        guard id == sent.id else { return false }
        guard self == sent else { id = UUID(); return false }
        self = WorkflowDraft()
        return true
    }

    mutating func startNew(runs: some Collection<WorkflowRun>) {
        // 提交和回执查询可能都断线。已受理的原稿可以清空，后续编辑须保留。
        if let accepted = runs.first(where: { $0.card.id == id }) {
            let prerequisites = runs.filter { dependencies.contains($0.id) }
            if (try? card(installed: HarnessID.allCases, runs: prerequisites)) == accepted.card {
                self = WorkflowDraft()
                return
            }
            authorizeModels = false
        }
        id = UUID()
    }

    struct Target: Equatable {
        let repository: String
        let branch: String

        func accepts(_ run: WorkflowRun) -> Bool {
            run.card.repository == repository && run.card.branch == branch && !run.phase.dependencyUnavailable
        }

        func unavailable(_ selected: Set<UUID>, in client: WorkflowClient) -> [UUID] {
            selected.filter { id in
                guard let run = client.item(id)?.run else { return true }
                return !accepts(run)
            }.sorted { $0.uuidString < $1.uuidString }
        }
    }

    var target: Target {
        Target(repository: repository, branch: branch.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private var relativePaths: [String] {
        paths.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    mutating func addPaths(_ urls: [URL]) throws {
        let root = URL(fileURLWithPath: repository).standardizedFileURL
        let prefix = root.path + "/"
        let resolved = root.resolvingSymlinksInPath().path + "/"
        let selected = relativePaths
        var additions: [String] = []
        for url in urls {
            let file = url.standardizedFileURL
            let path = String(file.path.dropFirst(prefix.count))
            guard url.isFileURL, file.path.hasPrefix(prefix), file.resolvingSymlinksInPath().path.hasPrefix(resolved),
                  path == path.trimmingCharacters(in: .whitespacesAndNewlines), !path.contains(where: \.isNewline),
                  WorkflowCard.allowedPath(path) else {
                throw WorkflowError(tr("请选择仓库内允许修改的文件或目录。", "Choose files or folders allowed inside this repository."))
            }
            if !selected.contains(path), !additions.contains(path) { additions.append(path) }
        }
        guard selected.count + additions.count <= 16 else {
            throw WorkflowError(tr("最多选择 16 个路径。", "Choose up to 16 paths."))
        }
        guard !additions.isEmpty else { return }
        if !paths.isEmpty && paths.last?.isNewline != true { paths += "\n" }
        paths += additions.joined(separator: "\n")
    }

    func card(installed: [HarnessID], runs: [WorkflowRun] = [], now: Date = Date()) throws -> WorkflowCard {
        guard repository.hasPrefix("/"), repository != "/" else {
            throw WorkflowError(tr("请选择本机 Git 仓库。", "Choose a local Git repository."))
        }
        let branch = target.branch
        guard !branch.isEmpty, branch.count <= 200, !branch.contains(" ") else {
            throw WorkflowError(tr("请填写目标分支。", "Enter the target branch."))
        }
        let goal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !goal.isEmpty, goal.utf8.count <= 8000 else {
            throw WorkflowError(tr("请填写任务目标，不超过 8,000 字节。", "Enter a goal of up to 8,000 bytes."))
        }
        let paths = relativePaths
        guard (1...16).contains(paths.count), paths.allSatisfy({ $0 == "." || WorkflowCard.allowedPath($0) }) else {
            throw WorkflowError(tr("请按行填写允许修改的仓库相对路径，最多 16 个。", "Enter up to 16 permitted relative paths, one per line."))
        }
        let ids = legion ? HarnessID.allCases.filter(members.contains) : [executor.cli]
        guard !legion || ids.count >= 2 else {
            throw WorkflowError(tr("Legion 至少需要两位执行者。", "Select at least two agents for Legion."))
        }
        let agents = ids.map(executor.seat)
        let planner = planner.seat(for: planner.cli)
        let reviewer = reviewer.seat(for: reviewer.cli)
        for seat in agents + [planner, reviewer] {
            guard installed.contains(seat.cli) else {
                throw WorkflowError(tr("服务未检测到 \(seat.cli.name)。", "The service couldn't find \(seat.cli.name)."))
            }
            if let model = seat.model, !HarnessID.validID(model) {
                throw WorkflowError(tr("请检查 \(seat.cli.name) 的模型 ID。", "Check the model ID for \(seat.cli.name)."))
            }
        }
        guard deadline > now, deadline.timeIntervalSince(now) <= 7 * 86400 else {
            throw WorkflowError(tr("请在未来 7 天内选择截止时间。", "Choose a deadline within the next 7 days."))
        }
        guard issue.isEmpty || (Int(issue) ?? 0) > 0 else {
            throw WorkflowError(tr("Issue 编号必须是正整数。", "Enter a positive issue number."))
        }
        guard dependencies.isSubset(of: Set(runs.filter(target.accepts).map(\.id))) else {
            throw WorkflowError(tr("请在「排队与 Issue」中移除已失效的前置任务。", "Remove unavailable tasks under Queue and issue."))
        }
        var card = WorkflowCard(id: id, repository: repository, branch: branch, goal: goal, paths: paths,
                                agents: agents, planner: planner, reviewer: reviewer)
        card.deadline = deadline
        card.rounds = rounds
        card.priority = priority
        card.dependsOn = dependencies.sorted { $0.uuidString < $1.uuidString }
        card.issue = Int(issue)
        card.authorizeModels = authorizeModels
        return card
    }
}

extension HarnessID {
    var name: String {
        switch self {
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        case .agy: return "Antigravity (agy)"
        case .grok: return "Grok"
        }
    }
}

extension WorkflowPhase {
    var label: String {
        switch self {
        case .queued: return tr("排队中", "Queued")
        case .preparing: return tr("准备中", "Preparing")
        case .racing: return tr("执行中", "Running")
        case .finalCheck: return tr("最终验收", "Final checks")
        case .waitingPermission: return tr("待授权", "Needs approval")
        case .paused: return tr("已暂停", "Paused")
        case .blocked: return tr("已阻塞", "Blocked")
        case .reintegrating: return tr("重新集成", "Reintegrating")
        case .ready: return tr("待交付", "Ready to deliver")
        case .delivering: return tr("交付中", "Delivering")
        case .delivered: return tr("已交付", "Delivered")
        case .cancelled: return tr("已取消", "Cancelled")
        case .exhausted: return tr("已达上限", "Limit reached")
        case .alreadySatisfied: return tr("目标已满足", "Already satisfied")
        }
    }

    func color(_ theme: PanelTheme) -> Color {
        switch self {
        case .waitingPermission, .blocked, .exhausted: return theme.statusWarning
        case .ready, .delivered, .alreadySatisfied: return theme.statusHealthy
        default: return running ? theme.statusInfo : theme.textSecondary
        }
    }
}

struct WorkflowWorkspaceView: View {
    @ObservedObject var client: WorkflowClient
    let active: Bool
    let theme: PanelTheme
    var mascots = PixelPetSelection()
    @State private var draft = WorkflowDraft()
    @State private var selectedID: UUID?
    @State private var pendingSelection: (id: UUID, draft: WorkflowDraft)?
    @State private var showTasks = false

    private var selected: WorkflowRunItem? { client.item(selectedID) }

    var body: some View {
        GeometryReader { bounds in
            let hasTasks = !client.items.isEmpty
            let split = hasTasks && bounds.size.width >= 800
            VStack(spacing: 14) {
                HStack(spacing: 10) {
                    if hasTasks && !split {
                        PillButton(title: tr("任务", "Tasks") + " \(client.items.count)",
                                   icon: "list.bullet", theme: theme) { showTasks.toggle() }
                            .popover(isPresented: $showTasks) {
                                tasks.frame(width: 286, height: 352)
                            }
                        if selected != nil { newTask }
                    }
                    if selected == nil {
                        Text(tr("新建任务", "New task")).font(.system(size: 19, weight: .semibold))
                    } else if split {
                        Text(tr("任务详情", "Task details")).font(.system(size: 19, weight: .semibold))
                    }
                    Spacer(minLength: 0)
                    WorkflowServiceStatus(client: client, theme: theme)
                }
                if let error = client.error {
                    Text(error).foregroundStyle(theme.statusCritical).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack(alignment: .top, spacing: 20) {
                    if split {
                        tasks.frame(width: min(248, bounds.size.width * 0.27)).listSurface(theme)
                    }
                    Group {
                        if let selected {
                            WorkflowSelection(item: selected, client: client, available: client.connected && !client.busy, theme: theme)
                                .id(selected.id)
                        } else {
                            WorkflowComposer(client: client, draft: $draft, theme: theme, mascots: mascots) { pendingSelection = ($0, draft) }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            .frame(maxWidth: split ? 1240 : 900, maxHeight: .infinity, alignment: .top)
            .frame(width: bounds.size.width, height: bounds.size.height, alignment: .top)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workflow-workspace")
        .onAppear { selectedID = selected?.id ?? client.items.first?.id }
        .onChange(of: selected?.id) { _ in
            // 换库移除当前任务后，旧记录即使再次同步也不能抢走正在编辑的草稿。
            if selectedID != nil && selected == nil { selectedID = nil }
        }
        .onChange(of: client.item(pendingSelection?.id)?.id) { id in
            guard let id else { return }
            if selected == nil, draft == pendingSelection?.draft { selectedID = id }
            pendingSelection = nil
        }
        .task(id: active) {
            while active && !Task.isCancelled {
                if !client.busy { client.refresh() }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private var newTask: some View {
        let resume = selected != nil && (!draft.goal.isEmpty || !draft.paths.isEmpty || !draft.repository.isEmpty)
        return PillButton(title: resume ? tr("返回草稿", "Resume draft") : tr("新建", "New"),
                          icon: resume ? "square.and.pencil" : "plus", theme: theme) {
            // 返回草稿沿用提交标识。请求或回执中断时，重试仍能找回同一次提交。
            if !resume {
                draft.startNew(runs: client.items.lazy.map(\.run))
                pendingSelection = nil
            }
            selectedID = nil
            showTasks = false
        }
        .disabled(client.busy)
        .accessibilityIdentifier("workflow-new")
    }

    private var tasks: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text(tr("任务", "Tasks")).fontWeight(.semibold)
                Text("\(client.items.count)").monospacedDigit().foregroundStyle(theme.textTertiary)
                Spacer(minLength: 0)
                newTask
            }
            .padding(.horizontal, 4)
            if !client.connected {
                Text(tr("上次同步的记录", "Last synced tasks")).font(.caption).foregroundStyle(theme.textSecondary)
            }
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(client.items) { item in
                        Button {
                            selectedID = item.id
                            showTasks = false
                        } label: {
                            WorkflowQueueRow(item: item, theme: theme)
                                .rowHighlight(theme, selected: selectedID == item.id)
                        }
                        .buttonStyle(WorkspaceButtonStyle())
                        .accessibilityIdentifier("workflow-task-" + item.id.uuidString)
                        .accessibilityAddTraits(selectedID == item.id ? .isSelected : [])
                    }
                }
            }
        }
        .padding(10)
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

#if DEBUG
extension WorkflowWorkspaceView {
    // 模拟提交已获回执，队列尚未同步的时刻，无需启动后台服务。
    init(client: WorkflowClient, acknowledged id: UUID, nextDraft: WorkflowDraft) {
        self.init(client: client, active: false, theme: PanelTheme(.light))
        _draft = State(initialValue: nextDraft)
        _pendingSelection = State(initialValue: (id, nextDraft))
    }
}
#endif

private struct WorkflowServiceStatus: View {
    @ObservedObject var client: WorkflowClient
    let theme: PanelTheme
    @State private var confirmStop = false

    private var label: String {
        switch client.service {
        case .off: return tr("后台未启用，可先起草", "Service off · Drafts available")
        case .unpackaged: return tr("请使用打包后的 App", "Use the packaged app")
        case .requiresApproval: return tr("需允许后台运行", "Approval required")
        case .connecting: return tr("正在连接", "Connecting")
        case .connected:
            let count = client.installed.count
            return tr("后台已连接 · \(count) 个 CLI", "Connected · \(count) " + (count == 1 ? "CLI" : "CLIs"))
        case let .failed(message): return message
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Circle().fill(client.connected ? theme.statusHealthy : theme.statusWarning)
                    .frame(width: 7, height: 7)
                Text(label).font(.system(size: 12, weight: .medium)).monospacedDigit()
                    .foregroundStyle(theme.textSecondary).lineLimit(2)
            }
            .help(client.connected
                  ? client.installed.map(\.name).joined(separator: ", ") + "\n"
                      + tr("退出 App 后，已授权的任务仍会在本机运行。", "Approved tasks keep running after you quit the app.")
                  : label)
            if client.service == .requiresApproval {
                PillButton(title: tr("系统设置", "Settings"), icon: "gearshape", theme: theme) { client.enable() }
            }
            if client.enabled {
                PillButton(title: tr("停用服务…", "Disable…"), icon: "stop", theme: theme) {
                    confirmStop = true
                }
                .disabled(client.delivering > 0)
                .alert(tr("停用工作流服务？", "Disable the workflow service?"), isPresented: $confirmStop) {
                    Button(tr("停用", "Disable"), role: .destructive) { client.disable() }
                    Button(tr("取消", "Cancel"), role: .cancel) {}
                } message: {
                    Text(tr("停止接单并暂停执行中的任务，保留已有记录。", "Stop accepting tasks and pause active work. Records are kept."))
                }
            } else if client.service == .off {
                Button(tr("启用服务", "Enable service")) { client.enable() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!WorkflowClient.packaged)
                    .help(tr("启用后，即使退出 App，已授权的任务也会在本机继续运行。",
                             "Approved tasks keep running on this Mac even after you quit the app."))
            }
        }
        .disabled(client.busy)
    }
}

private struct WorkflowQueueRow: View {
    @ObservedObject var item: WorkflowRunItem
    let theme: PanelTheme

    var body: some View {
        let run = item.run
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Circle().fill(run.phase.color(theme)).frame(width: 6, height: 6)
                Text(run.phase.label)
                Spacer(minLength: 0)
                if run.card.agents.count > 1 { Text("Legion") }
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(theme.textSecondary)
            Text(run.card.goal).fontWeight(.medium).lineLimit(2)
                .multilineTextAlignment(.leading)
            Text(URL(fileURLWithPath: run.card.repository).lastPathComponent + " · " + run.card.branch)
                .font(.system(size: 11)).foregroundStyle(theme.textTertiary)
                .lineLimit(1).truncationMode(.middle)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct WorkflowSelection: View {
    @ObservedObject var item: WorkflowRunItem
    let client: WorkflowClient
    let available: Bool
    let theme: PanelTheme

    var body: some View {
        WorkflowRunView(client: client, available: available, run: item.run, theme: theme)
    }
}

extension WorkflowRun {
    func allows(_ action: WorkflowAction, now: Date = Date()) -> Bool {
        guard !phase.finished, phase != .delivering, !uncertainDelivery else { return false }
        switch action {
        case .cancel: return true
        case .pause: return phase.running || phase == .queued || phase == .waitingPermission
        case .resume:
            return (phase == .paused || phase == .blocked || canRefreshDelivery)
                && (verified != nil || card.deadline > now) && permission == nil
        case let .decidePermission(id, digest, _):
            guard phase == .waitingPermission, let permission else { return false }
            return permission.id == id && permission.digest == digest && permission.expiresAt > now && card.deadline > now
        case let .deliver(kind, head):
            return phase == .ready && verified == head && head.runID == id && head.epoch == epoch
                && head.base == base && head.candidate == checkpoint && deliveryOptions.contains(kind)
        }
    }
}

private extension DeliveryKind {
    var title: String {
        switch self {
        case .fastForward: return tr("本地快进", "Fast-forward")
        case .pullRequest: return tr("推送并创建 PR", "Push and open PR")
        case .mergePullRequest: return tr("合并 PR", "Merge PR")
        }
    }
}

private struct WorkflowRunView: View {
    let client: WorkflowClient
    let available: Bool
    let run: WorkflowRun
    let theme: PanelTheme
    @State private var confirmation: Confirmation?
    @State private var artifact: Document?

    private struct Confirmation: Identifiable {
        let id = UUID()
        let snapshot: WorkflowRun
        let action: WorkflowAction
        let title: String
        let message: String
    }

    private struct Document: Identifiable {
        let id = UUID()
        let snapshot: WorkflowRun
        let artifact: Artifact
        let title: String
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 9) {
                    HStack(spacing: 8) {
                        StateBadge(text: run.phase.label, color: run.phase.color(theme))
                        let rounds = run.round == 0
                            ? tr("最多 \(run.card.rounds) 轮", "Up to \(run.card.rounds) rounds")
                            : tr("第 \(run.round)/\(run.card.rounds) 轮", "Round \(run.round)/\(run.card.rounds)")
                        Text(rounds + tr(" · \(run.calls) 次调用", " · \(run.calls) calls"))
                            .font(.system(size: 12)).foregroundStyle(theme.textSecondary).monospacedDigit()
                        Spacer(minLength: 0)
                        controls
                    }
                    Text(run.card.goal).font(.system(size: 17, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    HStack(spacing: 6) {
                        Image(systemName: "folder")
                        Text(run.card.repository).textSelection(.enabled)
                        Image(systemName: "arrow.triangle.branch").padding(.leading, 6)
                        Text(run.card.branch).monospaced().textSelection(.enabled)
                    }
                    .font(.system(size: 12)).foregroundStyle(theme.textSecondary)
                }

                if run.uncertainDelivery {
                    VStack(alignment: .leading, spacing: 10) {
                        Label(tr("交付结果待核对，已锁定操作。", "Delivery is unconfirmed. Controls are locked."),
                              systemImage: "lock.fill")
                            .fontWeight(.medium).foregroundStyle(theme.statusWarning)
                        if run.phase == .blocked {
                            PillButton(title: tr("只读核对交付结果", "Check delivery status"), icon: "arrow.clockwise", theme: theme) {
                                client.reconcile(run)
                            }
                            .disabled(!available)
                        }
                    }
                } else if run.phase == .waitingPermission, let request = run.permission {
                    permission(request)
                }

                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        if let head = run.verified {
                            Label(tr("已验收版本", "Verified change"), systemImage: "checkmark.shield.fill")
                                .font(.headline).foregroundStyle(theme.statusHealthy)
                            Spacer()
                            PillButton(title: tr("验收 Diff", "Verified diff"), icon: "plus.forwardslash.minus", theme: theme) {
                                artifact = Document(snapshot: run, artifact: .diff(nil), title: tr("验收 Diff", "Verified diff") + " · " + head.candidate)
                            }
                        } else {
                            Text(tr("运行记录", "Activity")).font(.headline)
                            Spacer()
                        }
                        PillButton(title: tr("运行日志", "Run log"), icon: "doc.text", theme: theme) {
                            artifact = Document(snapshot: run, artifact: .log, title: tr("运行日志", "Run log"))
                        }
                    }
                    .disabled(!available)
                    if let head = run.verified {
                        Text("\(head.base.prefix(12)) → \(head.candidate.prefix(12))")
                            .font(.system(size: 13, design: .monospaced)).textSelection(.enabled)
                            .help("\(head.base) → \(head.candidate)")
                    }
                    if !run.detail.isEmpty { Text(run.detail).textSelection(.enabled) }
                    if let receipt = run.published { Text(receipt).textSelection(.enabled) }
                    if run.phase == .ready, !run.uncertainDelivery, let head = run.verified {
                        PanelDivider(theme: theme)
                        delivery(head)
                    }
                }
                .padding(14)
                .background(theme.glassBackground, in: RoundedRectangle(cornerRadius: 10))

                if !run.attempts.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 6) {
                            Text(tr("候选与验证", "Candidates and checks")).font(.headline)
                            Text("\(run.attempts.count)").foregroundStyle(theme.textSecondary).monospacedDigit()
                        }
                        ForEach(run.attempts.reversed()) { attempt in
                            candidate(attempt)
                            PanelDivider(theme: theme)
                        }
                    }
                }
                Text(tr("任务配置", "Task settings")).font(.headline)
                summary
            }
            .padding(.vertical, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .alert(item: $confirmation) { item in
            Alert(title: Text(item.title), message: Text(item.message),
                  primaryButton: .destructive(Text(item.title)) { send(item.action, snapshot: item.snapshot) },
                  secondaryButton: .cancel(Text(tr("返回", "Go back"))))
        }
        .sheet(item: $artifact) { document in
            WorkflowDocumentView(client: client, run: document.snapshot, artifact: document.artifact, title: document.title)
        }
    }

    private func send(_ action: WorkflowAction, snapshot: WorkflowRun) {
        guard client.connected, !client.busy, client.item(snapshot.id)?.run == snapshot, snapshot.allows(action) else {
            client.error = tr("任务或授权已变化，请核对后再试。", "Task or approval changed. Check the latest state and retry.")
            return
        }
        client.control(snapshot, action)
    }

    @ViewBuilder private var controls: some View {
        if !run.phase.finished && !run.uncertainDelivery && run.phase != .delivering {
            HStack(spacing: 10) {
                if run.phase == .paused || run.phase == .blocked {
                    TimelineView(.explicit([run.card.deadline])) { _ in
                        PillButton(title: tr("恢复", "Resume"), icon: "play.fill", theme: theme) { send(.resume, snapshot: run) }
                            .disabled(!run.allows(.resume))
                    }
                } else if run.allows(.pause) {
                    PillButton(title: tr("暂停", "Pause"), icon: "pause.fill", theme: theme) { send(.pause, snapshot: run) }
                }
                Button(tr("取消任务…", "Cancel task…")) {
                    confirmation = Confirmation(snapshot: run, action: .cancel, title: tr("取消任务", "Cancel task"),
                                                message: run.card.goal)
                }
                .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(theme.textSecondary)
                .disabled(!run.allows(.cancel))
            }
            .disabled(!available)
        }
    }

    private func permission(_ request: PermissionRequest) -> some View {
        let approve = WorkflowAction.decidePermission(id: request.id, digest: request.digest, decision: .allowOnce)
        let deny = WorkflowAction.decidePermission(id: request.id, digest: request.digest, decision: .deny)
        let expires = min(request.expiresAt, run.card.deadline)
        return VStack(alignment: .leading, spacing: 10) {
            Label(tr("允许向模型提供工作树内容？", "Share worktree contents with the model?"), systemImage: "lock.shield")
                .font(.headline).foregroundStyle(theme.statusWarning)
            Text(request.scope).lineSpacing(3).textSelection(.enabled)
            TimelineView(.explicit([expires])) { _ in
                let valid = run.allows(approve)
                HStack(spacing: 10) {
                    Text(valid ? tr("有效期至 ", "Expires ") + expires.formatted() : tr("授权已过期", "Approval expired"))
                        .font(.system(size: 12)).foregroundStyle(theme.textSecondary).monospacedDigit()
                    Spacer()
                    Button(tr("拒绝", "Deny")) { send(deny, snapshot: run) }
                    Button(tr("允许一次", "Allow once")) { send(approve, snapshot: run) }
                        .buttonStyle(.borderedProminent)
                }
                .disabled(!available || !valid)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(theme.statusWarning.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder private func delivery(_ head: VerifiedHead) -> some View {
        if run.deliveryOptions.isEmpty {
            Text(tr("当前没有可用的交付方式。", "No delivery method available."))
            PillButton(title: tr("刷新交付方式", "Refresh delivery options"), icon: "arrow.clockwise", theme: theme) {
                send(.resume, snapshot: run)
            }
            .disabled(!available || !run.allows(.resume))
        } else {
            let choices = ForEach(run.deliveryOptions, id: \.self) { kind in
                let icon = kind == .fastForward ? "arrow.right.to.line" : kind == .pullRequest ? "arrow.up" : "arrow.triangle.merge"
                PillButton(title: kind.title + "…", icon: icon, theme: theme) {
                    let destination = kind == .fastForward ? run.card.repository : run.destination ?? run.card.repository
                    let message = "\(destination)\n\(run.card.branch)\n\(head.base)\n→ \(head.candidate)"
                    confirmation = Confirmation(snapshot: run, action: .deliver(kind, head), title: kind.title,
                                                message: message)
                }
                .disabled(!available || !run.allows(.deliver(kind, head)))
            }
            ViewThatFits(in: .horizontal) {
                HStack { choices }
                VStack(alignment: .leading) { choices }
            }
        }
    }

    private var summary: some View {
        let card = run.card
        func seat(_ seat: Seat) -> String {
            seat.cli.name + (seat.model.map { " · " + $0 } ?? "")
        }
        func row(_ label: String, _ value: String) -> some View {
            GridRow {
                Text(label).foregroundStyle(theme.textSecondary)
                Text(value).textSelection(.enabled)
            }
        }
        return Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 7) {
            row(tr("截止时间", "Deadline"), card.deadline.formatted())
            row(tr("允许修改", "Allowed changes"), card.paths.joined(separator: " · "))
            row(tr("规划", "Planner"), seat(card.planner))
            row(tr("执行", "Agents"), card.agents.map(seat).joined(separator: ", "))
            row(tr("独立复审", "Reviewer"), seat(card.reviewer))
            if let issue = card.issue { row("Issue", "#\(issue)") }
            if !run.checkpoint.isEmpty && run.checkpoint != run.verified?.candidate {
                row(tr("检查点", "Checkpoint"), String(run.checkpoint.prefix(12)))
            }
        }
        .monospacedDigit()
    }

    private func candidate(_ attempt: AttemptView) -> some View {
        let name = HarnessID(rawValue: attempt.producer)?.name ?? attempt.producer
        let stage = "v\(attempt.epoch) · " + tr("第 \(attempt.round) 轮", "Round \(attempt.round)")
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(name).fontWeight(.semibold)
                Text(stage).font(.system(size: 12)).foregroundStyle(theme.textSecondary)
                if attempt.passed {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(theme.statusHealthy)
                        .accessibilityLabel(tr("通过", "Passed"))
                }
                Spacer(minLength: 0)
                if let oid = attempt.oid {
                    Text(String(oid.prefix(12))).font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(theme.textSecondary).textSelection(.enabled).help(oid)
                    PillButton(title: "Diff", icon: "plus.forwardslash.minus", theme: theme) {
                        artifact = Document(snapshot: run, artifact: .diff(attempt.id), title: "\(name) · \(stage) · \(oid.prefix(12))")
                    }
                    .disabled(!available)
                }
            }
            if !attempt.summary.isEmpty {
                Text(attempt.summary).textSelection(.enabled).foregroundStyle(theme.textSecondary)
            }
        }
    }
}

private struct WorkflowDocumentView: View {
    let client: WorkflowClient
    let run: WorkflowRun
    let artifact: Artifact
    let title: String
    @Environment(\.dismiss) private var dismiss
    @State private var result: Result<String, Error>?

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text(title).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button(tr("关闭", "Close")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Group {
                switch result {
                case nil: ProgressView()
                case let .failure(error): Text(error.localizedDescription).textSelection(.enabled)
                case let .success(text):
                    if text.isEmpty {
                        Text(tr("暂无内容", "No content")).foregroundStyle(.secondary)
                    } else {
                        WorkflowArtifactText(text: text).accessibilityLabel(title)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(16)
        .frame(width: 740, height: 470)
        .onAppear { client.read(run, artifact) { result = $0 } }
    }
}

/// 日志和 Diff 保持原始行，不在打开窗口时排版整份归档。
struct WorkflowArtifactText: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        let editor = NSTextView(usingTextLayoutManager: false)
        editor.layoutManager?.allowsNonContiguousLayout = true
        editor.isEditable = false
        editor.isSelectable = true
        editor.isRichText = false
        editor.usesFindBar = true
        editor.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        editor.textColor = .textColor
        editor.textContainerInset = NSSize(width: 8, height: 8)
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.isHorizontallyResizable = true
        editor.isVerticallyResizable = true
        editor.textContainer?.widthTracksTextView = false
        editor.textContainer?.containerSize = editor.maxSize
        scroll.documentView = editor
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? NSTextView, editor.string != text else { return }
        editor.string = text
    }
}
