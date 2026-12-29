import XCTest
@testable import ElinkAIBridge

final class JSONLinesTests: XCTestCase {
    private var file: URL!

    override func setUp() {
        file = FileManager.default.temporaryDirectory.appendingPathComponent("lines-\(UUID().uuidString).jsonl")
    }

    override func tearDown() { try? FileManager.default.removeItem(at: file) }

    private func write(_ text: String) throws { try Data(text.utf8).write(to: file) }

    func testEveryChunkSizeYieldsTheSameLines() throws {
        let text = "一二三\n\nab\n" + String(repeating: "x", count: 50) + "\nlast"
        try write(text)
        for size in 1...70 {
            var lines: [String] = [], tail: String?
            let end = try JSONLines.read(file, chunkSize: size) { line, complete in
                if complete { lines.append(String(decoding: line, as: UTF8.self)) } else { tail = String(decoding: line, as: UTF8.self) }
            }
            XCTAssertEqual(lines, ["一二三", "ab", String(repeating: "x", count: 50)], "\(size)")
            XCTAssertEqual(tail, "last", "\(size)")
            XCTAssertEqual(end, UInt64(text.utf8.count - 4), "\(size)")
        }
    }

    func testFilterAndResume() throws {
        try write("keep 1\nskip\nkeep 2")
        var lines: [String] = []
        func read(from offset: UInt64) throws -> UInt64 {
            try JSONLines.read(file, from: offset, containing: ["keep"], chunkSize: 5) { line, complete in
                if complete { lines.append(String(decoding: line, as: UTF8.self)) }
            }
        }
        let first = try read(from: 0)
        try write("keep 1\nskip\nkeep 2 done\nkeep 3\n")
        let second = try read(from: first)
        XCTAssertEqual(lines, ["keep 1", "keep 2 done", "keep 3"])
        XCTAssertEqual(try read(from: second), second)
        XCTAssertThrowsError(try JSONLines.read(file.appendingPathExtension("missing")) { _, _ in })
    }

    func testDamagedUsageLineFailsInsteadOfUndercounting() throws {
        var data = Data(#"{"type":"token_count"}"#.utf8) + Data([0x0A])
        data += Data(#"{"type":"token_count","x":""#.utf8) + Data([0xFF, 0x22, 0x7D, 0x0A])
        try data.write(to: file)
        XCTAssertThrowsError(try StatusService.codexUsageLines(of: file))
    }

    func testFastTimestampMatchesTheSystemParser() throws {
        let system = ISO8601DateFormatter()
        system.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for value in ["1970-01-01T00:00:00.000Z", "2024-02-29T23:59:59.999Z", "2026-03-01T00:00:00.001Z",
                      "2026-12-24T03:19:25.123Z", "2100-02-28T12:00:00.500Z", "2100-03-01T00:00:00.000Z"] {
            let fast = try XCTUnwrap(StatusService.utcTimestamp(value), value)
            XCTAssertEqual(fast.timeIntervalSince1970, try XCTUnwrap(system.date(from: value)).timeIntervalSince1970,
                           accuracy: 1e-6, value)
        }
        for value in ["2026-12-24T03:19:25Z", "2026-12-24T03:19:25.123+08:00", "2026-02-30T00:00:00.000Z",
                      "2026-13-01T00:00:00.000Z", "2026-12-24T24:00:00.000Z", "2026-12-2xT03:19:25.123Z", ""] {
            XCTAssertNil(StatusService.utcTimestamp(value), value)
        }
        XCTAssertNotNil(StatusService.timestamp("2026-12-24T03:19:25Z"), "其他格式仍由系统解析")
    }

    private func step(_ id: String, output: Int) -> String {
        #"{"type":"user","timestamp":"2026-12-24T03:00:00.000Z"}"# + "\n"
            + #"{"type":"assistant","timestamp":"2026-12-24T03:00:05.000Z","message":{"id":"\#(id)","model":"claude-opus-5-6","stop_reason":"end_turn","usage":{"input_tokens":10,"output_tokens":\#(output)}}}"# + "\n"
    }

    func testOpenSessionReadsAppendedStepsAndNoticesRewrites() throws {
        let scanner = SessionScanner()
        func inspect() -> SessionInspection {
            scanner.inspect(session: AgentSession(id: file.path, kind: .claude, title: "", snippet: "", model: "",
                                                  lastModified: Date()), pricing: Pricing.builtIn)
        }
        let one = step("a", output: 1), two = step("b", output: 2)
        try write(one + String(two.dropLast(30)))
        XCTAssertEqual(inspect().steps.map(\.outputTokens), [1], "半行不计入")
        try write(one + two)
        XCTAssertEqual(inspect().steps.map(\.outputTokens), [2, 1])
        XCTAssertEqual(inspect().totalStepCount, 2)
        // 换成更长的另一份内容，不能接在旧结果后面
        try write(step("c", output: 3) + step("d", output: 4) + step("e", output: 5))
        XCTAssertEqual(inspect().steps.map(\.outputTokens), [5, 4, 3])
        try write(one)
        XCTAssertEqual(inspect().steps.map(\.outputTokens), [1])
        // 前面的记录被等长改写，结尾不变
        try write(one + two)
        XCTAssertEqual(inspect().steps.map(\.outputTokens), [2, 1])
        try write(step("a", output: 7) + two)
        XCTAssertEqual(inspect().steps.map(\.outputTokens), [2, 7])
    }

    func testCodexHeaderIsReadOnceButUnfinishedHeaderIsRetried() throws {
        let root = file.deletingPathExtension()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let none = root.appendingPathComponent("none")
        let scanner = SessionScanner(claudeRoot: none, codexRoot: root, geminiRoot: none, antigravityRoots: [], grokHome: none)
        let log = root.appendingPathComponent("rollout.jsonl")
        let header = #"{"type":"session_meta","payload":{"id":"thread-1","cwd":"/work/demo"}}"#
        try Data(header.dropLast(10).utf8).write(to: log)
        XCTAssertEqual(scanner.scan(live: [], claudeCwdCounts: [:]).first?.title, "Codex")
        for _ in 0..<2 {
            try Data((header + "\n").utf8).write(to: log)
            let session = scanner.scan(live: [], claudeCwdCounts: [:]).first
            XCTAssertEqual(session?.title, "demo")
            XCTAssertEqual(session?.threadID, "thread-1")
        }
        // 同一路径换成了另一个文件
        try Data((header.replacingOccurrences(of: "thread-1", with: "thread-2-longer") + "\n").utf8)
            .write(to: log, options: .atomic)
        XCTAssertEqual(scanner.scan(live: [], claudeCwdCounts: [:]).first?.threadID, "thread-2-longer")
    }
}
