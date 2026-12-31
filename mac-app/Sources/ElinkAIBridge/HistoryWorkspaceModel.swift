import Combine
import Foundation

@MainActor
final class HistoryWorkspaceModel: ObservableObject {
    struct Filter: Equatable {
        var provider: HistoryProvider?
        var nodeID: String?
        var project: String?

        var count: Int { [provider != nil, nodeID != nil, project != nil].filter { $0 }.count }

        func includes(_ session: HistorySession) -> Bool {
            (provider == nil || provider == session.key.provider)
                && (nodeID == nil || nodeID == session.key.nodeID)
                && (project == nil || project == session.projectDirectory)
        }

        /// 某一项各选项的对话数。其他筛选条件照常生效，这一项已选的值不计入。
        func counts<Value: Hashable>(_ sessions: [HistorySession], for option: WritableKeyPath<Self, Value?>,
                                     value: (HistorySession) -> Value?) -> [Value: Int] {
            var others = self
            others[keyPath: option] = nil
            return sessions.filter(others.includes).compactMap(value).reduce(into: [:]) { $0[$1, default: 0] += 1 }
        }
    }

    struct Row: Identifiable {
        let session: HistorySession
        var hits: Int? = nil
        var snippet: String? = nil
        var id: HistoryKey { session.key }
    }

    struct Listing {
        let allSessions: [HistorySession]
        let rows: [Row]
        var titles: [HistoryKey: String] = [:]
        var deviceNames: [String: String] = [:]
    }

    struct Message: Identifiable {
        let message: HistoryMessage
        let shortened: String?
        var id: Int { message.seq }
    }

    struct Detail {
        /// 每次读取各不相同，用来判断内容有没有换过
        let id = UUID()
        let messages: [Message]
        let excerpts: [Int: String]
        let hitSequences: [Int]

        init(messages: [HistoryMessage], excerpts: [Int: String]) {
            self.messages = messages.map { message in
                let end = message.text.index(message.text.startIndex, offsetBy: 1_500, limitedBy: message.text.endIndex)
                let shortened = end.flatMap { $0 == message.text.endIndex ? nil : String(message.text[..<$0]) }
                return Message(message: message, shortened: shortened)
            }
            self.excerpts = excerpts
            hitSequences = excerpts.keys.sorted()
        }
    }

    struct Reader {
        let list: (String, Filter) async throws -> Listing
        let detail: (HistoryKey, String) async throws -> Detail

        init(list: @escaping (String, Filter) async throws -> Listing,
             detail: @escaping (HistoryKey, String) async throws -> Detail) {
            self.list = list
            self.detail = detail
        }

        init(archive: HistoryArchive) {
            self.init(list: { keyword, filter in
                try await Task.detached(priority: .utility) {
                    let sessions: [HistorySession]
                    let rows: [Row]
                    if keyword.isEmpty {
                        sessions = try archive.sessions()
                        rows = sessions.filter(filter.includes).map { Row(session: $0) }
                    } else {
                        rows = try archive.sessionHits(keyword, nodeID: filter.nodeID, provider: filter.provider,
                                                       projectDirectory: filter.project, includeAssistantSource: true)
                            .map { hit in
                                let snippet = hit.assistantSource.map {
                                    HistoryMarkdown.cached($0).excerpt(keyword)
                                } ?? hit.snippet
                                return Row(session: hit.session, hits: hit.count, snippet: snippet)
                            }
                        // 后读全部会话：两次读取之间新归档的会话不会只出现在结果里
                        sessions = try archive.sessions()
                    }
                    let openings = try archive.openings()
                    let titles = sessions.map { ($0.key, HistoryTitle.display($0.title, opening: openings[$0.key])) }
                    return Listing(allSessions: sessions, rows: rows, titles: Dictionary(uniqueKeysWithValues: titles),
                                   deviceNames: try archive.deviceNames())
                }.value
            }, detail: { key, keyword in
                try await Task.detached(priority: .utility) {
                    let snapshot = try archive.detail(for: key, keyword: keyword)
                    return Detail(messages: snapshot.messages, excerpts: snapshot.hits)
                }.value
            })
        }
    }

