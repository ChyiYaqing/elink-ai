import AppKit
import SwiftUI

struct HistoryChatInput: View {
    @Binding var text: String
    let availability: HistoryChatCoordinator.Availability
    let turn: HistoryChatCoordinator.Turn?
    let theme: PanelTheme
    let send: () -> Void
    let stop: () -> Void

    private var canSend: Bool {
        if case .ready = availability {
            return turn?.running != true && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return false
    }

    private var editable: Bool {
        if case .ready = availability { return turn?.running != true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let error = turn?.error {
                Text(error).font(.system(size: 11)).foregroundStyle(theme.statusCritical)
                    .lineLimit(4).textSelection(.enabled).help(error)
                    .accessibilityLabel(tr("回答失败", "Reply failed") + " " + error)
            }
            if turn?.running != true, let reason = availability.text {
                Text(reason).font(.system(size: 11)).foregroundStyle(theme.textSecondary)
            }
            HStack(alignment: .bottom, spacing: 10) {
                ZStack(alignment: .topLeading) {
                    if text.isEmpty {
                        Text(tr("继续提问…", "Ask a follow-up…"))
                            .font(.system(size: 13)).foregroundStyle(theme.textTertiary)
                            .padding(.horizontal, 8).padding(.vertical, 7)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                    ChatPromptEditor(text: $text, editable: editable, color: theme.textPrimary,
                                     submit: { if canSend { send() } })
                        .frame(height: 53)
                        .accessibilityLabel(tr("继续提问", "Ask a follow-up"))
                }
                .background(theme.selectionFill, in: RoundedRectangle(cornerRadius: 7))
                if let turn, turn.running {
                    Button(action: stop) { Label(tr("停止", "Stop"), systemImage: "stop.fill") }
                        .disabled(turn.stopping)
                        .accessibilityLabel(tr("停止回答", "Stop reply"))
                } else {
                    Button(action: send) { Label(tr("发送", "Send"), systemImage: "arrow.up") }
                        .disabled(!canSend)
                        .accessibilityLabel(tr("发送提问", "Send question"))
                }
            }
            Text(tr("只问答，不会修改文件", "Answers only. Files won’t be modified."))
                .font(.system(size: 10)).foregroundStyle(theme.textSecondary)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }
}

private struct ChatPromptEditor: NSViewRepresentable {
    @Binding var text: String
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
        editor.font = .systemFont(ofSize: 13)
        editor.textContainerInset = NSSize(width: 4, height: 6)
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
        editor.isEditable = editable
        editor.textColor = NSColor(color)
        editor.insertionPointColor = NSColor(color)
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
