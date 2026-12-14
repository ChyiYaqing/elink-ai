import SwiftUI

struct CloudAccountView: View {
    @ObservedObject var cloud: CloudAccount
    let nodes: [ClusterNodeRecord]
    let theme: PanelTheme

    @State var registering = false
    @State private var email = ""
    @State private var password = ""
    @State private var confirmation = ""
    @State private var code = ""
    @State private var codeSent = false
    @State private var pending: Confirmation?
    @FocusState private var focus: Field?

    private enum Field { case email, code, password, confirmation }
    private enum Confirmation: Identifiable {
        case logout, remove(CloudDevice)

        var id: String {
            switch self {
            case .logout: return "logout"
            case .remove(let device): return device.id
            }
        }
    }

    static func timestamp(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened,
                                        locale: Locale(identifier: tr("zh_CN", "en_US"))))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if cloud.signedIn {
                account
            } else {
                form
            }
            if cloud.busy {
                ProgressView().controlSize(.small)
                    .accessibilityLabel(tr("处理中", "Working"))
                    .frame(maxWidth: .infinity)
            } else if let error = cloud.errorMessage {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.statusCritical)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .disabled(cloud.busy)
        .onAppear {
            if email.isEmpty { email = cloud.email ?? "" }
        }
        .onChange(of: cloud.signedIn) { _ in
            pending = nil
            registering = false
            email = cloud.email ?? ""
            codeSent = false
            clearSecrets()
        }
        .onDisappear(perform: clearSecrets)
        .alert(item: $pending, content: confirmationAlert)
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 9) {
            Picker(tr("账户操作", "Account action"), selection: $registering) {
                Text(tr("登录", "Sign In")).tag(false)
                Text(tr("注册", "Register")).tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .tint(theme.controlAccent)
            .onChange(of: registering) { _ in
                codeSent = false
                clearSecrets()
                focus = .email
            }
            TextField(registering ? tr("Gmail 地址", "Gmail address") : tr("邮箱地址", "Email address"), text: $email)
                .focused($focus, equals: .email)
                .onChange(of: email) { _ in
                    codeSent = false
                    code = ""
                }
                .onSubmit { focus = registering ? .code : .password }
            if registering {
                HStack(spacing: 8) {
                    SecureField(tr("6 位邮件验证码", "6-digit email code"), text: $code)
                        .focused($focus, equals: .code)
                        .onSubmit { focus = .password }
                    PillButton(title: codeSent ? tr("重新发送", "Resend") : tr("发送验证码", "Send Code"),
                               icon: "envelope", theme: theme) {
                        Task {
                            if await cloud.sendCode(email: email) {
                                codeSent = true
                                code = ""
                                focus = .code
                            }
                        }
                    }
                    .disabled(email.isEmpty)
                }
                if codeSent {
                    Text(tr("请查收 Gmail，验证码 15 分钟内有效。", "Check Gmail. The code expires in 15 minutes."))
                        .foregroundStyle(theme.textSecondary)
                }
            }
            SecureField(registering ? tr("新密码，至少 12 个字符", "New password, at least 12 characters")
                                    : tr("Elink 密码", "Elink password"), text: $password)
                .focused($focus, equals: .password)
                .onSubmit {
                    if registering { focus = .confirmation } else { submit() }
                }
            if registering {
                SecureField(tr("确认新密码", "Confirm password"), text: $confirmation)
                    .focused($focus, equals: .confirmation)
                    .onSubmit(submit)
                if !confirmation.isEmpty && confirmation != password {
                    Text(tr("两次输入的密码不一致", "Passwords do not match."))
                        .foregroundStyle(theme.statusWarning)
                }
            }
            if let previous = cloud.email, let next = AccountCrypto.normalizedEmail(email), previous != next {
                Label(tr("换账号会清除其他设备的缓存，保留本机用量。", "Switching accounts clears other devices’ cached usage and keeps this Mac’s history."),
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(theme.statusWarning)
            } else {
                Label(registering
                      ? tr("仅限 @gmail.com 注册，请为 Elink 设置独立密码。", "Use an @gmail.com address and a unique Elink password.")
                      : tr("用量记录在本机加密后同步。", "Usage records are encrypted on this Mac before syncing."),
                      systemImage: "lock.fill")
                    .foregroundStyle(theme.textSecondary)
            }
            Button(action: submit) {
                Label(registering ? tr("注册并同步", "Register and Sync") : tr("登录并同步", "Sign In and Sync"),
                      systemImage: "arrow.right.circle.fill")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(theme.controlAccent)
            .controlSize(.large)
            .disabled(!canSubmit)
        }
        .textFieldStyle(.roundedBorder)
        .font(.system(size: 11, weight: .medium))
    }

    private var canSubmit: Bool {
        !cloud.busy && !email.isEmpty && !password.isEmpty
            && (!registering || (!code.isEmpty && !confirmation.isEmpty && password == confirmation))
    }

    private func submit() {
        guard canSubmit else { return }
        focus = nil
        Task {
            if await cloud.authenticate(email: email, password: password, code: registering ? code : nil) {
                clearSecrets()
            }
        }
    }

    private func clearSecrets() {
        password = ""
        confirmation = ""
        code = ""
    }

    private var account: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label(cloud.email ?? "", systemImage: "lock.icloud.fill")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(theme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 6)
                PillButton(title: cloud.syncing ? tr("同步中", "Syncing") : tr("立即同步", "Sync Now"),
                           icon: "arrow.triangle.2.circlepath", theme: theme) {
                    Task { await cloud.syncNow() }
                }
                .disabled(cloud.syncing)
            }
            Divider()
            HStack {
                Text(tr("已登录设备", "Signed-in devices"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.textSecondary)
                Spacer()
                Button {
                    Task { await cloud.refreshDevices() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(theme.textSecondary)
                .help(tr("刷新设备列表", "Refresh devices"))
                .accessibilityLabel(tr("刷新设备列表", "Refresh devices"))
            }
            if cloud.devices.isEmpty {
                Text(cloud.busy ? tr("正在获取设备…", "Loading devices…") : tr("请刷新设备列表", "Refresh to load devices."))
                    .font(.system(size: 11))
                    .foregroundStyle(theme.textSecondary)
            }
            ForEach(cloud.devices) { device in
                deviceRow(device)
            }
            Divider()
            Button(tr("退出登录", "Sign Out")) { pending = .logout }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(theme.statusCritical)
        }
    }

    private func deviceRow(_ device: CloudDevice) -> some View {
        let local = cloud.deviceID == device.id
        let last = local ? cloud.lastSync : nodes.first { $0.nodeID == device.id }?.lastSyncAt
        let time = Self.timestamp(last ?? device.lastSeenAt)
        return HStack(spacing: 8) {
            Image(systemName: local ? "laptopcomputer" : "desktopcomputer")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(theme.statusInfo)
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: 7).fill(theme.statusInfo.opacity(0.12)))
            VStack(alignment: .leading, spacing: 2) {
                Text(device.name)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(theme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(last == nil ? tr("最近活动 \(time)", "Last seen \(time)") : tr("同步于 \(time)", "Synced \(time)"))
                    .font(.system(size: 10))
                    .foregroundStyle(theme.textSecondary)
            }
            Spacer()
            if local {
                StateBadge(text: tr("本机", "This Mac"), color: theme.statusHealthy)
            } else {
                Button(tr("移除", "Remove")) { pending = .remove(device) }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
                    .foregroundStyle(theme.statusCritical)
                    .accessibilityLabel(tr("移除 \(device.name)", "Remove \(device.name)"))
            }
        }
    }

    private func confirmationAlert(_ action: Confirmation) -> Alert {
        let cancel = Alert.Button.cancel(Text(tr("取消", "Cancel")))
        switch action {
        case .logout:
            return Alert(title: Text(tr("退出 Elink 账号？", "Sign out of Elink?")),
                         message: Text(tr("本机将停止同步，保留本地用量历史。", "Sync will stop on this Mac. Local usage history will remain.")),
                         primaryButton: .destructive(Text(tr("退出登录", "Sign Out"))) {
                             Task { await cloud.logout() }
                         }, secondaryButton: cancel)
        case .remove(let device):
            return Alert(title: Text(tr("移除“\(device.name)”？", "Remove “\(device.name)”?")),
                         message: Text(tr("该设备需要重新登录才能继续同步，已下载的数据会保留。", "The device must sign in again to sync. Data already downloaded will remain.")),
                         primaryButton: .destructive(Text(tr("移除设备", "Remove Device"))) {
                             Task { await cloud.removeDevice(id: device.id) }
                         }, secondaryButton: cancel)
        }
    }
}