    enum EmptyState: Equatable { case loading, firstScan, noSessions, noResults, unavailable }

    struct Jump: Equatable {
        let sequence: Int
        var toEnd = false
        let id = UUID()
    }

    @Published var searchText = "" {
        didSet { if searchText != oldValue { requestList(debounce: true) } }
    }
    @Published var filter = Filter() {
        didSet { if filter != oldValue { requestList() } }
    }
    @Published private(set) var rows: [Row] = []
    @Published private(set) var allSessions: [HistorySession] = []
    /// `rows` 是按哪个筛选条件得出的。换了条件、新结果还没到时与 `filter` 不同
    private var listedFilter = Filter()
    private var titles: [HistoryKey: String] = [:]
    private(set) var deviceNames: [String: String] = [:]
    @Published private(set) var selected: HistoryKey?
    @Published private(set) var detail: Detail?
    @Published private(set) var detailFailed = false
    @Published private(set) var currentHit: Int?
    @Published private(set) var jump: Jump?
    @Published private(set) var keyword = ""
    @Published private(set) var unimported = 0
    @Published private var firstScanRunning: Bool
    @Published private var loaded = false
    @Published private var listFailed = false

    private let reader: Reader
    private let debounceNanoseconds: UInt64
    private var scanSubscription: AnyCancellable?
    private var requestedSelection: HistoryKey?
    private var shouldJumpToFirst = false
    private(set) var listTask: Task<Void, Never>?
    private(set) var detailTask: Task<Void, Never>?

    init(reader: Reader, scans: AnyPublisher<HistoryScanResult?, Never>? = nil,
         selection: HistoryKey? = nil, debounceNanoseconds: UInt64 = 200_000_000) {
        self.reader = reader
        self.debounceNanoseconds = debounceNanoseconds
        self.requestedSelection = selection
        firstScanRunning = scans != nil
        scanSubscription = scans?.receive(on: DispatchQueue.main).sink { [weak self] result in
            guard let self, let result else { return }
            let first = self.firstScanRunning
            // 频繁的扫描大多没有变化。@Published 赋相同的值也会重绘，所以只在变化时写入。
            if first { self.firstScanRunning = false }
            if self.unimported != result.skippedCompressedCodex { self.unimported = result.skippedCompressedCodex }
            if first || result.writes > 0 { self.refresh() }
        }
    }

    deinit {
        listTask?.cancel()
        detailTask?.cancel()
    }

    var emptyState: EmptyState? {
        guard rows.isEmpty else { return nil }
        if listFailed { return .unavailable }
        if allSessions.isEmpty, firstScanRunning { return .firstScan }
        if !loaded { return .loading }
        return allSessions.isEmpty ? .noSessions : .noResults
    }

    /// 与 `rows` 用同一组搜索和筛选条件，近期会话和历史同时更新。
    func library(recent: [AgentSession], localID: String) -> SessionLibrary {
        SessionLibrary(recent: recent, localID: localID, sessions: allSessions, rows: rows,
                       filter: listedFilter, keyword: keyword)
    }

    /// 列表底部的总数。搜索或筛选时同时给出找到的条数。
    func countText(_ library: SessionLibrary) -> String? {
        guard loaded, !listFailed, library.total > 0 else { return nil }
        let total = library.total
        let found = library.recent.count + library.history.count
        return keyword.isEmpty && listedFilter.count == 0
            ? tr("共 \(total) 条会话", "\(total) conversations")
            : tr("找到 \(found) 条，共 \(total) 条会话", "\(found) of \(total) conversations")
    }

    var selectedSession: HistorySession? { allSessions.first { $0.key == selected } }
    func title(for session: HistorySession) -> String { titles[session.key] ?? session.title }
    var hitIndex: Int? {
        guard let currentHit else { return nil }
        return detail?.hitSequences.firstIndex(of: currentHit)
    }

    func refresh() {
        requestList(debounce: searchText.trimmingCharacters(in: .whitespacesAndNewlines) != keyword)
    }

