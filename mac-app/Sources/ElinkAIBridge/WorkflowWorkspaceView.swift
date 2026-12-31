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

    mutating func startNew(runs: [WorkflowRun]) {
        // 提交和回执查询可能都断线。已受理的原稿可以清空，后续编辑须保留。
        if let accepted = runs.first(where: { $0.card.id == id }) {
            if (try? card(installed: HarnessID.allCases, runs: runs)) == accepted.card {
                self = WorkflowDraft()
                return
            }
            authorizeModels = false
        }
        id = UUID()
    }

    private func eligible(_ run: WorkflowRun) -> Bool {
        run.card.repository == repository && run.card.branch == branch.trimmingCharacters(in: .whitespacesAndNewlines)
            && !run.phase.dependencyUnavailable
    }

    func dependencyChoices(_ runs: [WorkflowRun]) -> [WorkflowRun] {
        runs.filter { dependencies.contains($0.id) || eligible($0) }
    }

    func card(installed: [HarnessID], runs: [WorkflowRun] = [], now: Date = Date()) throws -> WorkflowCard {
        guard repository.hasPrefix("/"), repository != "/" else {
            throw WorkflowError(tr("请选择本机 Git 仓库。", "Choose a local Git repository."))
        }
        let branch = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !branch.isEmpty, branch.count <= 200, !branch.contains(" ") else {
            throw WorkflowError(tr("请填写目标分支。", "Enter the target branch."))
        }
        let goal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !goal.isEmpty, goal.utf8.count <= 8000 else {
            throw WorkflowError(tr("请填写任务目标，不超过 8,000 字节。", "Enter a goal of up to 8,000 bytes."))
        }
        let paths = paths.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard (1...16).contains(paths.count), paths.allSatisfy({ path in
            path == "." || path.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy { !["", ".", "..", ".git"].contains($0.lowercased()) }
        }) else {
            throw WorkflowError(tr("请每行填写一个仓库内的相对路径，最多 16 个。", "Enter up to 16 relative paths, one per line."))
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
        guard dependencies.isSubset(of: Set(runs.filter(eligible).map(\.id))) else {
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

private extension HarnessID {
    var name: String {
        switch self {
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        case .agy: return "Antigravity (agy)"
        case .grok: return "Grok"
        }
    }
}

private extension WorkflowPhase {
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
    @State private var draft = WorkflowDraft()
    @State private var selectedID: UUID?
    @State private var pendingSelection: (id: UUID, draft: WorkflowDraft)?
    @State private var confirmStop = false

    var body: some View {
        GeometryReader { bounds in
            VStack(spacing: 12) {
                service
                HStack(spacing: 12) {
                    tasks
                        .frame(width: min(260, bounds.size.width * 0.32))
                        .listSurface(theme)
                    Group {
                        if let run = client.runs.first(where: { $0.id == selectedID }) {
                            WorkflowRunView(client: client, run: run, theme: theme).id(run.id)
                        } else {
                            WorkflowComposer(client: client, draft: $draft, theme: theme) { pendingSelection = ($0, draft) }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .glassCard(theme)
                }
            }
            .frame(width: bounds.size.width, height: bounds.size.height)
        }
        .accessibilityIdentifier("workflow-workspace")
        .onAppear { selectedID = selectedID ?? client.runs.first?.id }
        .onChange(of: client.runs.first { $0.id == pendingSelection?.id }?.id) { id in
            guard let id else { return }
            if selectedID == nil, draft == pendingSelection?.draft { selectedID = id }
            pendingSelection = nil
        }
        .task(id: active) {
            while active && !Task.isCancelled {
                if !client.busy { client.refresh() }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private var service: some View {
        HStack(spacing: 10) {
            Circle().fill(client.connected ? theme.statusHealthy : theme.statusWarning).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 3) {
                Text(client.status).font(.system(size: 13, weight: .semibold))
                if let error = client.error {
                    Text(error).foregroundStyle(theme.statusCritical).textSelection(.enabled)
                } else {
                    Text(tr("退出 App 后，已授权的任务仍会在本机运行。",
                            "Approved tasks keep running on this Mac after you quit the app."))
                        .foregroundStyle(theme.textSecondary)
                }
            }
            .font(.system(size: 12))
            Spacer(minLength: 0)
            if client.enabled {
                PillButton(title: tr("停用服务…", "Disable service…"), icon: "stop", theme: theme) {
                    confirmStop = true
                }
                .disabled(client.busy || client.runs.contains { $0.phase == .delivering })
                .alert(tr("停用工作流服务？", "Disable the workflow service?"), isPresented: $confirmStop) {
                    Button(tr("停用", "Disable"), role: .destructive) { client.disable() }
                    Button(tr("取消", "Cancel"), role: .cancel) {}
                } message: {
                    Text(tr("停止接单并暂停执行中的任务，保留已有记录。", "Stop accepting tasks and pause active work. Records are kept."))
                }
            } else {
                Button(tr("启用服务", "Enable service")) { client.enable() }
                    .buttonStyle(.borderedProminent)
                    .disabled(client.busy || !WorkflowClient.packaged)
            }
        }
        .layoutPriority(1)
    }

    private var tasks: some View {
        VStack(spacing: 8) {
            HStack {
                Text(tr("任务", "Tasks")).font(.headline)
                Text("\(client.runs.count)").monospacedDigit().foregroundStyle(theme.textSecondary)
                Spacer(minLength: 0)
                PillButton(title: tr("新建", "New"), icon: "plus", theme: theme) {
                    draft.startNew(runs: client.runs)
                    pendingSelection = nil
                    selectedID = nil
                }
            }
            .padding(.horizontal, 4)
            if client.runs.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "tray").font(.system(size: 22))
                    Text(client.connected ? tr("暂无任务", "No tasks yet") : tr("未连接服务", "Service offline"))
                    Text(client.connected ? tr("在右侧填写目标并提交。", "Submit a goal on the right.")
                        : tr("可以先填写草稿，连接后再提交。", "Draft a task now and submit it once connected."))
                        .font(.caption).multilineTextAlignment(.center)
                }
                .foregroundStyle(theme.textSecondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                if !client.connected {
                    Text(tr("上次同步的记录", "Last synced tasks")).font(.caption).foregroundStyle(theme.statusWarning)
                }
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(client.runs) { run in
                            Button { selectedID = run.id } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(run.card.goal).fontWeight(.medium).lineLimit(2)
                                    Text(URL(fileURLWithPath: run.card.repository).lastPathComponent + " · " + run.card.branch)
                                        .foregroundStyle(theme.textSecondary).lineLimit(1)
                                    HStack {
                                        Text(run.phase.label).foregroundStyle(run.phase.color(theme))
                                        Spacer(minLength: 0)
                                        if run.card.agents.count > 1 { Text("Legion") }
                                    }
                                    .font(.caption)
                                }
                                .padding(9)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .rowHighlight(theme, selected: selectedID == run.id, fill: theme.navigationFill)
                            }
                            .buttonStyle(WorkspaceButtonStyle())
                            .accessibilityAddTraits(selectedID == run.id ? .isSelected : [])
                        }
                    }
                }
            }
        }
        .padding(10)
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

private struct WorkflowComposer: View {
    @ObservedObject var client: WorkflowClient
    @Binding var draft: WorkflowDraft
    let theme: PanelTheme
    let select: (UUID) -> Void
    @State private var validation: String?

    private func submit() {
        do {
            let sent = draft
            let card = try sent.card(installed: client.installed, runs: client.runs)
            validation = nil
            client.submit(card) { id in
                if draft.acknowledge(sent) { select(id) }
            }
        } catch {
            validation = error.localizedDescription
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(tr("新任务", "New task")).font(.headline)
                Spacer()
                Picker(tr("模式", "Mode"), selection: $draft.legion) {
                    Text(tr("看板", "Board")).tag(false)
                    Text("Legion").tag(true)
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: 174)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            PanelDivider(theme: theme)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    repository
                    Text(tr("任务目标", "Goal")).fontWeight(.semibold)
                    TextField(tr("描述期望的结果和验收条件", "Describe the outcome and how to verify it"),
                              text: $draft.goal, axis: .vertical)
                        .lineLimit(2...6)
                    Text(tr("允许修改的路径", "Allowed changes")).fontWeight(.semibold)
                    TextField(tr("每行一个相对路径，如 Sources 或 Tests", "One relative path per line, e.g. Sources or Tests"),
                              text: $draft.paths, axis: .vertical)
                        .lineLimit(2...5)
                    if draft.paths.split(whereSeparator: \.isNewline).contains(where: { $0.trimmingCharacters(in: .whitespaces) == "." }) {
                        Text(tr("“.” 允许修改整个仓库。", "“.” allows changes across the repository."))
                            .font(.caption).foregroundStyle(theme.statusWarning)
                    }
                    PanelDivider(theme: theme)
                    seats
                    PanelDivider(theme: theme)
                    limits
                }
                .textFieldStyle(.roundedBorder)
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            PanelDivider(theme: theme)
            VStack(alignment: .leading, spacing: 6) {
                if let validation {
                    Text(validation).font(.caption).foregroundStyle(theme.statusCritical)
                }
                HStack(spacing: 8) {
                    Toggle(tr("自动调用所选模型", "Allow automatic model calls"), isOn: $draft.authorizeModels)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button(draft.authorizeModels ? tr("授权并提交", "Approve and submit") : tr("提交任务", "Submit task")) {
                        submit()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!client.connected)
                }
                Text(tr("使用本机 CLI 登录。模型可读取整个工作树，调用可能产生费用。未勾选时逐次确认，交付另行确认。",
                        "Uses your local CLI sign-in. Models can read the entire worktree. Charges may apply. Leave unchecked to approve each call. Delivery requires separate approval."))
                    .font(.caption).foregroundStyle(theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
        }
        .disabled(client.busy)
    }

    private var repository: some View {
        HStack {
            PillButton(title: tr("选择仓库…", "Choose repo…"), icon: "folder", theme: theme) {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.allowsMultipleSelection = false
                panel.begin { reply in
                    if reply == .OK, let url = panel.url { draft.repository = url.path }
                }
            }
            .fixedSize()
            Text(draft.repository.isEmpty ? tr("未选择", "No folder") : draft.repository)
                .lineLimit(1).truncationMode(.middle)
                .foregroundStyle(theme.textSecondary)
                .help(draft.repository)
                .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "arrow.triangle.branch").foregroundStyle(theme.textSecondary).accessibilityHidden(true)
            TextField(tr("目标分支", "Target branch"), text: $draft.branch)
                .frame(width: 98)
                .accessibilityLabel(tr("目标分支", "Target branch"))
        }
        .onChange(of: draft.repository) { _ in draft.dependencies.removeAll() }
        .onChange(of: draft.branch) { _ in draft.dependencies.removeAll() }
    }

    @ViewBuilder private var seats: some View {
        if draft.legion {
            Text(tr("选择至少两位执行者，各自生成候选。", "Select at least two agents to propose separate changes."))
                .foregroundStyle(theme.textSecondary)
            ForEach(HarnessID.allCases, id: \.self) { cli in
                HStack {
                    Toggle(cli.name, isOn: membership(cli, in: $draft.members))
                        .frame(width: 158, alignment: .leading)
                    modelField(cli.name, role: $draft.executor, cli: cli)
                        .disabled(!draft.members.contains(cli))
                }
            }
        } else {
            roleRow(tr("执行", "Agent"), $draft.executor)
        }
        roleRow(tr("规划", "Planner"), $draft.planner)
        roleRow(tr("复审", "Reviewer"), $draft.reviewer)
        if client.connected {
            let names = client.installed.map(\.name).joined(separator: " · ")
            Text(names.isEmpty ? tr("服务未检测到 CLI。", "No CLI detected.") : tr("已检测到 \(names)", "Detected \(names)"))
                .font(.caption).foregroundStyle(theme.textSecondary)
        }
    }

    private func roleRow(_ title: String, _ role: Binding<WorkflowDraft.Role>) -> some View {
        HStack {
            Text(title).frame(width: 60, alignment: .leading)
            Picker(title, selection: role.cli) {
                ForEach(HarnessID.allCases, id: \.self) { cli in Text(cli.name).tag(cli) }
            }
            .labelsHidden().frame(width: 138)
            modelField(title, role: role, cli: role.wrappedValue.cli)
        }
    }

    private func modelField(_ title: String, role: Binding<WorkflowDraft.Role>, cli: HarnessID) -> some View {
        TextField(tr("默认模型", "Default model"), text: Binding(
            get: { role.wrappedValue.models[cli] ?? "" },
            set: { role.wrappedValue.models[cli] = $0 }
        ))
            .accessibilityLabel(tr("\(title)模型 ID", "\(title) model ID"))
    }

    private func membership<T: Hashable>(_ id: T, in group: Binding<Set<T>>) -> Binding<Bool> {
        Binding(get: { group.wrappedValue.contains(id) }, set: { selected in
            if selected { group.wrappedValue.insert(id) } else { group.wrappedValue.remove(id) }
        })
    }

    @ViewBuilder private var limits: some View {
        let deadline = DatePicker(tr("截止时间", "Deadline"), selection: $draft.deadline)
            .datePickerStyle(.field)
            .fixedSize()
        let rounds = Stepper(tr("最多尝试 \(draft.rounds) 轮", "Up to \(draft.rounds) rounds"), value: $draft.rounds, in: 1...6)
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 24) {
                deadline
                rounds
            }
            VStack(alignment: .leading) {
                deadline
                rounds
            }
        }
        DisclosureGroup(tr("排队与 Issue", "Queue and issue")) {
            VStack(alignment: .leading, spacing: 8) {
                Stepper(tr("优先级 \(draft.priority)", "Priority \(draft.priority)"), value: $draft.priority, in: 0...9)
                TextField(tr("Issue 编号（可选）", "Issue number (optional)"), text: $draft.issue)
                let runs = draft.dependencyChoices(client.runs)
                let missing = draft.dependencies.subtracting(runs.map(\.id)).sorted { $0.uuidString < $1.uuidString }
                if !runs.isEmpty || !missing.isEmpty {
                    Text(tr("等待以下任务完成", "Wait for these tasks")).fontWeight(.medium)
                    ForEach(runs) { run in
                        let label = run.phase.dependencyUnavailable ? "\(run.phase.label) · \(run.card.goal)" : run.card.goal
                        Toggle(label, isOn: membership(run.id, in: $draft.dependencies))
                            .lineLimit(2)
                            .disabled(draft.dependencies.count >= 20 && !draft.dependencies.contains(run.id))
                    }
                    ForEach(missing, id: \.self) { id in
                        Toggle(tr("前置任务已失效", "Unavailable task") + " · " + id.uuidString.prefix(8),
                               isOn: membership(id, in: $draft.dependencies))
                    }
                }
            }
            .padding(.vertical, 6)
        }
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
    @ObservedObject var client: WorkflowClient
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
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(run.phase.label).font(.headline).foregroundStyle(run.phase.color(theme))
                    Spacer(minLength: 0)
                    controls
                }
                Text(run.card.goal).font(.system(size: 16, weight: .semibold)).textSelection(.enabled)
                Text(run.card.repository + " · " + run.card.branch)
                    .foregroundStyle(theme.textSecondary).textSelection(.enabled)
                if !run.detail.isEmpty { Text(run.detail).textSelection(.enabled) }
                if run.uncertainDelivery {
                    Text(tr("交付结果待核对，已锁定操作。", "Delivery is unconfirmed. Controls are locked."))
                        .foregroundStyle(theme.statusWarning)
                    if run.phase == .blocked {
                        Button(tr("只读核对交付结果", "Check delivery status")) { client.reconcile(run) }
                            .disabled(!client.connected || client.busy)
                    }
                } else if run.phase == .waitingPermission, let request = run.permission {
                    permission(request)
                }
                if let receipt = run.published { Text(receipt).textSelection(.enabled) }
                PanelDivider(theme: theme)
                HStack {
                    Button(tr("运行日志", "Run log")) {
                        artifact = Document(snapshot: run, artifact: .log, title: tr("运行日志", "Run log"))
                    }
                    if let head = run.verified {
                        Button(tr("验收 Diff", "Verified diff")) {
                            artifact = Document(snapshot: run, artifact: .diff(nil), title: head.candidate)
                        }
                    }
                }
                .disabled(!client.connected || client.busy)
                if run.phase == .ready, let head = run.verified {
                    delivery(head)
                }
                if !run.attempts.isEmpty {
                    PanelDivider(theme: theme)
                    Text(tr("候选与验证", "Candidates and checks")).font(.headline)
                    ForEach(run.attempts.reversed()) { attempt in
                        candidate(attempt)
                    }
                }
                PanelDivider(theme: theme)
                summary
            }
            .padding(16)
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
        guard client.connected, !client.busy, client.runs.contains(snapshot), snapshot.allows(action) else {
            client.error = tr("任务或授权已变化，请核对后再试。", "Task or approval changed. Check the latest state and retry.")
            return
        }
        client.control(snapshot, action)
    }

    @ViewBuilder private var controls: some View {
        if !run.phase.finished {
            HStack {
                if run.phase == .paused || run.phase == .blocked {
                    Button(tr("恢复", "Resume")) { send(.resume, snapshot: run) }
                        .disabled(!run.allows(.resume))
                } else if run.allows(.pause) {
                    Button(tr("暂停", "Pause")) { send(.pause, snapshot: run) }
                }
                Button(tr("取消任务…", "Cancel task…")) {
                    confirmation = Confirmation(snapshot: run, action: .cancel, title: tr("取消任务", "Cancel task"),
                                                message: run.card.goal)
                }
                .disabled(!run.allows(.cancel))
            }
            .disabled(!client.connected || client.busy)
        }
    }

    private func permission(_ request: PermissionRequest) -> some View {
        let approve = WorkflowAction.decidePermission(id: request.id, digest: request.digest, decision: .allowOnce)
        let deny = WorkflowAction.decidePermission(id: request.id, digest: request.digest, decision: .deny)
        return VStack(alignment: .leading, spacing: 8) {
            Text(tr("允许向模型提供工作树内容？", "Share worktree contents with the model?")).fontWeight(.semibold)
            Text(request.scope).textSelection(.enabled)
            Text(tr("有效期至 ", "Expires ") + request.expiresAt.formatted()).font(.caption)
            HStack {
                Button(tr("允许一次", "Allow once")) { send(approve, snapshot: run) }
                    .buttonStyle(.borderedProminent)
                Button(tr("拒绝", "Deny")) { send(deny, snapshot: run) }
            }
            .disabled(!client.connected || client.busy || !run.allows(approve))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(theme.statusWarning.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
    }

    private func delivery(_ head: VerifiedHead) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(head.base.prefix(12)) → \(head.candidate.prefix(12))")
                .font(.system(.body, design: .monospaced)).textSelection(.enabled)
            if run.deliveryOptions.isEmpty {
                Text(tr("当前没有可用的交付方式。", "No delivery method available."))
                Button(tr("刷新交付方式", "Refresh delivery options")) { send(.resume, snapshot: run) }
                    .disabled(!client.connected || client.busy || !run.allows(.resume))
            }
            let choices = ForEach(run.deliveryOptions, id: \.self) { kind in
                Button(kind.title + "…") {
                    let destination = kind == .fastForward ? run.card.repository : run.destination ?? run.card.repository
                    let message = "\(destination)\n\(run.card.branch)\n\(head.base)\n→ \(head.candidate)"
                    confirmation = Confirmation(snapshot: run, action: .deliver(kind, head), title: kind.title,
                                                message: message)
                }
                .disabled(!client.connected || client.busy || !run.allows(.deliver(kind, head)))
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
            row(tr("进度", "Progress"), tr("第 \(run.round)/\(card.rounds) 轮 · \(run.calls) 次调用",
                                           "Round \(run.round)/\(card.rounds) · \(run.calls) calls"))
            row(tr("截止时间", "Deadline"), card.deadline.formatted())
            row(tr("允许修改", "Allowed changes"), card.paths.joined(separator: " · "))
            row(tr("执行", "Agents"), card.agents.map(seat).joined(separator: ", "))
            row(tr("规划", "Planner"), seat(card.planner))
            row(tr("复审", "Reviewer"), seat(card.reviewer))
            if !run.checkpoint.isEmpty {
                row(tr("检查点", "Checkpoint"), String(run.checkpoint.prefix(12)))
            }
        }
        .monospacedDigit()
    }

    private func candidate(_ attempt: AttemptView) -> some View {
        let label = "\(attempt.producer) · v\(attempt.epoch) · " + tr("第 \(attempt.round) 轮", "Round \(attempt.round)")
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(label).fontWeight(.medium)
                if attempt.passed {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(theme.statusHealthy)
                        .accessibilityLabel(tr("通过", "Passed"))
                }
                Spacer(minLength: 0)
                if let oid = attempt.oid {
                    Button("Diff") {
                        artifact = Document(snapshot: run, artifact: .diff(attempt.id), title: "\(label) · \(oid.prefix(12))")
                    }
                    .disabled(!client.connected || client.busy)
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
                    ScrollView([.horizontal, .vertical]) {
                        Text(verbatim: text.isEmpty ? tr("暂无内容", "No content") : text)
                            .font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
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
