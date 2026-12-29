import AppKit
import SwiftUI

/// 添加或编辑一台 SSH 服务器的表单状态。
final class SSHServerEditorModel: ObservableObject {
    enum TestState: Equatable {
        case idle, running
        case passed(hostname: String, os: String)
        case failed(SSHFailure)
        /// 测试之后又改了连接信息，旧结果不再作数
        case stale
    }

    typealias Test = (SSHServer, @escaping (Result<SSHReading, SSHFailure>) -> Void) -> CancellableOperation

    @Published var draft: SSHServer { didSet { connectionChanged(from: oldValue) } }
    /// 端口按文字编辑，改到一半时允许为空
    @Published var portText: String { didSet { if portText != oldValue { invalidateTest() } } }
    @Published private(set) var test = TestState.idle
    @Published private(set) var saveError: String?

    private let runTest: Test
    private let onSave: (SSHServer) throws -> Void
    private var operation: CancellableOperation?
    /// 每次开始或作废测试都加一，迟到的结果对不上号就丢掉
    private var testID = 0

    init(server: SSHServer, runTest: @escaping Test, onSave: @escaping (SSHServer) throws -> Void) {
        draft = server
        portText = String(server.port)
        self.runTest = runTest
        self.onSave = onSave
    }

    deinit { operation?.cancel() }

    var portValid: Bool { port != nil }
    var complete: Bool {
        portValid && ![draft.host, draft.user].contains { $0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    private var port: Int? {
        Int(portText.trimmingCharacters(in: .whitespaces)).flatMap { (1...65535).contains($0) ? $0 : nil }
    }

    /// 实际用来测试和保存的内容。没用到的登录方式不留密码。
    var server: SSHServer {
        var server = draft
        server.port = port ?? draft.port
        server.keyPath = (draft.keyPath.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath
        if server.auth != .password { server.password = "" }
        if server.auth != .key { (server.keyPath, server.passphrase) = ("", "") }
        return server
    }

    func startTest() {
        guard complete, test != .running else { return }
        testID += 1
        let id = testID
        test = .running
        operation = runTest(server) { [weak self] result in
            guard let self, self.testID == id else { return }
            switch result {
            case .success(let reading): self.test = .passed(hostname: reading.hostname, os: reading.os)
            case .failure(let failure): self.test = .failed(failure)
            }
        }
    }

    func cancelTest() {
        testID += 1
        operation?.cancel()
        operation = nil
        if test == .running { test = .idle }
    }

    /// 返回是否已保存；失败时原因在 `saveError`。
    func save() -> Bool {
        guard complete else { return false }
        do {
            try onSave(server)
            return true
        } catch let failure as SSHFailure {
            saveError = SSHServerCard.notice(for: failure, server: server)
        } catch {
            saveError = tr("保存失败：\(error.localizedDescription)", "Could not save: \(error.localizedDescription)")
        }
        return false
    }

    private func connectionChanged(from old: SSHServer) {
        saveError = nil
        // 名称只用来显示，改它不影响测试结果
        var old = old
        old.name = draft.name
        if old != draft { invalidateTest() }
    }

    private func invalidateTest() {
        saveError = nil
        guard test != .idle else { return }
        cancelTest()
        test = .stale
    }
}

struct SSHServerEditor: View {
    let isNew: Bool
    let theme: PanelTheme
    let onClose: () -> Void
    @StateObject private var model: SSHServerEditorModel

    init(model: @autoclosure @escaping () -> SSHServerEditorModel, isNew: Bool, theme: PanelTheme,
         onClose: @escaping () -> Void) {
        _model = StateObject(wrappedValue: model())
        self.isNew = isNew
        self.theme = theme
        self.onClose = onClose
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(isNew ? tr("添加 SSH 服务器", "Add SSH Server") : tr("编辑 SSH 服务器", "Edit SSH Server"))
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(theme.textPrimary)
                .accessibilityAddTraits(.isHeader)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 12) {
                field(tr("名称", "Name")) {
                    TextField(tr("名称", "Name"), text: $model.draft.name, prompt: Text(tr("可不填", "Optional")))
                }
                field(tr("地址", "Host")) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        TextField(tr("地址", "Host"), text: $model.draft.host,
                                  prompt: Text(tr("域名或 IP", "Domain name or IP")))
                        Text(tr("端口", "Port")).font(.system(size: 12)).foregroundStyle(theme.textSecondary)
                        TextField(tr("端口", "Port"), text: $model.portText, prompt: Text(verbatim: "22"))
                            .frame(width: 56)
                    }
                    if !model.portValid {
                        hint(tr("端口要填 1 到 65535 之间的数字。", "The port must be a number from 1 to 65535."),
                             theme.statusWarning)
                    }
                }
                field(tr("用户", "User")) {
                    TextField(tr("用户", "User"), text: $model.draft.user,
                              prompt: Text(tr("例如 root", "For example root")))
                }
                field(tr("登录方式", "Login")) {
                    Picker(tr("登录方式", "Login"), selection: $model.draft.auth) {
                        ForEach(SSHServer.Auth.allCases, id: \.self) { Text(Self.title($0)).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .tint(theme.segmentedTint)
                    hint(Self.explanation(model.draft.auth))
                }
                credentials
            }
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 12))
            testRow
            if let error = model.saveError { result("exclamationmark.triangle.fill", theme.statusWarning, error) }
            PanelDivider(theme: theme)
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button(action: close) {
                    Text(tr("取消", "Cancel")).padding(.horizontal, 16).padding(.vertical, 6).controlSurface(theme)
                }
                .keyboardShortcut(.cancelAction)
                Button(action: save) {
                    Text(tr("保存", "Save"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(theme.accentForeground)
                        .padding(.horizontal, 16).padding(.vertical, 6)
                        .background(theme.accentGradient, in: RoundedRectangle(cornerRadius: 7))
                        .contentShape(Rectangle())
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!model.complete)
            }
            .buttonStyle(WorkspaceButtonStyle())
        }
        .padding(20)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .background(theme.backgroundGradient)
    }

