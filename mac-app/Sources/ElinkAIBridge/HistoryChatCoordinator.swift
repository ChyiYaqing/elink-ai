import Combine
import Foundation

final class HistoryChatCoordinator: ObservableObject {
    enum Availability: Equatable {
        case checking, ready(resume: Bool), terminal, missingCLI(String), unavailable(String)
    }

    struct Turn {
        let id = UUID()
        var revision = 0
        let source: HistoryKey
        let prompt: String
        var answer = ""
        let sentAt = Date()
        var answerSentAt: Date?
        var running = true
        var stopping = false
        var error: String?
        var target: HistoryKey?
        var session: HistorySession?
        var snapshot: HistoryWorkspaceModel.Detail?
        var baseline: Int?
        var archiveCount = 0
        var archivedUser = false
        var archivedAssistant = false
    }

    @Published private(set) var turns: [HistoryKey: Turn] = [:]
    lazy var updates = $turns.receive(on: DispatchQueue.main).eraseToAnyPublisher()
    private let scanner: HistoryScanner
    private let localID: String
    private let executable: (HistoryChatCLI) -> String?
    private let terminalActive: (HistoryKey, Date) -> Bool
    private let defaults: UserDefaults?
    private static let directoriesKey = "history_chat_directories"
    private static let modelsKey = "history_chat_models"
    private var chosenModels: [String: String]
    private var modelLists: [HistoryChatCLI: [HistoryChatModel]] = [:]
    private var processes: [HistoryKey: HistoryChatProcess] = [:]
    private var directories: [HistoryKey: URL] = [:]
    private var shuttingDown = false

    init(scanner: HistoryScanner, localID: String,
         executable: @escaping (HistoryChatCLI) -> String? = { $0.executable() },
         terminalActive: @escaping (HistoryKey, Date) -> Bool = { ProcessDiscovery().historyTerminalActive($0, modifiedAt: $1) },
         defaults: UserDefaults? = .standard) {
        self.scanner = scanner
        self.localID = localID
        self.executable = executable
        self.terminalActive = terminalActive
        self.defaults = defaults
        chosenModels = (defaults?.dictionary(forKey: Self.modelsKey) as? [String: String] ?? [:])
            .filter { HistoryChatCLI.validID($0.value) }
    }

    func turn(for key: HistoryKey) -> Turn? {
        if let turn = turns[key] { return turn }
        return turns.values.first { $0.target == key }
    }

    /// 按服务商记住的模型；nil 表示不指定，由 CLI 自己决定。
    func model(for provider: HistoryProvider) -> String? {
        chosenModels[HistoryChatCLI(provider: provider).rawValue]
    }

    func chooseModel(_ model: String?, for provider: HistoryProvider) {
        chosenModels[HistoryChatCLI(provider: provider).rawValue] = model
        defaults?.set(chosenModels, forKey: Self.modelsKey)
    }

    @MainActor
    func models(for provider: HistoryProvider) async -> [HistoryChatModel] {
        let cli = HistoryChatCLI(provider: provider)
        if let known = modelLists[cli] { return known }
        let list = await Task.detached(priority: .utility) { cli.models() }.value
        if !list.isEmpty { modelLists[cli] = list }
        return list
    }

