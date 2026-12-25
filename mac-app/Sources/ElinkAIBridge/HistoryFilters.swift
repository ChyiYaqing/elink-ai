import AppKit
import SwiftUI

struct HistoryFilterOption: Identifiable {
    let id: String
    let title: String
    var path: String? = nil
    var suffix: String? = nil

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
    let providers: [HistoryProvider]
    let devices: [HistoryFilterOption]
    let projects: [HistoryFilterOption]
    let theme: PanelTheme
    let providerName: (HistoryProvider) -> String
    var close: () -> Void = {}
    @State private var query = ""
    @State private var cursor: String?

    private var matches: [HistoryFilterOption] { projects.filter { $0.matches(query) } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(tr("筛选", "Filters")).font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Button(tr("重置", "Reset")) { filter = .init() }
                        .buttonStyle(.plain).foregroundStyle(theme.statusInfo).disabled(filter.count == 0).focusable(filter.count > 0)
                }
                heading(tr("服务商", "Provider"))
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 74), spacing: 4)], alignment: .leading, spacing: 4) {
                    ForEach(providers, id: \.self) { provider in
                        option(providerName(provider), selected: filter.provider == provider) {
                            filter.provider = filter.provider == provider ? nil : provider
                        }
                    }
                }
                if devices.count > 1 {
                    heading(tr("设备", "Device"))
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 4)], alignment: .leading, spacing: 4) {
                        ForEach(devices) { device in
                            option(device.title, selected: filter.nodeID == device.id) {
                                filter.nodeID = filter.nodeID == device.id ? nil : device.id
                            }.help(device.title)
                        }
                    }
                }
                heading(tr("项目（\(projects.count)）", "Projects (\(projects.count))"))
                HistoryProjectSearch(query: $query, theme: theme, up: { move(.up) }, down: { move(.down) },
                                     submit: { if let id = cursor ?? matches.first?.id { toggleProject(id) } },
                                     close: close)
                    .frame(height: 24)
                    .onChange(of: query) { _ in cursor = nil }
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(matches) { project in
                                Button { toggleProject(project.id) } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: "checkmark").opacity(filter.project == project.id ? 1 : 0)
                                            .foregroundStyle(theme.statusInfo)
                                            .accessibilityHidden(true)
                                        Text(project.title).lineLimit(1).layoutPriority(1)
                                        Spacer(minLength: 2)
                                        if let suffix = project.suffix {
                                            Text(suffix).lineLimit(1).truncationMode(.middle)
                                                .foregroundStyle(theme.textSecondary)
                                        }
                                    }
                                    .padding(.horizontal, 5)
                                    .frame(height: 26)
                                    .rowHighlight(theme, selected: cursor == project.id || filter.project == project.id)
                                }
                                .buttonStyle(WorkspaceButtonStyle())
                                .focusable()
                                .accessibilityAddTraits(filter.project == project.id ? .isSelected : [])
                                .help(project.path ?? "")
                                .id(project.id)
                            }
                        }
                    }
                    .frame(height: min(180, CGFloat(matches.count * 28)))
                    .onChange(of: cursor) { if let id = $0 { proxy.scrollTo(id) } }
                }
            }
            .padding(12)
        }
        .frame(width: 268)
        .frame(maxHeight: 380)
        .fixedSize(horizontal: false, vertical: true)
        .font(.system(size: 11))
        .foregroundStyle(theme.textPrimary)
        .background(theme.sidebarBackground)
        .onExitCommand(perform: close)
        .onMoveCommand(perform: move)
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

    private func option(_ label: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label).fontWeight(.medium).lineLimit(1)
                .foregroundStyle(selected ? theme.statusInfo : theme.textPrimary)
                .frame(maxWidth: .infinity).frame(height: 22)
                .rowHighlight(theme, selected: selected, radius: 6)
        }
        .buttonStyle(WorkspaceButtonStyle())
        .focusable()
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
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

private struct HistoryProjectSearch: NSViewRepresentable {
    @Binding var query: String
    let theme: PanelTheme
    let up: () -> Void
    let down: () -> Void
    let submit: () -> Void
    let close: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSSearchField {
        let field = FocusedSearchField()
        field.delegate = context.coordinator
        field.font = .systemFont(ofSize: 11)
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
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            DispatchQueue.main.async { [weak self, weak window] in
                if let self, self.window === window { window?.makeFirstResponder(self) }
            }
        }
    }
}
