import AppKit
import SwiftUI

struct HistoryFilterOption: Identifiable {
    let id: String
    let title: String
    var path: String? = nil
    var suffix: String? = nil
    var symbol: String? = nil

    static func recentProjectPaths(_ sessions: [HistorySession]) -> [String] {
        var seen = Set<String>()
        return sessions.sorted { $0.updatedAt > $1.updatedAt }.compactMap(\.projectDirectory)
            .filter { seen.insert($0).inserted }
    }

    static func projects(_ paths: [String]) -> [Self] {
        let urls = paths.map { URL(fileURLWithPath: $0) }
        let groups = Dictionary(grouping: urls, by: \.lastPathComponent)
        return zip(paths, urls).map { path, url in
            let title = url.lastPathComponent
            let parents = (groups[title] ?? []).filter { $0 != url }.map { Array($0.deletingLastPathComponent().pathComponents.dropFirst()) }
            let parent = Array(url.deletingLastPathComponent().pathComponents.dropFirst())
            var suffix: String?
            if !parents.isEmpty {
                let length = (1...max(1, parent.count)).first { count in
                    let tail = parent.suffix(count)
                    return !parents.contains { $0.suffix(count) == tail }
                } ?? parent.count
                suffix = (length < parent.count ? "…/" : "/") + parent.suffix(length).joined(separator: "/")
            }
            return Self(id: path, title: title, path: path, suffix: suffix)
        }
    }

    func matches(_ query: String) -> Bool {
        query.isEmpty || title.localizedCaseInsensitiveContains(query)
            || path?.localizedCaseInsensitiveContains(query) == true
    }
}

struct HistoryFilterPanel: View {
    @Binding var filter: HistoryWorkspaceModel.Filter
    let sessions: [HistorySession]
    let providers: [HistoryProvider]
    let devices: [HistoryFilterOption]
    let projects: [HistoryFilterOption]
    let theme: PanelTheme
    let providerName: (HistoryProvider) -> String
    var close: () -> Void = {}
    @State private var query = ""
    @State private var cursor: String?
    @State private var searchFocused = false

    private var projectCounts: [String: Int] { filter.counts(sessions, for: \.project) { $0.projectDirectory } }