    func workingDirectory(for session: HistorySession) -> URL? {
        let original = session.projectDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) }
        let saved = (defaults?.dictionary(forKey: Self.directoriesKey)?[Self.directoryID(session.key)] as? String)
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
        for url in [directories[session.key], saved, original].compactMap({ $0 }) {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue { return url }
        }
        return nil
    }

    func availability(for key: HistoryKey) async -> Availability {
        let scanner = scanner
        let localID = localID
        let executable = executable
        let terminalActive = terminalActive
        return await Task.detached(priority: .utility) {
            Self.prepare(key, scanner: scanner, localID: localID,
                         executable: executable, terminalActive: terminalActive).availability
        }.value
    }

    func send(_ prompt: String, from session: HistorySession, directory: URL) {
        let key = session.key
        guard !shuttingDown, turn(for: key)?.running != true,
              !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if let old = turns.first(where: { $0.value.target == key })?.key, old != key { turns[old] = nil }
        let chosenDirectory = directory.path != session.projectDirectory
        directories[key] = directory
        if chosenDirectory { remember(directory, for: key) }
        let process = HistoryChatProcess()
        processes[key] = process
        turns[key] = Turn(source: key, prompt: prompt)
        let model = model(for: key.provider)
        let scanner = scanner
        let localID = localID
        let executable = executable
        let terminalActive = terminalActive
        DispatchQueue.global(qos: .utility).async { [weak self] in
            Self.run(key: key, localID: localID, directory: directory, prompt: prompt, model: model, scanner: scanner,
                     process: process, executable: executable, terminalActive: terminalActive) { update in
                DispatchQueue.main.async { [weak self] in
                    guard let self, var turn = self.turns[key], self.processes[key] === process else { return }
                    switch update {
                    case let .target(target):
                        turn.target = target
                        self.directories[target] = directory
                        if chosenDirectory { self.remember(directory, for: target) }
                    case let .baseline(count): turn.baseline = count
                    case let .answer(answer):
                        if turn.answerSentAt == nil, !answer.isEmpty { turn.answerSentAt = Date() }
                        turn.answer = answer
                    case let .complete(error, archived, baseline):
                        self.processes[key] = nil
                        turn.running = false
                        turn.stopping = false
                        turn.error = error
                        if let archived, archived.snapshot.messages.count > baseline {
                            turn.session = archived.session
                            turn.snapshot = archived.snapshot
                            turn.archiveCount = archived.snapshot.messages.count
                            let suffix = archived.snapshot.messages.dropFirst(baseline)
                            turn.archivedUser = suffix.contains { $0.message.role == .user }
                            turn.archivedAssistant = suffix.contains { $0.message.role == .assistant }
                        }
                    }
                    turn.revision += 1
                    self.turns[key] = turn
                }
            }
        }
    }

    private static func directoryID(_ key: HistoryKey) -> String {
        Data([key.nodeID, key.provider.rawValue, key.sessionID].joined(separator: "\0").utf8).base64EncodedString()
    }

    private func remember(_ directory: URL, for key: HistoryKey) {
        guard let defaults else { return }
        var values = defaults.dictionary(forKey: Self.directoriesKey) ?? [:]
        values[Self.directoryID(key)] = directory.path
        defaults.set(values, forKey: Self.directoriesKey)
    }

    func releaseSnapshot(for turn: Turn) {
        guard let latest = turns[turn.source], latest.id == turn.id else { return }
        turns[turn.source]?.snapshot = nil
    }

    func stop(_ key: HistoryKey) {
        guard let turn = turn(for: key), let process = processes[turn.source], !turn.stopping else { return }
        var stopping = turn
        stopping.stopping = true
        stopping.revision += 1
        turns[turn.source] = stopping
        process.cancel()
    }

    func shutdown() {
        shuttingDown = true
        for process in processes.values { process.stopImmediately() }
    }

    private struct Preparation {
        let availability: Availability
        var binary: String? = nil
    }

    private static func prepare(_ key: HistoryKey, scanner: HistoryScanner, localID: String,
                                executable: (HistoryChatCLI) -> String?, terminalActive: (HistoryKey, Date) -> Bool) -> Preparation {
        let cli = HistoryChatCLI(provider: key.provider)
        guard let binary = executable(cli) else { return Preparation(availability: .missingCLI(cli.rawValue)) }
        do {
            let modifiedAt = key.nodeID == localID && key.provider != .gemini ? try scanner.chatSourceModifiedAt(key) : nil
            if let modifiedAt, terminalActive(key, modifiedAt) {
                return Preparation(availability: .terminal, binary: binary)
            }
            return Preparation(availability: .ready(resume: modifiedAt != nil), binary: binary)
        } catch {
            return Preparation(availability: .unavailable(error.localizedDescription))
        }
    }

    private struct Archived {
        let session: HistorySession
        let snapshot: HistoryWorkspaceModel.Detail
    }

    private enum Update {
        case target(HistoryKey)
        case baseline(Int)
        case answer(String)
        case complete(String?, Archived?, Int)
    }

    private static func run(key: HistoryKey, localID: String, directory: URL, prompt: String, model: String?, scanner: HistoryScanner,
                            process: HistoryChatProcess, executable: (HistoryChatCLI) -> String?,
                            terminalActive: (HistoryKey, Date) -> Bool, receive: @escaping (Update) -> Void) {
        let preparation = prepare(key, scanner: scanner, localID: localID,
                                  executable: executable, terminalActive: terminalActive)
        guard let resume = preparation.availability.resumeOnSend, let binary = preparation.binary else {
            receive(.complete(preparation.availability.text, nil, 0))
            return
        }
        let cli = HistoryChatCLI(provider: key.provider)
        var target: HistoryKey? = resume ? key : nil
        if let target { receive(.target(target)) }
        var answer = HistoryChatAnswer()
        var error: String?
        var registrationError: String?
        var lastUpdate = ContinuousClock.now
        var baseline = 0
        do {
            let messages = try scanner.archive.messages(for: key)
            baseline = resume ? messages.count : 0
            receive(.baseline(baseline))
            let input = resume ? prompt : HistoryChatContext.prompt(prompt, history: messages)
            let outcome = try process.run(cli: cli, binary: binary, resume: resume ? key.sessionID : nil,
                                          directory: directory, prompt: input, model: model) { event in
                switch event {
                case let .session(id) where target == nil:
                    let next = HistoryKey(nodeID: localID, provider: cli.provider, sessionID: id)
                    target = next
                    do {
                        try scanner.recordContinuation(next, from: key)
                        receive(.target(next))
                    } catch {
                        registrationError = error.localizedDescription
                        process.cancel()
                    }
                case let .error(message):
                    error = message
                    answer.apply(event)
                default:
                    answer.apply(event)
                    // 流式更新合批，避免一批 token 在主线程触发多次布局。
                    if lastUpdate.duration(to: .now) >= .milliseconds(35) {
                        receive(.answer(answer.text))
                        lastUpdate = .now
                    }
                }
            }
            receive(.answer(answer.text))
            if let registrationError { error = registrationError }
            else if outcome.cancelled { error = nil }
            else if outcome.exit != 0, error == nil {
                error = outcome.stderr.isEmpty
                    ? tr("CLI 已退出（\(outcome.exit)）", "The CLI exited (\(outcome.exit))")
                    : HistoryChatCLI.failureText(outcome.stderr)
            }
            if !resume, target == nil, !outcome.cancelled, error == nil {
                error = tr("CLI 未返回会话标识", "The CLI did not return a conversation ID")
            }
        } catch is CancellationError {
        } catch let failure {
            error = failure.localizedDescription
        }

        var archived: Archived?
        if let target {
            do {
                for attempt in 0..<5 {
                    if attempt > 0 { Thread.sleep(forTimeInterval: 0.25) }
                    if let conversation = try scanner.archiveChat(target, notify: false), conversation.messages.count > baseline {
                        archived = Archived(session: conversation.session, snapshot: .init(messages: conversation.messages, excerpts: [:]))
                        if answer.text.isEmpty || conversation.messages.dropFirst(baseline).contains(where: { $0.role == .assistant }) {
                            break
                        }
                    }
                }
            } catch let failure {
                if error == nil { error = failure.localizedDescription }
            }
        }
        receive(.complete(error, archived, baseline))
        if archived != nil { scanner.announceChatArchive() }
    }
}

extension HistoryChatCoordinator.Availability {
    var resumeOnSend: Bool? {
        switch self {
        case let .ready(resume): return resume
        case .terminal: return false
        default: return nil
        }
    }

    var text: String? {
        switch self {
        case .checking: return tr("正在检查会话…", "Checking conversation…")
        case .terminal: return tr("会话正在终端中打开，发送后会带上对话文字另开新会话",
                                  "This conversation is open in a terminal. Sending will start a new conversation with its history.")
        case let .missingCLI(cli): return tr("请先安装 \(cli) CLI", "Install the \(cli) CLI first")
        case let .unavailable(error): return error
        case .ready: return nil
        }
    }
}
