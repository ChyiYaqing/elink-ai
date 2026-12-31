import AppKit
import Combine
import Foundation

struct GitHubRelease: Decodable, Equatable {
    struct Asset: Decodable, Equatable {
        let name: String
        let browserDownloadURL: URL

        enum CodingKeys: String, CodingKey {
            case name
            case browserDownloadURL = "browser_download_url"
        }
    }

    let tagName: String
    let isDraft: Bool
    let isPrerelease: Bool
    let pageURL: URL
    let assets: [Asset]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case isDraft = "draft"
        case isPrerelease = "prerelease"
        case pageURL = "html_url"
        case assets
    }

    var version: String {
        tagName.hasPrefix("v") ? String(tagName.dropFirst()) : tagName
    }

    var dmgURL: URL? {
        let expectedName = "elink-ai-v\(version).dmg"
        return assets.first { $0.name.caseInsensitiveCompare(expectedName) == .orderedSame }?.browserDownloadURL
            ?? assets.first { $0.name.lowercased().hasSuffix(".dmg") }?.browserDownloadURL
    }

    struct InstallAssets: Equatable {
        let archiveName: String
        let archive: URL
        let signature: URL
    }

    /// 自动安装只接受名字完全匹配、且都在 github.com 上的更新压缩包与签名。
    var installAssets: InstallAssets? {
        let name = "elink-ai-v\(version).zip"
        func trusted(_ name: String) -> URL? {
            guard let url = assets.first(where: { $0.name == name })?.browserDownloadURL,
                  url.scheme == "https", url.host == "github.com" else { return nil }
            return url
        }
        guard let archive = trusted(name), let signature = trusted(name + ".sig") else { return nil }
        return InstallAssets(archiveName: name, archive: archive, signature: signature)
    }
}

enum UpdateCheckState: Equatable {
    case idle
    case upToDate
    case updateAvailable
    case failed(String)
}

enum UpdateInstallState: Equatable {
    case idle
    case downloading
    case verifying
    case installing
    case failed(String)
    case relaunchFailed(String)
}

final class UpdateChecker: ObservableObject {
    static let releasesAPI = URL(
        string: "https://api.github.com/repos/ChyiYaqing/elink-ai/releases?per_page=20"
    )!
    static let automaticCheckInterval: TimeInterval = 6 * 60 * 60

    private enum DefaultsKey {
        static let automaticallyChecks = "updates.automaticallyChecks"
        static let includesPrereleases = "updates.includesPrereleases"
        static let lastCheckedAt = "updates.lastCheckedAt"
    }

    @Published private(set) var isChecking = false
    @Published private(set) var state: UpdateCheckState = .idle
    @Published private(set) var latestVersion: String?
    @Published private(set) var updateURL: URL?
    @Published private(set) var lastCheckedAt: Date?
    @Published private(set) var automaticallyChecks: Bool
    @Published private(set) var includesPrereleases: Bool
    @Published private(set) var installState: UpdateInstallState = .idle
    @Published private(set) var downloadProgress: Double?
    private var installOperation: CancellableOperation?
    private var canCancelDownload = false
    private(set) var downloadDirectory: URL?

    let currentVersion: String

    private let session: URLSession
    private let defaults: UserDefaults
    private let bundle: Bundle
    private let relaunch: (URL) throws -> Void
    /// 重新启动前问一声。要在启动等本进程退出的脚本之前问，脚本只等 60 秒。
    var confirmRelaunch: () -> Bool = { true }
    private let githubCLI: () -> URL?
    private var lastAttemptAt: Date?
    private var availableRelease: GitHubRelease?

    init(currentVersion: String = AppInfo.version,
         session: URLSession = .shared,
         defaults: UserDefaults = .standard,
         bundle: Bundle = .main,
         githubCLI: @escaping () -> URL? = UpdateChecker.githubCLIURL,
         relaunch: @escaping (URL) throws -> Void = UpdateInstaller.relaunch) {
        self.currentVersion = currentVersion
        self.session = session
        self.defaults = defaults
        self.bundle = bundle
        self.githubCLI = githubCLI
        self.relaunch = relaunch
        self.automaticallyChecks = defaults.object(forKey: DefaultsKey.automaticallyChecks) == nil
            ? true
            : defaults.bool(forKey: DefaultsKey.automaticallyChecks)
        self.includesPrereleases = defaults.bool(forKey: DefaultsKey.includesPrereleases)
        self.lastCheckedAt = defaults.object(forKey: DefaultsKey.lastCheckedAt) as? Date
        self.lastAttemptAt = self.lastCheckedAt
    }

