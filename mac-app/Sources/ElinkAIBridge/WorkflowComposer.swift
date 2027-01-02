import AppKit
import HarnessKit
import SwiftUI
import WorkflowProtocol

struct WorkflowComposer: View {
    @ObservedObject var client: WorkflowClient
    @Binding var draft: WorkflowDraft
    let theme: PanelTheme
    let mascots: PixelPetSelection
    let select: (UUID) -> Void
    @State private var validation: String?
    @State private var scheduling = false
    @FocusState private var focus: Field?
    private enum Field { case goal, paths, branch }

    private func submit() {
        do {
            let sent = draft
            let dependencies = sent.dependencies.compactMap { client.item($0)?.run }
            let card = try sent.card(installed: client.installed, runs: dependencies)
            validation = nil
            client.submit(card) { id in
                if draft.acknowledge(sent) { select(id) }
            }
        } catch {
            validation = error.localizedDescription
        }
    }

    var body: some View {
        GeometryReader { bounds in
            let height = bounds.size.height
            let compact = height < 520
            let tall = height >= 680
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: tall ? 22 : compact ? 9 : 16) {
                        goal(height: max(52, (height - (draft.legion ? 480 : 360)) / 2))
                        scope(height: max(32, height * 0.09 - 14))
                        WorkflowStages(legion: $draft.legion, planner: $draft.planner, executor: $draft.executor,
                                       reviewer: $draft.reviewer, members: $draft.members, automatic: draft.authorizeModels,
                                       installed: client.connected ? client.installed : nil, spacious: tall,
                                       connectorWidth: max(14, (bounds.size.width - 500) / 5), theme: theme, mascots: mascots)
                        limits
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, compact ? 6 : 14)
                }
                PanelDivider(theme: theme)
                footer
            }
        }
        .disabled(client.busy)
        .onChange(of: draft.repository) { _ in draft.dependencies.removeAll() }
        .onChange(of: draft.branch) { _ in
            if !draft.dependencies.isEmpty { draft.dependencies.removeAll() }
        }
    }

    private func goal(height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(tr("任务目标与验收", "Goal and acceptance criteria"))
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(tr("根据仓库自动推导验收步骤", "Checks are inferred from your repository"))
                    .font(.system(size: 11)).foregroundStyle(theme.textSecondary)
            }
            .padding(.horizontal, 14).padding(.top, 12)
            editor(.goal, text: $draft.goal, height: height,
                   prompt: tr("例如，修复清空购物车后总价没有归零的问题。\n验收时，空购物车应显示 0，现有折扣测试仍须通过。",
                              "For example, fix the total after clearing the cart.\nAn empty cart should show zero and existing discount tests should still pass."))
                .padding(.horizontal, 9).padding(.vertical, 6)
            PanelDivider(theme: theme)
            repository.padding(.horizontal, 12).padding(.vertical, 6)
        }
        .background(theme.glassBackground, in: RoundedRectangle(cornerRadius: 10))
        .overlay(outline(focused: focus == .goal || focus == .branch))
    }

    private func editor(_ field: Field, text: Binding<String>, height: CGFloat, prompt: String) -> some View {
        let goal = field == .goal
        return TextEditor(text: text)
            .scrollContentBackground(.hidden)
            .focused($focus, equals: field)
            .font(goal ? .system(size: 15) : .system(size: 13, design: .monospaced))
            .disableAutocorrection(true)
            .frame(height: height)
            .overlay(alignment: .topLeading) {
                if text.wrappedValue.isEmpty {
                    Text(prompt).font(.system(size: goal ? 15 : 13))
                        .foregroundStyle(theme.textTertiary)
                        .padding(.horizontal, 5)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .accessibilityLabel(goal ? tr("任务目标与验收", "Goal and acceptance criteria") : tr("允许修改的路径", "Allowed paths"))
            .accessibilityHint(prompt)
            .accessibilityIdentifier(goal ? "workflow-goal" : "workflow-paths")
    }

    private func outline(focused: Bool) -> some View {
        RoundedRectangle(cornerRadius: 10)
            .strokeBorder(focused ? theme.controlAccent : theme.glassBorder, lineWidth: focused ? 1.5 : 0.5)
            .allowsHitTesting(false)
    }

    private var repository: some View {
        HStack(spacing: 10) {
            Button {
                let panel = NSOpenPanel()
                let id = draft.id
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.allowsMultipleSelection = false
                panel.begin { reply in
                    if reply == .OK, id == draft.id, let url = panel.url { draft.repository = url.path }
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "folder").foregroundStyle(theme.controlAccent)
                    Text(draft.repository.isEmpty ? tr("选择仓库…", "Choose repository…") : draft.repository)
                        .lineLimit(1).truncationMode(.middle)
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                }
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 6).frame(height: 26)
                .rowHighlight(theme)
            }
            .buttonStyle(WorkspaceButtonStyle())
            .help(draft.repository.isEmpty ? tr("选择本机 Git 仓库", "Choose a local Git repository") : draft.repository)
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.branch").foregroundStyle(theme.textSecondary)
                TextField(tr("目标分支", "Target branch"), text: $draft.branch)
                    .focused($focus, equals: .branch)
                    .font(.system(size: 12, design: .monospaced))
                    .textFieldStyle(.plain)
                    .frame(width: 116)
                    .accessibilityLabel(tr("目标分支", "Target branch"))
            }
            .padding(.horizontal, 8).frame(height: 26)
            .background(theme.controlHoverFill, in: RoundedRectangle(cornerRadius: 7))
        }
    }

    private func scope(height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(tr("允许修改的路径", "Allowed paths")).fontWeight(.semibold)
                Spacer()
                if !draft.repository.isEmpty {
                    Button(action: choosePaths) {
                        Label(tr("添加路径…", "Add paths…"), systemImage: "plus")
                            .font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 6).frame(height: 22)
                            .rowHighlight(theme)
                    }
                    .buttonStyle(WorkspaceButtonStyle())
                }
            }
            editor(.paths, text: $draft.paths, height: height,
                   prompt: tr("每行一个相对路径，例如 Sources 或 Tests", "One relative path per line, e.g. Sources or Tests"))
                .padding(8)
                .background(theme.glassBackground, in: RoundedRectangle(cornerRadius: 10))
                .overlay(outline(focused: focus == .paths))
            if draft.paths.split(whereSeparator: \.isNewline).contains(where: { $0.trimmingCharacters(in: .whitespaces) == "." }) {
                Label(tr("“.” 允许修改整个仓库。", "“.” allows changes across the repository."), systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(theme.statusWarning)
            }
        }
    }

    private func choosePaths() {
        let panel = NSOpenPanel()
        let id = draft.id
        let repository = draft.repository
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: repository)
        panel.begin { reply in
            guard reply == .OK, id == draft.id, repository == draft.repository else { return }
            do {
                try draft.addPaths(panel.urls)
                validation = nil
            } catch {
                validation = error.localizedDescription
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let validation {
                Label(validation, systemImage: "exclamationmark.circle")
                    .font(.callout).foregroundStyle(theme.statusCritical).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 12) {
                let automatic = tr("自动调用所选模型", "Allow automatic model calls")
                Toggle(automatic, isOn: $draft.authorizeModels)
                    .toggleStyle(.switch).controlSize(.small).fontWeight(.medium)
                    .accessibilityLabel(automatic)
                    .accessibilityIdentifier("workflow-automatic")
                Spacer(minLength: 0)
                Button(action: submit) {
                    Label(draft.authorizeModels ? tr("授权并提交", "Approve and submit") : tr("提交任务", "Submit task"),
                          systemImage: "arrow.up.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .padding(.horizontal, 14).frame(height: 32)
                        .foregroundStyle(theme.accentForeground)
                        .background(theme.segmentedTint, in: RoundedRectangle(cornerRadius: 7))
                        .contentShape(Rectangle())
                }
                .buttonStyle(WorkspaceButtonStyle())
                .disabled(!client.connected)
                .accessibilityIdentifier("workflow-submit")
                .help(client.connected ? tr("检查并提交草稿", "Validate and submit this draft")
                       : tr("启用并连接后台服务后即可提交", "Connect to the background service to submit"))
            }
            let access = tr("使用本机 CLI 登录，模型可读取整个工作树，调用可能收费。",
                            "Uses local CLI sign-ins. Models can read the full worktree and may incur charges. ")
            Text(access + (draft.authorizeModels
                ? tr("更换基线后需重新授权，交付另行确认。", "A new base requires fresh approval. Delivery is confirmed separately.")
                : tr("每次调用和交付均需确认。", "Approve each call and delivery separately.")))
                .font(.system(size: 11)).foregroundStyle(theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 10)
    }

    private var limits: some View {
        HStack(spacing: 12) {
            WorkflowTiming(deadline: $draft.deadline, rounds: $draft.rounds)
            Spacer(minLength: 0)
            Button { scheduling.toggle() } label: {
                HStack(spacing: 6) {
                    if draft.priority > 0 || !draft.issue.isEmpty || !draft.dependencies.isEmpty {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(theme.controlAccent)
                    }
                    Text(tr("排队与 Issue", "Queue and issue"))
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                }
                .padding(.horizontal, 7).frame(height: 26)
                .rowHighlight(theme, selected: scheduling)
            }
            .buttonStyle(WorkspaceButtonStyle()).fixedSize()
            .popover(isPresented: $scheduling) {
                WorkflowQueueSettings(client: client, draft: $draft, theme: theme)
            }
        }
        .font(.system(size: 12)).monospacedDigit()
    }
}

private struct WorkflowTiming: View {
    @Binding var deadline: Date
    @Binding var rounds: Int

    var body: some View {
        let date = DatePicker(tr("截止时间", "Deadline"), selection: $deadline)
            .datePickerStyle(.field).fixedSize()
        let retries = Stepper(tr("最多尝试 \(rounds) 轮", "Up to \(rounds) rounds"), value: $rounds, in: 1...6)
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 18) { date; retries }.fixedSize()
            VStack(alignment: .leading, spacing: 6) { date; retries }
        }
    }
}

