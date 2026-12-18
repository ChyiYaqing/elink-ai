import SwiftUI

struct AsyncStatusBanner: View {
    @ObservedObject var operations: AsyncOperationStore
    let scope: AsyncOperationScope
    let theme: PanelTheme
    var compact = false

    var isRetryDisabled: Bool {
        (scope == .deviceAction || scope == .deviceAutoPair) && operations.isDeviceBusy
    }

    var body: some View {
        let phase = operations.phase(for: scope)
        Group {
            if phase != .idle {
                HStack(spacing: compact ? 6 : 10) {
                    switch phase {
                    case .idle:
                        EmptyView()
                    case let .running(message, progress, cancellable):
                        if let progress {
                            let value = min(1, max(0, progress))
                            ProgressView(value: value).frame(width: compact ? 42 : 72)
                            Text("\(Int((value * 100).rounded()))%").monospacedDigit()
                        } else {
                            ProgressView().controlSize(.small)
                        }
                        label(message)
                        if cancellable {
                            Button(tr("取消", "Cancel")) { operations.cancel(scope) }
                        }
                    case let .succeeded(message):
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(theme.statusHealthy)
                        label(message)
                        dismiss
                    case let .failed(message, retryable):
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(theme.statusWarning)
                        label(message).foregroundStyle(theme.statusWarning)
                        if retryable {
                            Button(tr("重试", "Retry")) { operations.retry(scope) }
                                .disabled(isRetryDisabled)
                        }
                        dismiss
                    }
                }
                .font(.system(size: compact ? 11 : 13))
                .monospacedDigit()
                .controlSize(.small)
                .foregroundStyle(theme.textPrimary)
                .padding(.vertical, compact ? 5 : 7)
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.2), value: phase == .idle)
    }

    private func label(_ message: String) -> some View {
        Text(message).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading).help(message)
    }

    private var dismiss: some View {
        Button { operations.dismiss(scope) } label: { Image(systemName: "xmark") }
            .buttonStyle(.plain)
            .accessibilityLabel(tr("关闭", "Dismiss"))
    }
}
