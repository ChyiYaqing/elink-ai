import Foundation
import SQLite3
import CryptoKit
import WorkflowProtocol

func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

func encoded<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return try encoder.encode(value)
}

struct Acceptance: Codable {
    let attempt: UUID
    let baseline: Evidence
    let result: Evidence
    let review: Review
    let reviewID: UUID

    func head(for run: WorkflowRun, plan: CheckPlan) throws -> VerifiedHead {
        try plan.validate()
        guard review.passes, !baseline.failed.isEmpty, result.covers(baseline),
              let winner = run.attempts.first(where: { $0.id == attempt && $0.epoch == run.epoch && $0.passed }),
              let oid = winner.oid, oid != run.base, GitWorkspace.isOID(oid) else {
            throw WorkflowError("宿主验收或独立复审证据不完整")
        }
        let identity = Data("\(run.id)/\(run.epoch)/\(run.base)".utf8)
        let planID = try digest(identity + encoded(run.card) + encoded(plan))
        let evidence = try digest(encoded(self) + Data((planID + oid).utf8))
        return VerifiedHead(runID: run.id, epoch: run.epoch, base: run.base, candidate: oid,
                            planID: planID, evidenceDigest: evidence, reviewID: reviewID)
    }
}

struct SeatWork: Codable {
    enum Step: Codable {
        case planned, executing, answered, judged(Review, Int), retry, stopped
    }
    let index: Int
    var step: Step = .planned
}

struct Record: Codable {
    var view: WorkflowRun
    var source: VerifiedHead?
    var sourceRemote: String?
    var plan: CheckPlan?
    var delivery: DeliveryKind?
    var log: [String] = []
    var acceptance: Acceptance?
    var pendingBest: String?
    var roundWork: [UUID: SeatWork]?
    var archived: [Int: String] = [:]
    var retryReason: String?
    var binding: DeliveryBinding?
    var deliveryDeadline: Date?
    var confirmedStep: DeliveryStep?
    var intent: DeliveryIntent? {
        didSet { view.uncertainDelivery = intent != nil }
    }
    var uncertainDelivery: Bool { intent != nil }

    mutating func bind(_ target: DeliveryBinding, branch: String) {
        binding = target
        view.deliveryOptions = target.options
        view.destination = target.github.map { "github.com/\($0) · \(branch)" }
    }

    mutating func note(_ text: String) {
        view.detail = String(text.prefix(700))
        log.append("\(ISO8601DateFormatter().string(from: Date()))  [\(view.epoch).\(view.round)]  \(text.prefix(4096))")
        if log.count > 400 { log.removeFirst(log.count - 400) }
    }
}

/// 仅在引擎 actor 内访问。每次状态写入分配一个新序号，断线订阅者只需补读每张卡的最新状态。
final class WorkflowStore {
    private var db: OpaquePointer?
    private var lockFD: Int32 = -1
    private(set) var id = UUID()
    let root: URL

