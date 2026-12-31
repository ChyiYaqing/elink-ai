import XCTest
import Security
import WorkflowProtocol
@testable import ElinkWorkflowService

final class TransportTests: XCTestCase {
    func testAnonymousEndpointRecoversFromBadPayloadsAndReplaysReceiptsAfterReconnect() throws {
        try exerciseEndpoint(try listen(), requiring: nil)
    }

    func testSignedAnonymousConnectionRequiresBothPeerSignatures() throws {
        let other = URL(fileURLWithPath: "/usr/bin/true")
        var code: SecStaticCode?
        XCTAssertEqual(SecStaticCodeCreateWithPath(other as CFURL, [], &code), errSecSuccess)
        let status = SecStaticCodeCheckValidity(try XCTUnwrap(code), [], nil)
        try XCTSkipIf(status == CSSMERR_TP_NOT_TRUSTED, "宿主无法验证系统程序签名，请在 macOS 沙箱外复核")
        let expected = try WorkflowWire.requirement(for: XCTUnwrap(Bundle.main.executableURL))
        let mismatch = try WorkflowWire.requirement(for: other)
        XCTAssertNotNil(expected.range(of: #"^cdhash H"[0-9a-f]{40}"$"#, options: .regularExpression))
        XCTAssertNotEqual(expected, mismatch)

        let listener = try listen(accepting: expected)
        try exerciseEndpoint(listener, requiring: expected)

        let rejectedClient = connect(to: try listen(accepting: mismatch), requiring: expected)
        let rejectedService = connect(to: listener, requiring: mismatch)
        for connection in [rejectedClient, rejectedService] {
            XCTAssertThrowsError(try request(.connect, on: connection)) { error in
                let failure = error as NSError
                XCTAssertEqual(failure.domain, NSCocoaErrorDomain)
                XCTAssertTrue([NSXPCConnectionInterrupted, NSXPCConnectionInvalid,
                               NSXPCConnectionCodeSigningRequirementFailure].contains(failure.code))
            }
        }
    }

    private func exerciseEndpoint(_ listener: NSXPCListener, requiring requirement: String?) throws {
        let first = connect(to: listener, requiring: requirement)
        guard case .connected = try request(.connect, on: first),
              case let .board(initial) = try request(.changes(nil), on: first) else { return XCTFail() }
        XCTAssertTrue(initial.reset)
        XCTAssertTrue(initial.runs.isEmpty)

        let key = UUID()
        guard case .receipt(nil) = try request(.receipt(key), on: first) else { return XCTFail() }
        let repo = try FileManager.default.temporaryDirectory.directory(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: repo) }
        let card = WorkflowCard(repository: repo.path, branch: "main", goal: "offline", paths: ["task.py"],
                                agents: [Seat(.codex)], planner: Seat(.agy), reviewer: Seat(.claude))
        let command = WorkflowRequest.send(key, .enqueue(card))
        guard case let .receipt(run?) = try request(command, on: first) else { return XCTFail() }
        let incompatible = Data(#"{"version":-1,"body":{"connect":{}}}"#.utf8)
        let oversized = try WorkflowWire.encode(WorkflowRequest.connect) + Data(repeating: 0x20, count: 4_194_304)
        for data in [Data(), Data("{".utf8), incompatible, oversized] {
            guard case .failed = try exchange(data, on: first) else { return XCTFail("无效消息应被拒绝") }
        }
        guard case let .receipt(known) = try request(.receipt(key), on: first) else { return XCTFail() }
        XCTAssertEqual(known, run)
        first.invalidate()

        let second = connect(to: listener, requiring: requirement)
        guard case let .receipt(replay) = try request(command, on: second),
              case let .board(page) = try request(.changes(initial.cursor), on: second) else { return XCTFail() }
        XCTAssertEqual(replay, run)
        XCTAssertFalse(page.reset)
        XCTAssertEqual(page.runs.map(\.id), [run])
        XCTAssertEqual(page.runs.map(\.phase), [.queued])
        XCTAssertEqual(page.runs.first?.card, card)
    }

    private func listen(accepting requirement: String? = nil) throws -> NSXPCListener {
        let root = try FileManager.default.temporaryDirectory.resolvingSymlinksInPath().directory(UUID().uuidString)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let endpoint = try WorkflowEndpoint(WorkflowEngine(root: root, capacity: 0))
        let listener = NSXPCListener.anonymous()
        if let requirement { listener.setConnectionCodeSigningRequirement(requirement) }
        listener.delegate = endpoint
        listener.resume()
        addTeardownBlock { withExtendedLifetime(endpoint) { listener.invalidate() } }
        return listener
    }

    private func connect(to listener: NSXPCListener, requiring requirement: String?) -> NSXPCConnection {
        let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
        if let requirement { connection.setCodeSigningRequirement(requirement) }
        connection.remoteObjectInterface = NSXPCInterface(with: WorkflowTransport.self)
        connection.resume()
        addTeardownBlock { connection.invalidate() }
        return connection
    }

    private func request(_ request: WorkflowRequest, on connection: NSXPCConnection) throws -> WorkflowReply {
        try exchange(WorkflowWire.encode(request), on: connection)
    }

    private func exchange(_ data: Data, on connection: NSXPCConnection) throws -> WorkflowReply {
        let ready = expectation(description: "XPC 回应")
        var result: Result<Data, Error>?
        let proxy = try XCTUnwrap(connection.remoteObjectProxyWithErrorHandler { error in
            result = .failure(error)
            ready.fulfill()
        } as? WorkflowTransport)
        proxy.request(data) { reply in
            result = .success(reply)
            ready.fulfill()
        }
        guard XCTWaiter.wait(for: [ready], timeout: 5) == .completed else { throw WorkflowError("XPC 回应超时") }
        return try WorkflowWire.decode(WorkflowReply.self, XCTUnwrap(result).get())
    }
}
