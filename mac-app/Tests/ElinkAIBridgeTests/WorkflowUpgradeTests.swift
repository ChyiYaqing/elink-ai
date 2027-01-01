import XCTest
import WorkflowProtocol
@testable import ElinkAIBridge

final class WorkflowUpgradeTests: XCTestCase {
    func testReceiptMustMatchTheCommandAndRun() throws {
        let id = UUID()
        let run = UUID()
        let command = WorkflowCommand.control(id: run, revision: 2, action: .pause)
        XCTAssertThrowsError(try WorkflowClient.confirm(command, id: id, digest: "hash") { _ in .receipt(UUID()) })
        var sent = 0
        XCTAssertThrowsError(try WorkflowClient.confirm(command, id: id, digest: "hash") { _ in
            sent += 1
            throw WorkflowError("已拒绝")
        })
        XCTAssertEqual(sent, 1)
        try WorkflowClient.confirm(command, id: id, digest: "hash") { request in
            if case .send = request { throw WorkflowLink.Interrupted() }
            guard case let .receipt(requestID, hash) = request else { throw CancellationError() }
            XCTAssertEqual(requestID, id)
            XCTAssertEqual(hash, "hash")
            return .receipt(run)
        }
    }

    func testCannotReplaceWhileServiceIsBusy() {
        var swapped = false
        XCTAssertThrowsError(try WorkflowUpgrade.coordinate(stop: { throw CancellationError() },
                                                            swap: { swapped = true }, start: { XCTFail() }))
        XCTAssertFalse(swapped)
    }

    func testRegistrationFailureRestoresOldPackage() {
        var actions: [String] = []
        XCTAssertThrowsError(try WorkflowUpgrade.coordinate(stop: { actions.append("stop") },
                                                            swap: { actions.append("swap") },
                                                            start: {
            actions.append("start")
            if actions.count == 3 { throw CancellationError() }
        }, undoStart: { actions.append("unregister") }))
        XCTAssertEqual(actions, ["stop", "swap", "start", "unregister", "swap", "start"])
    }

    func testFailureToRollBackRetainsStagedApp() {
        var swaps = 0
        XCTAssertThrowsError(try WorkflowUpgrade.coordinate(stop: {}, swap: {
            swaps += 1
            if swaps == 2 { throw CancellationError() }
        }, start: { throw WorkflowLink.invalid })) { error in
            XCTAssertTrue(error is WorkflowUpgrade.RollbackFailed)
        }
        XCTAssertEqual(swaps, 2)
    }
}