    /// 其他筛选条件下没有对话的项目不列出，已选中的除外。
    private var matches: [HistoryFilterOption] {
        let counts = projectCounts
        return projects.filter { $0.matches(query) && (counts[$0.id] != nil || $0.id == filter.project) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(tr("筛选", "Filters")).font(.system(size: 13, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if filter.count > 0 {
                    Button(tr("全部清除", "Clear all")) { filter = .init() }
                        .buttonStyle(WorkspaceButtonStyle()).foregroundStyle(theme.statusInfo).focusable()
                }
            }
            .frame(height: 16)
            providerSection
            if devices.count > 1 { deviceSection }
            projectSection
        }
        .padding(14)
        .frame(width: 300)
        .fixedSize(horizontal: false, vertical: true)
        .font(.system(size: 12))
        .foregroundStyle(theme.textPrimary)
        .background(theme.sidebarBackground)
        .onExitCommand(perform: close)
        .onMoveCommand(perform: move)
    }

    private var providerSection: some View {
        let counts = filter.counts(sessions, for: \.provider) { $0.key.provider }
        return VStack(alignment: .leading, spacing: 6) {
            heading(tr("服务商", "Provider"))
            HistoryChipLayout {
                ForEach(providers, id: \.self) { provider in
                    chip(providerName(provider), count: counts[provider] ?? 0, selected: filter.provider == provider) {
                        filter.provider = filter.provider == provider ? nil : provider
                    }
                }
            }
        }
    }

    private var deviceSection: some View {
        let counts = filter.counts(sessions, for: \.nodeID) { $0.key.nodeID }
        return VStack(alignment: .leading, spacing: 4) {
            heading(tr("设备", "Device"))
            VStack(spacing: 2) {
                ForEach(devices) { device in
                    row(device, count: counts[device.id] ?? 0, selected: filter.nodeID == device.id) {
                        filter.nodeID = filter.nodeID == device.id ? nil : device.id
                    }
                }
            }
            .padding(.horizontal, -6)
        }
    }

    private var projectSection: some View {
        let counts = projectCounts
        let matches = matches
        return VStack(alignment: .leading, spacing: 6) {
            heading(tr("项目", "Project"))
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").accessibilityHidden(true)
                HistoryProjectSearch(query: $query, theme: theme, up: { move(.up) }, down: { move(.down) },
                                     submit: {
                                         // 其他筛选条件变化后，光标所在的项目可能已不在列表里。
                                         if let project = matches.first(where: { $0.id == cursor }) ?? matches.first {
                                             toggleProject(project.id)
                                         }
                                     },
                                     close: close, focusChanged: { searchFocused = $0 })
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(WorkspaceButtonStyle())
                        .accessibilityLabel(tr("清空搜索", "Clear search"))
                }
            }
            .foregroundStyle(theme.textSecondary)
            .padding(.horizontal, 7).frame(height: 28)
            .background(theme.selectionFill, in: RoundedRectangle(cornerRadius: 7))
            .overlay {
                if searchFocused { RoundedRectangle(cornerRadius: 7).strokeBorder(theme.statusInfo) }
            }
            .onChange(of: query) { _ in cursor = nil }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(matches) { project in
                            row(project, count: counts[project.id] ?? 0, selected: filter.project == project.id) {
                                toggleProject(project.id)
                            }
                            .id(project.id)
                        }
                    }
                }
                .onChange(of: cursor) { if let id = $0 { proxy.scrollTo(id) } }
            }
            // 高度只随项目总数变化，输入时弹窗不会跳动。
            .frame(height: min(196, CGFloat(max(projects.count, 1) * 30)))
            .overlay {
                if matches.isEmpty {
                    Text(tr("没有匹配的项目", "No matching projects")).foregroundStyle(theme.textSecondary)
                }
            }
            .padding(.horizontal, -6)
        }
    }

    private func move(_ direction: MoveCommandDirection) {
        let options = matches
        guard direction == .up || direction == .down, !options.isEmpty else { return }
        let index = options.firstIndex { $0.id == cursor }
        let next = direction == .down ? min((index ?? -1) + 1, options.count - 1) : max((index ?? options.count) - 1, 0)
        cursor = options[next].id
    }

    private func toggleProject(_ id: String) {
        cursor = id
        filter.project = filter.project == id ? nil : id
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(theme.textSecondary)
            .accessibilityAddTraits(.isHeader)
    }

    private func chip(_ label: String, count: Int, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(label).fontWeight(.medium)
                Text("\(count)").font(.system(size: 10)).monospacedDigit()
                    .foregroundStyle(selected ? theme.statusInfo : theme.textSecondary)
            }
            .fixedSize()
            .foregroundStyle(selected ? theme.statusInfo : theme.textPrimary)
            .padding(.horizontal, 8).frame(height: 22)
            .rowHighlight(theme, selected: selected, radius: 6)
            .overlay(RoundedRectangle(cornerRadius: 6)
                .strokeBorder(selected ? theme.statusInfo : theme.textSecondary.opacity(0.3)))
            .opacity(count > 0 || selected ? 1 : 0.5)
        }
        .buttonStyle(WorkspaceButtonStyle())
        .focusable()
        .accessibilityLabel(label)
        .accessibilityValue(countLabel(count))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func row(_ option: HistoryFilterOption, count: Int, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let symbol = option.symbol {
                    Image(systemName: symbol).font(.system(size: 11)).frame(width: 16)
                        .foregroundStyle(selected ? theme.statusInfo : theme.textSecondary)
                }
                Text(option.title).lineLimit(1).layoutPriority(1)
                    .foregroundStyle(selected ? theme.statusInfo : theme.textPrimary)
                if let suffix = option.suffix {
                    Text(suffix).font(.system(size: 10)).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(theme.textSecondary)
                }
                Spacer(minLength: 4)
                if selected {
                    Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(theme.statusInfo)
                }
                Text("\(count)").font(.system(size: 11)).monospacedDigit().fixedSize()
                    .foregroundStyle(theme.textSecondary)
            }
            .padding(.horizontal, 6).frame(height: 28)
            .rowHighlight(theme, selected: selected)
            .overlay {
                if cursor == option.id { RoundedRectangle(cornerRadius: 7).strokeBorder(theme.statusInfo.opacity(0.6)) }
            }
            .opacity(count > 0 || selected ? 1 : 0.5)
        }
        .buttonStyle(WorkspaceButtonStyle())
        .focusable()
        .help(option.path ?? option.title)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([option.title, option.suffix].compactMap { $0 }.joined(separator: ", "))
        .accessibilityValue(countLabel(count))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, action)
    }

    private func countLabel(_ count: Int) -> String { tr("\(count) 个对话", "\(count) conversations") }
}