struct WorkflowQueueSettings: View {
    let client: WorkflowClient
    @Binding var draft: WorkflowDraft
    let theme: PanelTheme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(tr("排队与 Issue", "Queue and issue")).font(.headline)
            HStack(spacing: 18) {
                Stepper(tr("优先级 \(draft.priority)", "Priority \(draft.priority)"), value: $draft.priority, in: 0...9)
                TextField(tr("Issue 编号（可选）", "Issue number (optional)"), text: $draft.issue)
                    .textFieldStyle(.roundedBorder)
            }
            PanelDivider(theme: theme)
            Text(tr("等待以下任务完成", "Wait for these tasks")).fontWeight(.medium)
            WorkflowDependencies(client: client, target: draft.target, theme: theme)
                .environment(\.workflowSelection, $draft.dependencies)
        }
        .padding(16)
        .frame(width: 380)
    }
}

// 勾选只影响列表里的复选框，避免每次点选都重新筛选同仓库、同分支的任务。
private struct WorkflowSelectionKey: EnvironmentKey {
    static let defaultValue = Binding.constant(Set<UUID>())
}

private extension EnvironmentValues {
    var workflowSelection: Binding<Set<UUID>> {
        get { self[WorkflowSelectionKey.self] }
        set { self[WorkflowSelectionKey.self] = newValue }
    }
}