    @ViewBuilder
    private var credentials: some View {
        switch model.draft.auth {
        case .automatic:
            EmptyView()
        case .password:
            field(tr("密码", "Password")) {
                SSHSecretField(title: tr("密码", "Password"), prompt: "", text: $model.draft.password, theme: theme)
                hint(tr("密码保存在这台 Mac 的本地数据库文件里，没有加密，只有你的用户账号能读取。登录 Elink 账户后会加密同步到你的其他设备，可在设置中关闭。",
                        "The password is kept unencrypted in a local database file that only your user account can read. When you are signed in to Elink, it syncs encrypted to your other devices. You can turn this off in Settings."))
            }
        case .key:
            field(tr("私钥文件", "Key file")) {
                HStack(spacing: 8) {
                    TextField(tr("私钥文件", "Key file"), text: $model.draft.keyPath,
                              prompt: Text(verbatim: "~/.ssh/id_ed25519"))
                    PillButton(title: tr("选择…", "Choose…"), icon: "folder", theme: theme, action: chooseKey)
                        .fixedSize()
                }
            }
            field(tr("私钥口令", "Passphrase")) {
                SSHSecretField(title: tr("私钥口令", "Passphrase"), prompt: tr("没有就留空", "Leave empty if none"),
                               text: $model.draft.passphrase, theme: theme)
                hint(tr("口令保存在这台 Mac 的本地数据库文件里，没有加密，只有你的用户账号能读取。登录 Elink 账户后会加密同步到你的其他设备，可在设置中关闭。私钥文件不会同步。",
                        "The passphrase is kept unencrypted in a local database file that only your user account can read. When you are signed in to Elink, it syncs encrypted to your other devices. You can turn this off in Settings. The key file never syncs."))
            }
        }
    }

    @ViewBuilder
    private var testRow: some View {
        HStack(spacing: 8) {
            if model.test == .running {
                PillButton(title: tr("停止测试", "Stop Test"), icon: "xmark", theme: theme, action: model.cancelTest)
                ProgressView().controlSize(.small)
                Text(tr("正在连接 \(model.draft.host)…", "Connecting to \(model.draft.host)…"))
                    .lineLimit(1).truncationMode(.middle)
            } else {
                PillButton(title: tr("测试连接", "Test Connection"), icon: "network", theme: theme,
                           action: model.startTest)
                    .disabled(!model.complete)
                switch model.test {
                case .stale: Text(tr("内容已修改，请重新测试。", "Details changed. Test again."))
                case .idle: Text(tr("不测试也可以保存。", "You can save without testing."))
                default: EmptyView()
                }
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(theme.textTertiary)
        switch model.test {
        case .passed(let hostname, let os):
            result("checkmark.circle.fill", theme.statusHealthy,
                   tr("连接成功：", "Connected: ") + [hostname, os].filter { !$0.isEmpty }.joined(separator: " · "))
        case .failed(let failure):
            result("exclamationmark.triangle.fill", theme.statusWarning,
                   SSHServerCard.notice(for: failure, server: model.server))
        case .idle, .running, .stale:
            EmptyView()
        }
    }

    private func result(_ symbol: String, _ color: Color, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(color).accessibilityHidden(true)
            Text(text)
                .foregroundStyle(theme.textPrimary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 12))
    }

    private func field<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        GridRow {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(theme.textSecondary)
                .gridColumnAlignment(.trailing)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) { content() }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func hint(_ text: String, _ color: Color? = nil) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(color ?? theme.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func save() {
        if model.save() { close() }
    }

    private func close() {
        model.cancelTest()
        onClose()
    }

    private func chooseKey() {
        let panel = NSOpenPanel()
        panel.title = tr("选择私钥文件", "Choose a private key")
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        panel.begin { response in
            if response == .OK, let url = panel.url { model.draft.keyPath = url.path }
        }
    }

    static func title(_ auth: SSHServer.Auth) -> String {
        switch auth {
        case .automatic: return tr("自动", "Automatic")
        case .password: return tr("密码", "Password")
        case .key: return tr("私钥", "Private key")
        }
    }

    static func explanation(_ auth: SSHServer.Auth) -> String {
        switch auth {
        case .automatic:
            return tr("与在终端里运行 ssh 相同：使用 ~/.ssh/config、ssh-agent 和默认私钥。",
                      "Same as running ssh in Terminal: uses ~/.ssh/config, ssh-agent and your default keys.")
        case .password:
            return tr("用下面的密码登录。", "Logs in with the password below.")
        case .key:
            return tr("用指定的私钥登录。只记住文件路径，不复制私钥。",
                      "Logs in with one key file. Only its path is saved, never the key itself.")
        }
    }
}

/// 可以切换显示或隐藏的密码框。
private struct SSHSecretField: View {
    let title: String
    let prompt: String
    @Binding var text: String
    let theme: PanelTheme
    @State private var shown = false

    var body: some View {
        HStack(spacing: 4) {
            if shown {
                TextField(title, text: $text, prompt: Text(prompt))
            } else {
                SecureField(title, text: $text, prompt: Text(prompt))
            }
            CircleIconButton(icon: shown ? "eye.slash" : "eye", theme: theme, size: 24) { shown.toggle() }
                .help(shown ? tr("隐藏", "Hide") : tr("显示", "Show"))
                .accessibilityLabel(shown ? tr("隐藏\(title)", "Hide \(title.lowercased())")
                                    : tr("显示\(title)", "Show \(title.lowercased())"))
        }
    }
}
