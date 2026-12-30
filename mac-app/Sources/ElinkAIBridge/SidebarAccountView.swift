import SwiftUI

/// 主窗口左下角的账户：头像、邮箱和同步状态，点开是账户菜单，设置也从这里进。
struct SidebarAccountView: View {
    @ObservedObject var cloud: CloudAccount
    let theme: PanelTheme
    /// 正在看设置页。侧栏里没有单独的“设置”，由这一行表示选中。
    var selected = false
    let onLogin: () -> Void
    let onOpenSettings: (SettingsSection?) -> Void
    let onCheckUpdates: () -> Void

    @State private var menuOpen = false
    @State private var confirmingLogout = false

    var body: some View {
        Button { menuOpen.toggle() } label: {
            HStack(spacing: 8) {
                AccountAvatar(email: cloud.shownEmail, size: 28, theme: theme)
                VStack(alignment: .leading, spacing: 2) {
                    Text(cloud.accountTitle)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(theme.textPrimary)
                    AccountStatusLine(cloud: cloud, theme: theme)
                }
                .lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(theme.textTertiary)
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .rowHighlight(theme, selected: menuOpen || selected, fill: theme.navigationFill)
        }
        .buttonStyle(WorkspaceButtonStyle())
        .help(tr("账户与设置", "Account and settings"))
        .accessibilityLabel(cloud.accountTitle)
        .accessibilityValue(AccountStatusLine.text(cloud))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .popover(isPresented: $menuOpen, arrowEdge: .top) {
            AccountMenu(cloud: cloud, theme: theme,
                        onLogin: { menuOpen = false; onLogin() },
                        onOpenSettings: { menuOpen = false; onOpenSettings($0) },
                        onCheckUpdates: { menuOpen = false; onCheckUpdates() },
                        onLogout: {
                            menuOpen = false
                            // 弹出菜单收起后再确认，否则确认框可能跟着一起消失
                            DispatchQueue.main.async { confirmingLogout = true }
                        })
        }
        .alert(isPresented: $confirmingLogout) { CloudAccountView.logoutAlert(cloud) }
    }
}

private extension CloudAccount {
    /// 主动退出后不再显示原来的邮箱，过期的仍显示，方便认出要重新登录哪个。
    var shownEmail: String? { signedIn || needsLogin ? email : nil }
    var accountTitle: String { shownEmail ?? tr("未登录", "Not signed in") }
}

struct AccountMenu: View {
    @ObservedObject var cloud: CloudAccount
    let theme: PanelTheme
    let onLogin: () -> Void
    let onOpenSettings: (SettingsSection?) -> Void
    let onCheckUpdates: () -> Void
    let onLogout: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                AccountAvatar(email: cloud.shownEmail, size: 36, theme: theme)
                VStack(alignment: .leading, spacing: 3) {
                    Text(cloud.accountTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.textPrimary)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    AccountStatusLine(cloud: cloud, theme: theme)
                    if let last = cloud.lastSync {
                        let time = CloudAccountView.timestamp(last)
                        Text(tr("上次同步 \(time)", "Last sync \(time)"))
                            .font(.system(size: 11)).foregroundStyle(theme.textSecondary)
                    }
                }
                .lineLimit(1)
            }
            .padding(.horizontal, 8).padding(.top, 4)
            if let error = cloud.errorMessage {
                Text(error)
                    .font(.system(size: 11)).foregroundStyle(theme.statusWarning)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 8)
            }
            if cloud.signedIn {
                PanelDivider(theme: theme)
                account
            } else {
                Button(action: onLogin) {
                    Text(cloud.needsLogin ? tr("重新登录", "Sign In Again") : tr("登录或注册", "Sign In or Register"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 32)
                        .background(theme.segmentedTint, in: Capsule())
                }
                .buttonStyle(WorkspaceButtonStyle())
                .padding(.horizontal, 8)
            }
            PanelDivider(theme: theme)
            VStack(spacing: 2) {
                row(tr("设置", "Settings"), "gearshape", detail: "⌘,") { onOpenSettings(nil) }
                row(tr("检查更新", "Check for Updates"), "arrow.down.circle", detail: "v\(AppInfo.version)",
                    action: onCheckUpdates)
            }
            if cloud.signedIn {
                PanelDivider(theme: theme)
                row(tr("退出登录", "Sign Out"), "rectangle.portrait.and.arrow.right", color: theme.statusCritical,
                    action: onLogout)
                    .disabled(cloud.busy)
            }
        }
        .padding(8)
        .frame(width: 260)
        .background(theme.sidebarBackground)
    }

    private var account: some View {
        VStack(spacing: 2) {
            row(tr("立即同步", "Sync Now"), "arrow.triangle.2.circlepath") { Task { await cloud.syncNow() } }
                .disabled(cloud.syncing)
            row(tr("账号与设备", "Account & Devices"), "laptopcomputer.and.iphone",
                detail: cloud.devices.isEmpty ? nil : tr("\(cloud.devices.count) 台", "\(cloud.devices.count)"),
                action: { onOpenSettings(.accounts) })
        }
    }

    private func row(_ title: String, _ icon: String, detail: String? = nil, color: Color? = nil,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon).frame(width: 18).foregroundStyle(color ?? theme.textSecondary)
                Text(title).foregroundStyle(color ?? theme.textPrimary)
                Spacer(minLength: 0)
                if let detail { Text(detail).font(.system(size: 11)).foregroundStyle(theme.textSecondary) }
            }
            .font(.system(size: 13, weight: .medium))
            .padding(.horizontal, 8)
            .frame(height: 30)
            .rowHighlight(theme)
        }
        .buttonStyle(WorkspaceButtonStyle())
    }
}

struct AccountStatusLine: View {
    @ObservedObject var cloud: CloudAccount
    let theme: PanelTheme

    static func text(_ cloud: CloudAccount) -> String {
        if cloud.needsLogin { return tr("登录已过期", "Sign-in expired") }
        guard cloud.signedIn else { return tr("登录后可多设备同步", "Sign in to sync") }
        if cloud.syncing { return tr("正在同步…", "Syncing…") }
        guard cloud.errorMessage != nil else { return tr("已连接云端", "Cloud connected") }
        return cloud.lastErrorWasSync ? tr("同步失败", "Sync failed") : tr("操作失败", "Action failed")
    }

    var body: some View {
        HStack(spacing: 5) {
            if cloud.signedIn || cloud.needsLogin {
                Circle()
                    .fill(cloud.needsLogin || cloud.errorMessage != nil ? theme.statusWarning : theme.statusHealthy)
                    .frame(width: 6, height: 6)
            }
            Text(Self.text(cloud)).font(.system(size: 11)).foregroundStyle(theme.textSecondary)
        }
    }
}

/// 没有头像可取，用邮箱首字母代替。
struct AccountAvatar: View {
    let email: String?
    let size: CGFloat
    let theme: PanelTheme

    var body: some View {
        Group {
            if let letter = email?.first {
                Text(String(letter).uppercased()).font(.system(size: size * 0.45, weight: .semibold))
            } else {
                Image(systemName: "person.fill").font(.system(size: size * 0.42))
            }
        }
        .foregroundStyle(email == nil ? theme.textSecondary : .white)
        .frame(width: size, height: size)
        .background(email == nil ? theme.controlHoverFill : theme.segmentedTint, in: Circle())
        .accessibilityHidden(true)
    }
}