private struct WorkflowDependencies: View {
    @ObservedObject var client: WorkflowClient
    let target: WorkflowDraft.Target
    let theme: PanelTheme

    var body: some View {
        let choices = client.items.filter { target.accepts($0.run) }
        WorkflowDependencyList(client: client, choices: choices, target: target, theme: theme)
    }
}

private struct WorkflowDependencyList: View {
    let client: WorkflowClient
    let choices: [WorkflowRunItem]
    let target: WorkflowDraft.Target
    let theme: PanelTheme
    @Environment(\.workflowSelection) private var selection
    private var selected: Set<UUID> { selection.wrappedValue }

    var body: some View {
        let missing = target.unavailable(selected, in: client)
        if choices.isEmpty && missing.isEmpty {
            Text(tr("同一仓库和分支下暂无可选任务。", "No eligible tasks on the same repository and branch."))
                .foregroundStyle(theme.textSecondary)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(missing, id: \.self) { id in
                        let goal = client.item(id)?.run.card.goal ?? String(id.uuidString.prefix(8))
                        Toggle(tr("前置任务已失效", "Unavailable task") + " · " + goal, isOn: membership(id))
                            .lineLimit(2).foregroundStyle(theme.statusWarning)
                    }
                    ForEach(choices) { item in
                        Toggle(item.run.card.goal, isOn: membership(item.id))
                            .lineLimit(2).help(item.run.card.goal)
                            .disabled(selected.count >= 20 && !selected.contains(item.id))
                    }
                }
            }
            .frame(height: min(238, CGFloat(choices.count + missing.count) * 44))
        }
    }

    private func membership(_ id: UUID) -> Binding<Bool> {
        Binding(get: { selected.contains(id) }, set: { enabled in
            if enabled { selection.wrappedValue.insert(id) } else { selection.wrappedValue.remove(id) }
        })
    }
}

