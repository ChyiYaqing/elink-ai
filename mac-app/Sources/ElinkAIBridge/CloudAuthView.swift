import SwiftUI

struct CloudAuthView: View {
    static let size = NSSize(width: 764, height: 552)
    static let artwork: NSImage? = {
        let bundled = Bundle.main.url(forResource: "cloud-sync", withExtension: "svg")
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Resources/cloud-sync.svg").standardizedFileURL
        return NSImage(contentsOf: bundled ?? source)
    }()

    @ObservedObject var cloud: CloudAccount
    @State var registering = false
    let close: () -> Void

    @Environment(\.colorScheme) private var scheme
    @AppStorage(AppTheme.Appearance.defaultsKey) private var appearance = AppTheme.Appearance.auto
    @State private var email = ""
    @State private var password = ""
    @State private var confirmation = ""
    @State private var code = ""
    @State private var codeSent = false
    @State private var resendSeconds = 0
    @State private var showError = false
    @State private var submitted = false
    @FocusState private var focus: Field?

    private enum Field { case email, code, password, confirmation }
    private var effectiveScheme: ColorScheme { appearance.scheme ?? scheme }
    private var blue: Color { Color(red: 0.02, green: 0.34, blue: 0.89) }
    private var link: Color { effectiveScheme == .dark ? Color(red: 0.45, green: 0.72, blue: 1) : blue }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    if let logo = AppLogo.image {
                        Image(nsImage: logo).resizable().frame(width: 32, height: 32)
                            .clipShape(RoundedRectangle(cornerRadius: 7))
                            .accessibilityHidden(true)
                    }
                    Text("Elink AI").font(.system(size: 19, weight: .bold))
                }
                Spacer(minLength: 12)
                if cloud.signedIn {
                    Text(tr("已开启同步", "Sync is on")).font(.system(size: 28, weight: .bold))
                    Text(tr("你可以在「设置 → 账号与同步」中管理设备。",
                            "Manage devices in Settings → Accounts & Sync."))
                        .foregroundStyle(.primary.opacity(0.68)).padding(.top, 10).padding(.bottom, 24)
                    primaryButton(tr("完成", "Done"), action: close)
                } else {
                    form.disabled(cloud.busy)
                }
                Spacer(minLength: 12)
            }
            .padding(.horizontal, 44)
            .padding(.top, 42)
            .padding(.bottom, 20)
            .frame(width: 404)
            .frame(maxHeight: .infinity, alignment: .leading)
            .background(effectiveScheme == .dark ? Color(white: 0.115) : .white)
            ZStack {
                Color(red: 0.86, green: 0.91, blue: 1)
                if let art = Self.artwork {
                    Image(nsImage: art).resizable().scaledToFit().accessibilityHidden(true)
                }
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .environment(\.colorScheme, effectiveScheme)
        .ignoresSafeArea()
        .onAppear {
            if email.isEmpty { email = cloud.email ?? "" }
            focus = email.isEmpty ? .email : .password
        }
        .onChange(of: cloud.signedIn) { _ in
            registering = false
            clearSecrets()
        }
        .onDisappear(perform: clearSecrets)
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(registering ? tr("创建 Elink 账户", "Create your account")
                 : cloud.needsLogin ? tr("重新登录 Elink", "Sign in again") : tr("登录 Elink", "Sign in to Elink"))
                .font(.system(size: 28, weight: .bold))
            HStack(spacing: 5) {
                Text(registering ? tr("已有账户？", "Already have an account?") : tr("还没有账户？", "New to Elink?"))
                    .foregroundStyle(.primary.opacity(0.68))
                Button(registering ? tr("登录", "Sign in") : tr("创建账户", "Create an account")) {
                    clearSecrets()
                    registering.toggle()
                    focus = .email
                }
                .buttonStyle(.link).foregroundStyle(link)
            }
            .font(.system(size: 13)).frame(height: 36)
            .padding(.bottom, registering ? 6 : 16)
            VStack(alignment: .leading, spacing: 12) {
                field(registering ? tr("Gmail 地址", "Gmail address") : tr("邮箱地址", "Email address"), .email) {
                    TextField(tr("邮箱地址", "Email address"), text: $email,
                              prompt: Text(verbatim: registering ? "name@gmail.com" : "name@example.com"))
                        .focused($focus, equals: .email)
                        .onChange(of: email) { _ in
                            codeSent = false
                            code = ""
                            showError = false
                        }
                        .onSubmit { focus = registering ? .code : .password }
                }
                if registering {
                    field(codeSent ? tr("邮箱验证码 · 15 分钟内有效", "Email code · Valid for 15 minutes")
                          : tr("邮箱验证码", "Email code"), .code) {
                        SecureField(tr("6 位邮件验证码", "6-digit email code"), text: $code)
                            .focused($focus, equals: .code)
                            .onSubmit { focus = .password }
                        resendButton
                    }
                }
                field(tr("密码", "Password"), .password) {
                    SecureField(registering ? tr("新密码，至少 12 个字符", "New password, at least 12 characters")
                                : tr("Elink 密码", "Elink password"), text: $password)
                        .focused($focus, equals: .password)
                        .onSubmit {
                            if registering { focus = .confirmation } else { submit() }
                        }
                }
                if registering {
                    field(tr("确认密码", "Confirm password"), .confirmation) {
                        SecureField(tr("确认新密码", "Confirm password"), text: $confirmation)
                            .focused($focus, equals: .confirmation)
                            .onSubmit(submit)
                    }
                }
            }
            message
                .font(.system(size: 12))
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: 42, alignment: .leading)
            primaryButton(registering ? tr("注册并同步", "Create account and sync") : tr("登录并同步", "Sign in and sync"),
                          action: submit)
        }
    }

    private func field<Content: View>(_ title: String, _ field: Field, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 12, weight: .medium))
            HStack {
                content()
            }
            .textFieldStyle(.plain)
            .font(.system(size: 14))
            .padding(.horizontal, 11)
            .frame(height: 40)
            .contentShape(Rectangle())
            .onTapGesture { focus = field }
            .overlay(RoundedRectangle(cornerRadius: 5)
                .strokeBorder(focus == field ? link : .primary.opacity(0.38), lineWidth: focus == field ? 2 : 1)
                .allowsHitTesting(false))
        }
    }

    @ViewBuilder private var message: some View {
        if submitted && missingField != nil {
            Text(tr("请填写所有必填项。", "Complete all required fields.")).foregroundStyle(.red)
        } else if showError, let error = cloud.errorMessage {
            Text(error).foregroundStyle(.red)
        } else if registering && !confirmation.isEmpty && confirmation != password {
            Text(tr("两次输入的密码不一致", "Passwords do not match.")).foregroundStyle(.red)
        } else if let previous = cloud.email, let next = AccountCrypto.normalizedEmail(email), previous != next {
            Text(tr("换账号会清除其他设备的用量缓存，保留本机用量和已下载的对话历史。",
                    "Switching accounts clears other devices’ cached usage. This Mac’s usage and all downloaded conversations stay."))
        } else if cloud.manager?.enabled == true && cloud.email == nil {
            Text(tr("局域网同步已移除。登录后改用云同步，当前集群的用量历史会同步到该账号。",
                    "LAN sync has been removed. Sign in to sync through the cloud; this cluster’s usage history is added to your account."))
        } else if registering {
            Text(codeSent ? tr("请查收 Gmail 中的验证码。", "Check your Gmail inbox for the code.")
                 : tr("仅限 @gmail.com 注册，请使用独立密码。", "Use a Gmail address and a unique password."))
                .foregroundStyle(.primary.opacity(0.68))
        } else {
            Label(tr("用量在这台 Mac 上加密后同步。", "Usage is encrypted on this Mac before syncing."),
                  systemImage: "lock").foregroundStyle(.primary.opacity(0.68))
        }
    }

    private func primaryButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                if cloud.busy && !cloud.signedIn { ProgressView().controlSize(.small).colorScheme(.dark) }
                Text(title).font(.system(size: 14, weight: .semibold))
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity).frame(height: 44)
            .background(blue, in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var resendButton: some View {
        let deadline = cloud.resendDeadline(for: email)
        let title = resendSeconds > 0
            ? tr("重新发送 (\(resendSeconds)秒)", "Resend (\(resendSeconds)s)")
            : (codeSent ? tr("重新发送", "Resend") : tr("发送验证码", "Send code"))
        return Button(title, action: sendCode)
            .buttonStyle(.link)
            .monospacedDigit()
            .fixedSize()
            .foregroundStyle(resendSeconds > 0 ? Color.secondary : link)
            .disabled(email.isEmpty || resendSeconds > 0)
            .task(id: deadline) {
                while !Task.isCancelled {
                    resendSeconds = cloud.resendSeconds(for: email)
                    guard resendSeconds > 0, let deadline else { return }
                    try? await Task.sleep(until: deadline - .seconds(resendSeconds - 1), clock: .continuous)
                }
            }
    }

    private func sendCode() {
        submitted = false
        showError = true
        Task {
            if await cloud.sendCode(email: email) {
                codeSent = true
                code = ""
                focus = .code
            }
        }
    }

    private var missingField: Field? {
        if email.isEmpty { return .email }
        if registering && code.isEmpty { return .code }
        if password.isEmpty { return .password }
        if registering && confirmation.isEmpty { return .confirmation }
        return nil
    }

    private func submit() {
        guard !cloud.busy else { return }
        submitted = true
        if let missingField {
            focus = missingField
            return
        }
        if registering && password != confirmation {
            showError = false
            focus = .confirmation
            return
        }
        focus = nil
        showError = true
        Task {
            _ = await cloud.authenticate(email: email, password: password, code: registering ? code : nil)
        }
    }

    private func clearSecrets() {
        password = ""
        confirmation = ""
        code = ""
        codeSent = false
        submitted = false
        showError = false
    }
}