    func setAutomaticallyChecks(_ enabled: Bool) {
        Log.user("automatic update checks \(enabled ? "enabled" : "disabled")")
        automaticallyChecks = enabled
        defaults.set(enabled, forKey: DefaultsKey.automaticallyChecks)
        if enabled { checkAutomaticallyIfNeeded() }
    }

    func setIncludesPrereleases(_ enabled: Bool) {
        Log.user("prerelease updates \(enabled ? "enabled" : "disabled")")
        includesPrereleases = enabled
        defaults.set(enabled, forKey: DefaultsKey.includesPrereleases)
        check()
    }

    func checkAutomaticallyIfNeeded(now: Date = Date()) {
        guard automaticallyChecks, !isChecking else { return }
        if let lastAttemptAt,
           now.timeIntervalSince(lastAttemptAt) < Self.automaticCheckInterval {
            return
        }
        check()
    }

    func check() {
        // 安装期间不重新检查，否则结果会覆盖正在安装的版本和进度。
        guard !isChecking, !isInstalling else { return }
        lastAttemptAt = Date()
        isChecking = true
        state = .idle

        var request = URLRequest(url: Self.releasesAPI)
        request.timeoutInterval = 15
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Elink-AI/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")

        session.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            let result = Self.checkResult(
                data: data,
                response: response,
                error: error,
                currentVersion: self.currentVersion,
                includesPrereleases: self.includesPrereleases
            )
            if case .failure = result {
                self.checkWithGitHubCLI(fallback: result)
                return
            }
            DispatchQueue.main.async {
                self.finish(result)
            }
        }.resume()
    }

    func openAvailableUpdate() {
        guard let updateURL else { return }
        Log.user("open application update \(updateURL.absoluteString)")
        NSWorkspace.shared.open(updateURL)
    }

    var isInstalling: Bool {
        switch installState {
        case .downloading, .verifying, .installing: return true
        case .idle, .failed, .relaunchFailed: return false
        }
    }

    /// 新版本带签名，且当前 App 内置了公钥；能否原地替换要到安装时才检查。
    var canInstallAvailableUpdate: Bool {
        let key = bundle.object(forInfoDictionaryKey: UpdateInstaller.publicKeyInfoKey) as? String ?? ""
        return availableRelease?.installAssets != nil
            && !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 下载 → 验签 → 解压取出 App 并校验 → 原地替换 → 退出并重新打开。
    @discardableResult
    func installAvailableUpdate() -> CancellableOperation {
        guard let release = availableRelease, !isChecking, !isInstalling else { return .noop }
        let op = CancellableOperation()
        installOperation = op
        canCancelDownload = true
        op.addCleanup { [weak self, weak op] in
            let reset = {
                guard let self, let op, self.installOperation === op, self.canCancelDownload else { return }
                self.canCancelDownload = false
                self.installOperation = nil
                if let directory = self.downloadDirectory {
                    try? FileManager.default.removeItem(at: directory)
                    self.downloadDirectory = nil
                }
                self.downloadProgress = nil
                self.installState = .idle
            }
            if Thread.isMainThread { reset() } else { DispatchQueue.main.async(execute: reset) }
        }
        downloadProgress = 0
        Log.user("install application update v\(release.version)")
        installState = .downloading
        let bundleURL = bundle.bundleURL
        let info = bundle.infoDictionary ?? [:]
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                try self.install(release, bundleURL: bundleURL, info: info, op: op)
                Log.info("update v\(release.version) installed, relaunching")
                DispatchQueue.main.async {
                    self.installOperation = nil
                    self.relaunchInstalledUpdate()
                }
            } catch {
                DispatchQueue.main.async {
                    guard self.installOperation === op else { return }
                    Log.warning("update install failed: \(error.localizedDescription)", category: "update")
                    self.canCancelDownload = false
                    self.installOperation = nil
                    self.downloadDirectory = nil
                    self.downloadProgress = nil
                    self.installState = .failed(error.localizedDescription)
                }
            }
        }
        return op
    }

    func relaunchInstalledUpdate() {
        guard confirmRelaunch() else {
            installState = .relaunchFailed(tr("新版本已装好，重新启动后生效。", "The new version is installed and takes effect after a relaunch."))
            return
        }
        do {
            try relaunch(bundle.bundleURL)
        } catch {
            Log.warning("relaunch after update failed", category: "update")
            installState = .relaunchFailed(error.localizedDescription)
        }
    }

    func cancelInstall() {
        guard canCancelDownload else { return }
        installOperation?.cancel()
    }

    private func install(_ release: GitHubRelease, bundleURL: URL, info: [String: Any],
                         op: CancellableOperation) throws {
        guard !op.isCancelled else { throw CancellationError() }
        let key = info[UpdateInstaller.publicKeyInfoKey] as? String ?? ""
        guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw UpdateInstallError.keyMissing }
        guard let assets = release.installAssets else { throw UpdateInstallError.notInstallable }
        if let problem = UpdateInstaller.locationProblem(bundleURL) { throw problem }
        guard let identifier = info["CFBundleIdentifier"] as? String,
              let executable = info["CFBundleExecutable"] as? String else {
            throw UpdateInstallError.packageInvalid(tr("无法确认当前 App 的标识", "cannot identify the running app"))
        }

        let staging = try UpdateInstaller.stagingDirectory(for: bundleURL)
        var keepBackup = false
        defer { if !keepBackup { try? FileManager.default.removeItem(at: staging) } }
        try DispatchQueue.main.sync {
            guard !op.isCancelled else { throw CancellationError() }
            self.downloadDirectory = staging
        }
        let archive = staging.appendingPathComponent(assets.archiveName)
        let signature = staging.appendingPathComponent(assets.archiveName + ".sig")
        try download(release, assets: assets, archive: archive, signature: signature, op: op)

        // 取消与进入验签在主队列串行，避免取消后仍替换应用。
        try DispatchQueue.main.sync {
            guard !op.isCancelled else { throw CancellationError() }
            if self.downloadProgress != nil { self.downloadProgress = 1 }
            guard !op.isCancelled else { throw CancellationError() }
            // @Published 在赋值前通知订阅者，切到验签时释放下载句柄不能再取消安装。
            self.canCancelDownload = false
            self.downloadDirectory = nil
            self.downloadProgress = nil
            self.installState = .verifying
        }
        try UpdateInstaller.verifySignature(of: archive, signature: UpdateInstaller.readSignature(signature), publicKey: key)
        let app = try UpdateInstaller.extractApp(fromArchive: archive, into: staging)
        try UpdateInstaller.validate(app, expectedVersion: release.version,
                                     bundleIdentifier: identifier, executable: executable)

        DispatchQueue.main.async { self.installState = .installing }
        do { try WorkflowUpgrade.replace(bundleURL, with: app) }
        catch is WorkflowUpgrade.RollbackFailed {
            keepBackup = true
            throw UpdateInstallError.packageInvalid(tr("工作流启动失败且未能回滚，旧版保留在 \(app.path)",
                                                       "Workflow startup and rollback failed. Previous app kept at \(app.path)"))
        }
    }

    /// 公开仓库直接匿名下载；私有仓库匿名请求会 404，退回用户已登录的 gh。
    private func download(_ release: GitHubRelease, assets: GitHubRelease.InstallAssets,
                          archive: URL, signature: URL, op: CancellableOperation) throws {
        do {
            try fetch(assets.signature, to: signature, op: op)
            try fetch(assets.archive, to: archive, op: op) { [weak self] value in
                DispatchQueue.main.async {
                    guard let self, self.installOperation === op, !op.isCancelled,
                          let current = self.downloadProgress else { return }
                    if let value, value <= current || value >= 1 { return }
                    self.downloadProgress = value
                }
            }
        } catch {
            guard !op.isCancelled, let executable = githubCLI() else { throw error }
            DispatchQueue.main.async {
                guard self.installOperation === op, !op.isCancelled else { return }
                self.downloadProgress = nil
            }
            let outcome = try Self.runCLI(executable, arguments: [
                "release", "download", release.tagName,
                "--repo", "ChyiYaqing/elink-ai",
                "--pattern", assets.archiveName,
                "--pattern", assets.archiveName + ".sig",
                "--dir", archive.deletingLastPathComponent().path,
                "--clobber",
            ], timeout: Self.downloadTimeout, op: op)
            guard !outcome.timedOut, outcome.status == 0 else {
                let detail = outcome.timedOut
                    ? tr("命令超时", "command timed out")
                    : String(decoding: outcome.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                throw UpdateInstallError.download(detail)
            }
        }
    }

    private func fetch(_ url: URL, to destination: URL, op: CancellableOperation,
                       progress: @escaping (Double?) -> Void = { _ in }) throws {
        guard !op.isCancelled else { throw CancellationError() }
        var request = URLRequest(url: url)
        request.setValue("Elink-AI/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let delegate = DownloadDelegate(destination: destination, progress: progress)
        let task = session.downloadTask(with: request)
        task.delegate = delegate
        op.addCleanup { [weak task] in task?.cancel() }
        task.resume()
        if delegate.done.wait(timeout: .now() + Self.downloadTimeout) == .timedOut {
            task.cancel()
            delegate.done.wait()
            throw UpdateInstallError.download(tr("下载超时", "download timed out"))
        }
        try delegate.result.get()
    }

    private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        let done = DispatchSemaphore(value: 0)
        let destination: URL
        let progress: (Double?) -> Void
        // URLSession 串行调用代理，下载线程只在 done 之后读取结果。
        var result: Result<Void, Error> = .failure(UpdateInstallError.download(""))

        init(destination: URL, progress: @escaping (Double?) -> Void) {
            self.destination = destination
            self.progress = progress
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                        totalBytesExpectedToWrite total: Int64) {
            guard (downloadTask.response as? HTTPURLResponse)?.statusCode == 200 else { return }
            progress(total > 0 ? Double(totalBytesWritten) / Double(total) : nil)
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didFinishDownloadingTo location: URL) {
            let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                result = .failure(UpdateInstallError.download("HTTP \(status)"))
                return
            }
            result = Result { try FileManager.default.moveItem(at: location, to: destination) }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error { result = .failure(UpdateInstallError.download(error.localizedDescription)) }
            done.signal()
        }
    }

    private func finish(_ result: Result<GitHubRelease?, Error>) {
        isChecking = false
        if case .failed = installState { installState = .idle }
        switch result {
        case let .success(release):
            let checkedAt = Date()
            lastCheckedAt = checkedAt
            defaults.set(checkedAt, forKey: DefaultsKey.lastCheckedAt)
            availableRelease = release
            if let release {
                latestVersion = release.version
                updateURL = release.dmgURL ?? release.pageURL
                state = .updateAvailable
                Log.info("update check completed: v\(release.version) available")
            } else {
                latestVersion = nil
                updateURL = nil
                state = .upToDate
                Log.info("update check completed: application is up to date")
            }
        case let .failure(error):
            state = .failed(error.localizedDescription)
            Log.warning("update check failed: \(error.localizedDescription)", category: "update")
        }
    }

    // Private repositories intentionally return 404 to anonymous API clients.
    // Fall back to the user's existing `gh auth login` session without copying
    // or persisting their GitHub token inside Elink AI.
    private func checkWithGitHubCLI(fallback: Result<GitHubRelease?, Error>) {
        guard let executable = githubCLI() else {
            DispatchQueue.main.async {
                if case let .failure(error) = fallback,
                   case .http(404) = error as? CheckError {
                    self.finish(.failure(CheckError.privateRepositoryAuthRequired))
                } else {
                    self.finish(fallback)
                }
            }
            return
        }

        let arguments = [
            "api",
            "repos/ChyiYaqing/elink-ai/releases?per_page=20",
            "--jq",
            "[.[] | {tag_name,draft,prerelease,html_url,assets:[.assets[] | {name,browser_download_url}]}]",
        ]

        do {
            let outcome = try Self.runCLI(executable, arguments: arguments, timeout: Self.cliTimeout)
            if !outcome.timedOut, outcome.status == 0 {
                let result = Self.releaseResult(
                    data: outcome.stdout,
                    currentVersion: currentVersion,
                    includesPrereleases: includesPrereleases
                )
                DispatchQueue.main.async { self.finish(result) }
            } else {
                let detail = outcome.timedOut
                    ? tr("命令超时", "command timed out")
                    : String(data: outcome.stderr, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                DispatchQueue.main.async {
                    self.finish(.failure(CheckError.githubCLI(detail)))
                }
            }
        } catch {
            DispatchQueue.main.async {
                if case let .failure(originalError) = fallback {
                    self.finish(.failure(originalError))
                } else {
                    self.finish(.failure(CheckError.network(error.localizedDescription)))
                }
            }
        }
    }

    struct CLIOutcome {
        let stdout: Data
        let stderr: Data
        let status: Int32
        let timedOut: Bool
    }

    static let cliTimeout: TimeInterval = 30
    static let downloadTimeout: TimeInterval = 600

    /// 超时收割队列：只发信号，永不阻塞，因此一条串行队列足够。
    private static let cliReaper = DispatchQueue(label: "ai.elink.update-cli-reaper")

    /// 两个管道都必须在等待退出之前排空。gh 写满 stdout 或 stderr 的内核缓冲区
    /// （约 64KB）就会阻塞在 write() 上，而调用方在 `waitUntilExit()` 等它退出 ——
    /// 双方互等，永久死锁，且没有任何超时。这条路径尤其致命：仓库是私有的，
    /// 匿名 API 必然 404，所以每次检查都会走到 gh 回退；一旦卡住，`isChecking`
    /// 再也回不到 false，更新检查在整个进程生命周期内彻底失效。
    ///
    /// 只排空一个管道不够 —— 另一个写满照样卡住 gh，所以 stderr 交给一条后台
    /// 线程，stdout 留在当前线程读，两者并发。超时由只发 SIGKILL 的 timer source
    /// 兜底：SIGKILL 不可被忽略或阻塞，子进程必死、两个管道必然 EOF，两处读取
    /// 因此必然返回，那条后台线程也一定会被释放。
    nonisolated static func runCLI(_ executable: URL, arguments: [String],
                                   timeout: TimeInterval, op: CancellableOperation? = nil) throws -> CLIOutcome {
        guard op?.isCancelled != true else { throw CancellationError() }
        let process = Process()
        let output = Pipe()
        let errors = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = errors
        try process.run()

        // pid 被收割后可能立即复用，届时 SIGKILL 会打到无关进程上。
        let pid = process.processIdentifier
        let lock = NSLock()
        var reaped = false
        func killIfRunning() {
            lock.holding { if !reaped { kill(pid, SIGKILL) } }
        }
        op?.addCleanup(killIfRunning)
        let killer = DispatchSource.makeTimerSource(queue: cliReaper)
        killer.schedule(deadline: .now() + timeout)
        killer.setEventHandler(handler: killIfRunning)
        killer.resume()

        var errorData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            errorData = errors.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        let outputData = output.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        process.waitUntilExit()
        lock.holding { reaped = true }
        killer.cancel()
        if op?.isCancelled == true { throw CancellationError() }

        return CLIOutcome(stdout: outputData, stderr: errorData,
                          status: process.terminationStatus,
                          timedOut: process.terminationReason != .exit)
    }

    private enum CheckError: LocalizedError {
        case network(String)
        case invalidResponse
        case http(Int)
        case invalidData
        case privateRepositoryAuthRequired
        case githubCLI(String?)

        var errorDescription: String? {
            switch self {
            case let .network(message): return message
            case .invalidResponse: return tr("GitHub 返回了无效响应", "GitHub returned an invalid response")
            case let .http(status): return tr("GitHub 请求失败（HTTP \(status)）", "GitHub request failed (HTTP \(status))")
            case .invalidData: return tr("无法解析 GitHub Release 信息", "Cannot parse GitHub release info")
            case .privateRepositoryAuthRequired:
                return tr("私有仓库需要先安装 GitHub CLI 并执行 gh auth login",
                          "Private repository requires GitHub CLI installed and gh auth login")
            case let .githubCLI(detail):
                if let detail, !detail.isEmpty { return tr("GitHub CLI：\(detail)", "GitHub CLI: \(detail)") }
                return tr("GitHub CLI 认证失败", "GitHub CLI authentication failed")
            }
        }
    }

    nonisolated static func githubCLIURL() -> URL? {
        var candidates = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"]
        if let path = ProcessInfo.processInfo.environment["PATH"] {
            candidates.append(contentsOf: path.split(separator: ":").map { "\($0)/gh" })
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }

    nonisolated static func checkResult(
        data: Data?,
        response: URLResponse?,
        error: Error?,
        currentVersion: String,
        includesPrereleases: Bool
    ) -> Result<GitHubRelease?, Error> {
        if let error { return .failure(CheckError.network(error.localizedDescription)) }
        guard let response = response as? HTTPURLResponse else {
            return .failure(CheckError.invalidResponse)
        }
        guard response.statusCode == 200 else {
            return .failure(CheckError.http(response.statusCode))
        }
        return releaseResult(
            data: data,
            currentVersion: currentVersion,
            includesPrereleases: includesPrereleases
        )
    }

    nonisolated static func releaseResult(
        data: Data?,
        currentVersion: String,
        includesPrereleases: Bool
    ) -> Result<GitHubRelease?, Error> {
        guard let data,
              let releases = try? JSONDecoder().decode([GitHubRelease].self, from: data) else {
            return .failure(CheckError.invalidData)
        }
        let release = newestRelease(in: releases, includesPrereleases: includesPrereleases)
        guard let release, isVersion(release.version, newerThan: currentVersion) else {
            return .success(nil)
        }
        return .success(release)
    }

    nonisolated static func newestRelease(
        in releases: [GitHubRelease],
        includesPrereleases: Bool
    ) -> GitHubRelease? {
        releases
            .filter { !$0.isDraft && (includesPrereleases || !$0.isPrerelease) }
            .max { lhs, rhs in isVersion(rhs.version, newerThan: lhs.version) }
    }

    nonisolated static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        compareVersions(candidate, current) == .orderedDescending
    }

    nonisolated static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let left = ParsedVersion(lhs)
        let right = ParsedVersion(rhs)

        for index in 0..<max(left.core.count, right.core.count) {
            let a = index < left.core.count ? left.core[index] : 0
            let b = index < right.core.count ? right.core[index] : 0
            if a != b { return a < b ? .orderedAscending : .orderedDescending }
        }

        switch (left.prerelease, right.prerelease) {
        case (nil, nil): return .orderedSame
        case (nil, _): return .orderedDescending
        case (_, nil): return .orderedAscending
        case let (leftParts?, rightParts?):
            for index in 0..<max(leftParts.count, rightParts.count) {
                guard index < leftParts.count else { return .orderedAscending }
                guard index < rightParts.count else { return .orderedDescending }
                let a = leftParts[index]
                let b = rightParts[index]
                if a == b { continue }
                if let aNumber = Int(a), let bNumber = Int(b) {
                    return aNumber < bNumber ? .orderedAscending : .orderedDescending
                }
                if Int(a) != nil { return .orderedAscending }
                if Int(b) != nil { return .orderedDescending }
                return a.localizedStandardCompare(b)
            }
            return .orderedSame
        }
    }

    private struct ParsedVersion {
        let core: [Int]
        let prerelease: [String]?

        init(_ raw: String) {
            let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingPrefix("v")
                .split(separator: "+", maxSplits: 1)
                .first
                .map(String.init) ?? raw
            let pieces = normalized.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            core = pieces[0].split(separator: ".").map { Int($0) ?? 0 }
            prerelease = pieces.count > 1
                ? pieces[1].split(separator: ".").map(String.init)
                : nil
        }
    }
}
