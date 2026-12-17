import SwiftUI

struct ScreenWorkspaceView: View {
    @ObservedObject var model: PanelModel
    @ObservedObject var operations: AsyncOperationStore
    let theme: PanelTheme

    func setMode(_ mode: String) {
        model.onSetMode?(mode)
    }

    var body: some View {
        if model.deviceConnectionEnabled {
            HStack(alignment: .top, spacing: 12) {
                ScreenPreview(image: model.previewImage, theme: theme)
                    .padding(16)
                    .glassCard(theme)
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        controls
                        AsyncStatusBanner(operations: operations, scope: .deviceAction, theme: theme)
                        AsyncStatusBanner(operations: operations, scope: .deviceAutoPair, theme: theme)
                        Divider()
                        StateBadge(text: model.deviceBadge,
                                   color: model.deviceHealthy ? theme.statusHealthy : theme.statusWarning)
                        Text(model.deviceSummary).foregroundStyle(theme.textSecondary)
                        Text(SettingsView.bridgeBaseURL(from: model.bridgeAddress))
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                        settingsButton
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .glassCard(theme)
                }
                .frame(width: 300)
            }
        } else {
            VStack(spacing: 14) {
                Image(systemName: "display").font(.largeTitle).foregroundStyle(theme.textTertiary)
                Text(tr("屏幕连接已关闭", "Screen connection is off")).font(.headline)
                Text(tr("在设置中启用设备连接，即可预览和刷新电子纸屏幕。",
                        "Enable device connection in Settings to preview and refresh the E-Paper screen."))
                    .foregroundStyle(theme.textSecondary)
                settingsButton
            }
            .padding(32)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .glassCard(theme)
        }
    }

    private var settingsButton: some View {
        PillButton(title: model.deviceConnectionEnabled ? tr("屏幕设置…", "Screen Settings…")
                   : tr("前往设置", "Open Settings"), icon: "gearshape", theme: theme) {
            model.onOpenSettings?(.device)
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(tr("显示模式", "Display Mode")).font(.headline)
            Picker(tr("显示模式", "Display Mode"), selection: Binding(get: { model.mode }, set: setMode)) {
                Text(tr("总览", "Overview")).tag("dashboard")
                Text("Claude").tag("claude")
                Text("Codex").tag("codex")
                Text("Gemini").tag("gemini")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            if model.showsMonitor {
                Text(tr("当前显示设备监控页，有 AI 活动时自动切回用量面板。",
                        "The device monitor will switch back to usage when AI activity resumes."))
                    .font(.caption).foregroundStyle(theme.textSecondary)
            }
            HStack {
                PillButton(title: tr("智能刷新", "Smart Refresh"), icon: "wand.and.stars", theme: theme) {
                    model.onDeviceRefresh?("smart")
                }
                PillButton(title: tr("完整刷新", "Full Refresh"), icon: "arrow.triangle.2.circlepath", theme: theme) {
                    model.onDeviceRefresh?("full")
                }
            }
        }
        .disabled(operations.isDeviceBusy)
    }
}

struct ScreenPreview: View {
    let image: NSImage?
    let theme: PanelTheme

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8).fill(theme.progressTrack)
            if let image {
                Image(nsImage: image)
                    .resizable().interpolation(.none).scaledToFit()
                    .accessibilityLabel(tr("电子纸预览", "E-Paper preview"))
            } else {
                Label(tr("等待设备画面…", "Waiting for device screen…"), systemImage: "display")
                    .font(.callout).foregroundStyle(theme.textSecondary)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(theme.glassBorder))
    }
}