struct HistoryChipLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 226
        let frames = frames(for: subviews, width: width)
        return CGSize(width: width, height: frames.last?.maxY ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, frames(for: subviews, width: bounds.width)) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.midY),
                       anchor: .leading, proposal: ProposedViewSize(frame.size))
        }
    }

    private func frames(for subviews: Subviews, width: CGFloat) -> [CGRect] {
        var x: CGFloat = 0
        var y: CGFloat = 0
        return subviews.map { view in
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { x = 0; y += 26 }
            defer { x += size.width + 4 }
            return CGRect(x: x, y: y, width: size.width, height: 22)
        }
    }
}

struct HistoryProjectSearch: NSViewRepresentable {
    @Binding var query: String
    let theme: PanelTheme
    let up: () -> Void
    let down: () -> Void
    let submit: () -> Void
    let close: () -> Void
    let focusChanged: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSSearchField {
        let field = FocusedSearchField()
        field.focused = { [weak coordinator = context.coordinator, weak field] in coordinator?.reportFocus(of: field) }
        field.delegate = context.coordinator
        field.font = .systemFont(ofSize: 12)
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        // 去掉边框后，系统不再给自带的放大镜和清除按钮留位置，文字会压在上面。这两个图标由外层绘制。
        (field.cell as? NSSearchFieldCell)?.searchButtonCell = nil
        (field.cell as? NSSearchFieldCell)?.cancelButtonCell = nil
        field.placeholderString = tr("筛选项目…", "Find a project…")
        field.setAccessibilityLabel(field.placeholderString)
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != query { field.stringValue = query }
        field.textColor = NSColor(theme.textPrimary)
    }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: HistoryProjectSearch

        init(_ parent: HistoryProjectSearch) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { parent.query = field.stringValue }
        }

        func controlTextDidEndEditing(_ notification: Notification) { reportFocus(of: notification.object as? NSControl) }

        /// 点回搜索框时会先后收到得到焦点和结束编辑，等事件处理完再看最终状态。
        func reportFocus(of field: NSControl?) {
            DispatchQueue.main.async { [weak self, weak field] in self?.parent.focusChanged(field?.currentEditor() != nil) }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch selector {
            case #selector(NSResponder.moveUp(_:)): parent.up()
            case #selector(NSResponder.moveDown(_:)): parent.down()
            case #selector(NSResponder.insertNewline(_:)): parent.submit()
            case #selector(NSResponder.cancelOperation(_:)): parent.close()
            default: return false
            }
            return true
        }
    }

    private final class FocusedSearchField: NSSearchField {
        var focused: () -> Void = {}

        override func becomeFirstResponder() -> Bool {
            let accepted = super.becomeFirstResponder()
            if accepted { focused() }
            return accepted
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            DispatchQueue.main.async { [weak self, weak window] in
                if let self, self.window === window { window?.makeFirstResponder(self) }
            }
        }
    }
}