    init(root: URL) throws {
        self.root = root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        let file = root.physicalPath + "/workflow.sqlite"
        lockFD = open(root.appendingPathComponent("service.lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
            throw WorkflowError("工作流服务已经在运行或数据目录不可写")
        }
        try check(sqlite3_open_v2(file, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOFOLLOW, nil))
        let schema = try rows("PRAGMA user_version", [], { Int(sqlite3_column_int($0, 0)) }).first
        guard schema == 0 || schema == WorkflowWire.storageVersion else {
            throw WorkflowError("工作流数据库版本不兼容，未修改现有数据")
        }
        try exec("""
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=FULL;
            CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS runs (
                sequence INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL UNIQUE,
                activeCard TEXT UNIQUE, revision INTEGER NOT NULL, record BLOB NOT NULL
            );
            CREATE TABLE IF NOT EXISTS receipts (id TEXT PRIMARY KEY, digest TEXT NOT NULL, run TEXT NOT NULL);
            """)
        try execute("INSERT OR IGNORE INTO meta VALUES ('id', ?)", [id.uuidString])
        if schema == 0 { try exec("PRAGMA user_version=\(WorkflowWire.storageVersion)") }
        guard let value = try rows("SELECT value FROM meta WHERE key='id'", [], { UUID(uuidString: text($0, 0)) }).first,
              let value else { throw WorkflowError("无效的工作流数据库") }
        id = value
    }

    deinit {
        sqlite3_close(db)
        if lockFD >= 0 { close(lockFD) }
    }

    func load() throws -> [Record] {
        try rows("SELECT record FROM runs ORDER BY sequence", [], { try record($0) })
    }

    func page(after cursor: WorkflowCursor?, limit: Int = 10) throws -> BoardPage {
        let last = try rows("SELECT coalesce(max(sequence),0) FROM runs", [], { sqlite3_column_int64($0, 0) }).first ?? 0
        let reset = cursor?.store != id || (cursor?.sequence ?? 0) > last || (cursor?.sequence ?? 0) < 0
        let start = reset ? 0 : cursor?.sequence ?? 0
        let list = try rows("SELECT record,sequence FROM runs WHERE sequence>? ORDER BY sequence LIMIT ?",
                            [String(start), String(limit)]) { row in
            (try record(row).view, sqlite3_column_int64(row, 1))
        }
        let end = list.last?.1 ?? start
        return BoardPage(runs: list.map(\.0), cursor: WorkflowCursor(store: id, sequence: end),
                         reset: reset, more: end < last)
    }

    func receipt(_ command: UUID, digest: String? = nil) throws -> UUID? {
        try rows("SELECT digest,run FROM receipts WHERE id=?", [command.uuidString]) { row in
            if let digest, digest != text(row, 0) { throw WorkflowError("命令 ID 已用于不同请求") }
            guard let run = UUID(uuidString: text(row, 1)) else { throw WorkflowError("损坏的命令回执") }
            return run
        }.first
    }

    func save(_ item: Record, receipt: (UUID, String)? = nil, unchanged: Bool = false) throws {
        let run = item.view
        try exec("BEGIN IMMEDIATE")
        do {
            if !unchanged {
                if run.revision > 1 {
                    try execute("DELETE FROM runs WHERE id=? AND revision=?",
                                [run.id.uuidString, String(run.revision - 1)])
                    guard sqlite3_changes(db) == 1 else { throw WorkflowError("运行已更新，请刷新") }
                }
                try execute("INSERT INTO runs(id, activeCard, revision, record) VALUES (?, ?, ?, ?)",
                            [run.id.uuidString, run.phase.finished ? nil : run.card.id.uuidString, String(run.revision)],
                            blob: encoded(item))
            }
            if let (command, content) = receipt {
                try execute("INSERT INTO receipts(id,digest,run) VALUES (?, ?, ?)",
                            [command.uuidString, content, run.id.uuidString])
            }
            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }

    private func record(_ statement: OpaquePointer) throws -> Record {
        guard let bytes = sqlite3_column_blob(statement, 0) else { throw WorkflowError("任务记录缺失") }
        return try JSONDecoder().decode(Record.self, from: Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0))))
    }

    private func text(_ statement: OpaquePointer, _ index: Int32) -> String {
        String(cString: sqlite3_column_text(statement, index))
    }

    private func exec(_ sql: String) throws { try check(sqlite3_exec(db, sql, nil, nil, nil)) }

    private func check(_ result: Int32) throws {
        guard result == SQLITE_OK else { throw WorkflowError("工作流数据库错误 \(result)") }
    }

    private func execute(_ sql: String, _ values: [String?], blob: Data? = nil) throws {
        _ = try rows(sql, values, blob: blob) { _ in () }
    }

    private func rows<T>(_ sql: String, _ values: [String?], blob: Data? = nil,
                         _ body: (OpaquePointer) throws -> T) throws -> [T] {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        try check(sqlite3_prepare_v2(db, sql, -1, &stmt, nil))
        guard let stmt else { throw WorkflowError("数据库查询失败") }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, value) in values.enumerated() {
            try check(sqlite3_bind_text(stmt, Int32(i + 1), value, -1, transient))
        }
        if let blob {
            try blob.withUnsafeBytes {
                try check(sqlite3_bind_blob(stmt, Int32(values.count + 1), $0.baseAddress, Int32($0.count), transient))
            }
        }
        var result: [T] = []
        while true {
            let status = sqlite3_step(stmt)
            if status == SQLITE_DONE { return result }
            guard status == SQLITE_ROW else { throw WorkflowError("无法更新任务记录 \(status)") }
            result.append(try body(stmt))
        }
    }
}