    func navigate(to key: HistoryKey) {
        // 搜索和筛选只影响左侧列表，打开的对话不必在结果里
        if allSessions.contains(where: { $0.key == key }) { select(key) }
        else {
            requestedSelection = key
            requestList()
        }
    }

    func select(_ key: HistoryKey) {
        requestedSelection = nil
        if selected != key {
            selected = key
            detail = nil
            currentHit = nil
            jump = nil
        }
        requestDetail(key, jumpToFirst: true)
    }

    func adoptChat(_ session: HistorySession, detail: Detail, replacing source: HistoryKey, follow: Bool = true) {
        guard selected == source || selected == session.key else { return }
        if session.key != source {
            filter = Filter()
        }
        searchText = ""
        keyword = ""
        listTask?.cancel()
        detailTask?.cancel()
        shouldJumpToFirst = false
        var updated = rows.filter { $0.id != session.key }
        updated.append(Row(session: session))
        rows = updated.sorted { $0.session.updatedAt > $1.session.updatedAt }
        allSessions = [session] + allSessions.filter { $0.key != session.key }
        selected = session.key
        self.detail = detail
        currentHit = nil
        jump = follow ? detail.messages.last.map { Jump(sequence: $0.id, toEnd: true) } : nil
        requestList()
    }

    func moveHit(by offset: Int) {
        guard let hitIndex, let hits = detail?.hitSequences, hits.indices.contains(hitIndex + offset) else { return }
        let seq = hits[hitIndex + offset]
        currentHit = seq
        jump = Jump(sequence: seq)
    }

    private func requestList(debounce: Bool = false) {
        listTask?.cancel()
        detailTask?.cancel()
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let filter = filter
        let delay = debounce ? debounceNanoseconds : 0
        let reader = reader
        listTask = Task { [weak self] in
            do {
                if delay > 0 { try await Task.sleep(nanoseconds: delay) }
                let listing = try await reader.list(query, filter)
                guard let self, !Task.isCancelled else { return }
                let changedQuery = self.keyword != query
                self.keyword = query
                self.listedFilter = filter
                self.titles = listing.titles
                self.deviceNames = listing.deviceNames
                self.allSessions = listing.allSessions
                self.rows = listing.rows
                self.loaded = true
                self.listFailed = false
                if let requested = self.requestedSelection, listing.allSessions.contains(where: { $0.key == requested }) {
                    self.requestedSelection = nil
                    self.select(requested)
                } else if let key = self.selected, listing.allSessions.contains(where: { $0.key == key }) {
                    self.requestDetail(key, jumpToFirst: changedQuery)
                } else {
                    self.selected = nil
                    self.detail = nil
                    self.currentHit = nil
                    self.jump = nil
                    self.shouldJumpToFirst = false
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                // 历史读不出来时，近期会话仍按新条件过滤；旧条件的历史结果不再适用
                if self.keyword != query || self.listedFilter != filter {
                    self.keyword = query
                    self.listedFilter = filter
                    self.rows = []
                    // 打开的对话也换成新词的命中，不留旧词的计数和跳转
                    if let key = self.selected { self.requestDetail(key, jumpToFirst: true) }
                }
                self.listFailed = true
            }
        }
    }

    private func requestDetail(_ key: HistoryKey, jumpToFirst: Bool) {
        detailTask?.cancel()
        shouldJumpToFirst = shouldJumpToFirst || jumpToFirst
        detailFailed = false
        let keyword = keyword
        let reader = reader
        detailTask = Task { [weak self] in
            do {
                let detail = try await reader.detail(key, keyword)
                guard let self, !Task.isCancelled else { return }
                let opening = self.detail == nil
                self.detail = detail
                let shouldJump = self.shouldJumpToFirst
                self.shouldJumpToFirst = false
                if shouldJump || !detail.hitSequences.contains(where: { $0 == self.currentHit }) {
                    self.currentHit = detail.hitSequences.first
                }
                if shouldJump, let seq = self.currentHit {
                    self.jump = Jump(sequence: seq)
                } else if opening, let last = detail.messages.last {
                    self.jump = Jump(sequence: last.id, toEnd: true)
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.detailFailed = true
            }
        }
    }
}
