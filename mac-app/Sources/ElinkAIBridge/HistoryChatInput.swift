import AppKit
import SwiftUI

struct HistoryChatInput: View {
    @Binding var text: String
    let availability: HistoryChatCoordinator.Availability
    let turn: HistoryChatCoordinator.Turn?
    let provider: String
    var models: [HistoryChatModel] = []
    var model: String? = nil
    let theme: PanelTheme
    var chooseModel: (String?) -> Void = { _ in }
    let send: () -> Void
    let stop: () -> Void
    @State private var focused = false

    private var canSend: Bool {
        editable && availability.resumeOnSend != nil && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var editable: Bool { turn?.running != true }

    var body: some View {
        VStack(spacing: 7) {
            if let error = turn?.error {
                Text(error).font(.system(size: 11)).foregroundStyle(theme.statusCritical)
                    .lineLimit(4).textSelection(.enabled).help(error)
                    .accessibilityLabel(tr("回答失败", "Reply failed") + " " + error)
            }
            if turn?.running != true, let reason = availability.text {
                Text(reason).font(.system(size: 11)).foregroundStyle(theme.textSecondary)
            }
            HStack(alignment: .bottom, spacing: 4) {
                ChatPromptEditor(text: $text, focused: $focused, editable: editable, color: theme.textPrimary,
                                 submit: { if canSend { send() } })
                    .accessibilityLabel(tr("继续提问", "Ask a follow-up"))
                    .background(alignment: .topLeading) {
                        if text.isEmpty {
                            Text(tr("继续问 \(provider)", "Ask \(provider)"))
                                .font(.system(size: 13)).foregroundStyle(theme.textTertiary).lineLimit(1)
                                .padding(.leading, ChatPromptEditor.inset.width + 5)
                                .padding(.top, ChatPromptEditor.inset.height)
                                .accessibilityHidden(true)
                        }
                    }
                    .padding(.vertical, 7)
                if !models.isEmpty || model != nil { modelMenu.padding(.vertical, 6) }
                actionButton.padding(6)
            }
            .padding(.leading, 8)
            .background(theme.glassBackground, in: RoundedRectangle(cornerRadius: 20))
            .overlay {
                RoundedRectangle(cornerRadius: 20)
                    .strokeBorder(focused ? theme.controlAccent.opacity(0.55) : theme.glassBorder)
            }
            .shadow(color: .black.opacity(theme.dark ? 0.35 : 0.08), radius: 8, y: 2)
            Text(tr("只问答，不会修改文件", "Answers only. Files won’t be modified."))
                .font(.system(size: 10)).foregroundStyle(theme.textTertiary)
        }
        .frame(maxWidth: 760)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24).padding(.top, 8).padding(.bottom, 10)
    }

    private var modelMenu: some View {
        let name = model.map { id in models.first { $0.id == id }?.name ?? id } ?? tr("默认模型", "Default model")
        return Menu {
            Picker(tr("模型", "Model"), selection: Binding(get: { model }, set: chooseModel)) {
                Text(tr("默认模型", "Default model")).tag(String?.none)
                ForEach(models) { Text($0.name).tag(Optional($0.id)) }
                // 已选模型可能不在最新列表里，仍要能看到当前选择。
                if let model, !models.contains(where: { $0.id == model }) { Text(model).tag(Optional(model)) }
            }
            .pickerStyle(.inline).labelsHidden()
        } label: {
            HStack(spacing: 4) {
                Text(name).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
            .foregroundStyle(theme.textSecondary)
            .frame(maxWidth: 170, alignment: .trailing)
            .frame(height: 30)
            .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .fixedSize()
        .disabled(!editable)
        .help(tr("选择回答用的模型", "Choose the model for replies"))
        .accessibilityLabel(tr("模型", "Model"))
        .accessibilityValue(name)
    }

    @ViewBuilder
    private var actionButton: some View {
        if let turn, turn.running {
            Button(action: stop) { circle("stop.fill", size: 11, active: true) }
                .buttonStyle(WorkspaceButtonStyle())
                .disabled(turn.stopping)
                .help(tr("停止", "Stop"))
                .accessibilityLabel(tr("停止回答", "Stop reply"))
        } else {
            Button(action: send) { circle("arrow.up", size: 14, active: canSend) }
                .buttonStyle(WorkspaceButtonStyle())
                .disabled(!canSend)
                .help(tr("发送", "Send"))
                .accessibilityLabel(tr("发送提问", "Send question"))
        }
    }

    private func circle(_ symbol: String, size: CGFloat, active: Bool) -> some View {
        Image(systemName: symbol).font(.system(size: size, weight: .semibold))
            .foregroundStyle(active ? theme.accentForeground : theme.textSecondary)
            .frame(width: 30, height: 30)
            .background(active ? theme.segmentedTint : theme.progressTrack, in: Circle())
    }
}

struct ChatPromptEditor: NSViewRepresentable {
    static let inset = NSSize(width: 4, height: 6)
    private static let font = NSFont.systemFont(ofSize: 13)

    @Binding var text: String
    @Binding var focused: Bool
    let editable: Bool
    let color: Color
    let submit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let editor = HistoryPromptTextView(frame: scroll.bounds)
        editor.delegate = context.coordinator
        editor.isRichText = false
        editor.drawsBackground = false
        editor.font = Self.font
        editor.textContainerInset = Self.inset
        editor.autoresizingMask = [.width]
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.textContainer?.widthTracksTextView = true
        editor.setAccessibilityLabel(tr("继续提问", "Ask a follow-up"))
        scroll.documentView = editor
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? HistoryPromptTextView else { return }
        context.coordinator.text = $text
        if editor.string != text && !editor.hasMarkedText() { editor.string = text }
        editor.submit = submit
        editor.focusChanged = { focused = $0 }
        editor.isEditable = editable
        editor.textColor = NSColor(color)
        editor.insertionPointColor = NSColor(color)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        return CGSize(width: width, height: Self.height(for: text, width: width))
    }

    // 单行起步，最多六行，再长就在框内滚动。前 2,000 字已足够撑满六行。
    static func height(for text: String, width: CGFloat) -> CGFloat {
        let line = NSLayoutManager().defaultLineHeight(for: font)
        let content = max(1, width - 2 * (inset.width + 5))
        let used = (String(text.prefix(2_000)) + "\u{200B}" as NSString)
            .boundingRect(with: NSSize(width: content, height: .greatestFiniteMagnitude),
                          options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font]).height
        return ceil(min(max(used, line), line * 6) + 2 * inset.height)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }
        func textDidChange(_ notification: Notification) {
            if let editor = notification.object as? NSTextView { text.wrappedValue = editor.string }
        }
    }
}

final class HistoryPromptTextView: NSTextView {
    var submit: (() -> Void)?
    var focusChanged: ((Bool) -> Void)?

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { focusChanged?(true) }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted { focusChanged?(false) }
        return accepted
    }

    static func sends(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, hasMarkedText: Bool) -> Bool {
        [36, 76].contains(keyCode) && !modifiers.contains(.shift) && !hasMarkedText
    }

    override func keyDown(with event: NSEvent) {
        if isEditable && Self.sends(keyCode: event.keyCode, modifiers: event.modifierFlags, hasMarkedText: hasMarkedText()) {
            submit?()
        } else {
            super.keyDown(with: event)
        }
    }
}