private struct WorkflowStages: View {
    @Binding var legion: Bool
    @Binding var planner: WorkflowDraft.Role
    @Binding var executor: WorkflowDraft.Role
    @Binding var reviewer: WorkflowDraft.Role
    @Binding var members: Set<HarnessID>
    let automatic: Bool
    let installed: [HarnessID]?
    let spacious: Bool
    let connectorWidth: CGFloat
    let theme: PanelTheme
    let mascots: PixelPetSelection
    @FocusState private var editing: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(tr("执行流程", "Workflow")).fontWeight(.semibold)
                Spacer()
                Picker(tr("执行模式", "Execution mode"), selection: $legion) {
                    Text(tr("看板 · 单人", "Board · Solo")).tag(false)
                    Text(tr("Legion · 小队", "Legion · Team")).tag(true)
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
            }
            VStack(spacing: 12) {
                HStack(spacing: 0) {
                    role(tr("规划", "Plan"), $planner)
                    connector
                    if legion {
                        VStack(spacing: 4) {
                            Text(automatic ? tr("并行执行", "Parallel work") : tr("依次执行", "One at a time"))
                                .fontWeight(.semibold)
                            HStack(spacing: 5) {
                                if members.isEmpty {
                                    Image(systemName: "person.2")
                                    Text(tr("选择成员", "Pick agents"))
                                } else {
                                    ForEach(HarnessID.allCases.filter(members.contains), id: \.self) { cli in
                                        pet(cli)
                                    }
                                }
                            }
                            .frame(height: 28)
                            Text(tr("独立工作树", "Separate worktrees"))
                                .font(.system(size: 11)).foregroundStyle(theme.textSecondary).frame(height: 18)
                        }
                        .frame(minWidth: 114, maxWidth: .infinity)
                    } else {
                        role(tr("执行", "Implement"), $executor)
                    }
                    connector
                    VStack(spacing: 4) {
                        Text(tr("本机验收", "Verify")).fontWeight(.semibold)
                        Image(systemName: "checkmark.shield")
                            .font(.system(size: 19, weight: .medium))
                            .foregroundStyle(theme.statusInfo)
                            .frame(height: 28)
                        Text(tr("基线与候选", "Base & changes"))
                            .font(.system(size: 11)).foregroundStyle(theme.textSecondary).frame(height: 18)
                    }
                    .frame(minWidth: 114, maxWidth: .infinity)
                    connector
                    role(tr("独立复审", "Review"), $reviewer)
                }
                if legion {
                    PanelDivider(theme: theme)
                    HStack {
                        Text(tr("选择 2–4 位执行者", "Select 2–4 agents"))
                        Spacer()
                        if !automatic {
                            Text(tr("开启自动调用后可并行执行", "Enable automatic calls to run in parallel"))
                                .foregroundStyle(theme.textSecondary)
                        }
                        Text(tr("已选 \(members.count) 位", "\(members.count) selected")).monospacedDigit()
                    }
                    .font(.system(size: 12, weight: .medium))
                    HStack(alignment: .top, spacing: 8) {
                        ForEach(HarnessID.allCases, id: \.self) { cli in
                            VStack(spacing: 4) {
                                let selected = members.contains(cli)
                                Button {
                                    if selected { members.remove(cli) } else { members.insert(cli) }
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: selected ? "checkmark.square.fill" : "square")
                                            .foregroundStyle(selected ? theme.controlAccent : theme.textTertiary)
                                        pet(cli)
                                        Text(cli.shortName)
                                    }
                                    .frame(maxWidth: .infinity).frame(height: 28)
                                    .rowHighlight(theme, selected: selected)
                                }
                                .buttonStyle(WorkspaceButtonStyle())
                                .accessibilityIdentifier("workflow-member-" + cli.rawValue)
                                .accessibilityAddTraits(selected ? .isSelected : [])
                                modelField(cli.name, role: $executor, cli: cli)
                                    .disabled(!selected)
                            }
                            .frame(maxWidth: .infinity)
                        }
                    }
                }
            }
            .font(.system(size: 12))
            .padding(.horizontal, 12).padding(.vertical, spacious ? 18 : 10)
            .background(theme.glassBackground.opacity(theme.dark ? 0.75 : 1), in: RoundedRectangle(cornerRadius: 10))
            if let installed {
                let missing = HarnessID.allCases.filter { !installed.contains($0) }
                if !missing.isEmpty {
                    let names = missing.map(\.name).joined(separator: ", ")
                    Label(tr("服务未检测到 \(names)", "Not detected by the service: \(names)"),
                          systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(theme.textSecondary)
                }
            }
        }
    }

    private var connector: some View {
        HStack(spacing: -4) {
            Rectangle().frame(height: 1)
            Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
        }
        .frame(width: connectorWidth)
        .foregroundStyle(theme.textTertiary.opacity(0.7))
        .accessibilityHidden(true)
    }

    private func pet(_ cli: HarnessID) -> some View {
        PixelPetView(art: mascots.art(for: cli.kind), color: cli.kind.accentColor(dark: theme.dark))
            .frame(width: 20, height: 15).accessibilityHidden(true)
    }

    private func role(_ title: String, _ role: Binding<WorkflowDraft.Role>) -> some View {
        let current = role.wrappedValue.cli
        return VStack(spacing: 4) {
            Text(title).fontWeight(.semibold)
            HStack(spacing: 5) {
                pet(current)
                Menu(current.shortName) {
                    Picker(title, selection: role.cli) {
                        ForEach(HarnessID.allCases, id: \.self) { cli in Text(cli.name).tag(cli) }
                    }
                    .pickerStyle(.inline)
                }
                .menuStyle(.borderlessButton).fixedSize()
                .tint(theme.textPrimary)
                .accessibilityLabel(title + " · " + current.name)
            }
            .padding(.horizontal, 8).frame(height: 28)
            .background(current.kind.accentColor(dark: theme.dark).opacity(theme.dark ? 0.13 : 0.08), in: RoundedRectangle(cornerRadius: 7))
            modelField(title, role: role, cli: current)
        }
        .frame(minWidth: 114, maxWidth: .infinity)
    }

    private func modelField(_ title: String, role: Binding<WorkflowDraft.Role>, cli: HarnessID) -> some View {
        let field = title + "." + cli.rawValue
        let value = role.wrappedValue.models[cli] ?? ""
        return TextField("", text: Binding(
            get: { role.wrappedValue.models[cli] ?? "" },
            set: { role.wrappedValue.models[cli] = $0 }
        ))
        .focused($editing, equals: field)
        .font(.system(size: 11)).multilineTextAlignment(.center)
        .textFieldStyle(.plain)
        .frame(height: 18)
        .frame(maxWidth: 132)
        .background(editing == field ? theme.controlHoverFill : .clear, in: RoundedRectangle(cornerRadius: 5))
        .overlay {
            if value.isEmpty && editing != field {
                HStack(spacing: 3) {
                    Text(tr("默认模型", "Default model"))
                    Image(systemName: "pencil").font(.system(size: 10))
                }
                .font(.system(size: 11)).foregroundStyle(theme.textTertiary)
                .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .help(value.isEmpty ? tr("填写模型 ID，留空使用 CLI 默认模型。", "Enter a model ID or leave blank for the CLI default.") : value)
        .accessibilityLabel(tr("\(title)模型 ID", "\(title) model ID"))
    }

}

private extension HarnessID {
    var shortName: String {
        switch self {
        case .claude: return "Claude"
        case .agy: return "agy"
        default: return name
        }
    }

    var kind: AgentKind {
        switch self {
        case .claude: return .claude
        case .codex: return .codex
        case .agy: return .gemini
        case .grok: return .grok
        }
    }
}
