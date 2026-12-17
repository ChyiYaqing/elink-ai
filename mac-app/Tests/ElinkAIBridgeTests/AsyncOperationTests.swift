import Combine
import SwiftUI
import XCTest
@testable import ElinkAIBridge

final class OperationURLProtocol: URLProtocol {
    static var start: ((OperationURLProtocol) -> Void)?
    var stopped: (() -> Void)?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.start?(self) }
    override func stopLoading() { stopped?() }

    func respond(_ data: Data, total: Int? = nil) {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Length": String(total ?? data.count)])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        if total == nil { client?.urlProtocolDidFinishLoading(self) }
    }

    static func session(for test: XCTestCase, start: @escaping (OperationURLProtocol) -> Void) -> URLSession {
        self.start = start
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OperationURLProtocol.self]
        let session = URLSession(configuration: config)
        test.addTeardownBlock {
            session.invalidateAndCancel()
            self.start = nil
        }
        return session
    }
}

final class AsyncOperationTests: XCTestCase {
    func testCancellationIsIdempotentAndReentrant() {
        let op = CancellableOperation()
        var calls = 0
        op.addCleanup {
            XCTAssertTrue(op.isCancelled)
            op.cancel()
            op.addCleanup { calls += 1 }
        }
        op.addCleanup { calls += 1 }
        op.cancel()
        op.cancel()
        op.addCleanup { calls += 1 }
        XCTAssertEqual(calls, 3)
    }

    func testIsolationRetryAndScheduledDismissal() throws {
        let store = AsyncOperationStore()
        var timers: [DispatchWorkItem] = []
        store.scheduleDismiss = { delay, item in
            XCTAssertEqual(delay, 4)
            timers.append(item)
        }
        store.start(.claudeTokenValidation, message: "Claude")
        store.fail(.vpsValidation, message: "VPS")
        store.start(.appUpdate, message: "Download", progress: 0.4)
        let original = store.phases
        var retries = 0
        store.start(.deviceAutoPair, message: "Looking") { retries += 1 }
        let handle = CancellableOperation()
        store.attachHandle(handle, for: .deviceAutoPair)
        store.updateProgress(.deviceAutoPair, message: "Searching", progress: 0.5)
        XCTAssertEqual(store.phase(for: .deviceAutoPair), .running(message: "Searching", progress: 0.5, cancellable: true))
        store.start(.deviceAutoPair, message: "Restart") { retries += 1 }
        XCTAssertTrue(handle.isCancelled)
        store.fail(.deviceAutoPair, message: "Failed")
        store.retry(.deviceAutoPair)
        store.succeed(.deviceAutoPair, message: "Paired")
        store.retry(.deviceAutoPair)
        XCTAssertEqual(retries, 1)
        store.start(.deviceAutoPair, message: "Again")
        let old = try XCTUnwrap(timers.first)
        XCTAssertTrue(old.isCancelled)
        old.perform()
        XCTAssertTrue(store.isDeviceBusy)
        store.succeed(.deviceAutoPair, message: "Paired")
        try XCTUnwrap(timers.last).perform()
        store.updateProgress(.deviceAutoPair, message: "Late")
        XCTAssertEqual(store.phases, original)
        store.successAutoDismissDelay = nil
        store.succeed(.appUpdate, message: "Done")
        XCTAssertEqual(timers.count, 2)
        store.dismiss(.appUpdate)
        XCTAssertEqual(store.phase(for: .appUpdate), .idle)
    }

    private func configureDevice() {
        for key in ["elink_device_host", "elink_device_last_seen", "elink_device_connection_enabled"] {
            let value = UserDefaults.standard.object(forKey: key)
            addTeardownBlock { UserDefaults.standard.set(value, forKey: key) }
        }
        DeviceClient.isEnabled = true
        DeviceClient.lastSeenIP = "192.0.2.2"
        DeviceClient.host = "manual.local"
    }

    @MainActor
    func testCancelPairingVerificationAndRequests() {
        configureDevice()
        let started = expectation(description: "Requests started")
        let stopped = expectation(description: "Requests stopped")
        started.expectedFulfillmentCount = 6
        stopped.expectedFulfillmentCount = 6
        let session = OperationURLProtocol.session(for: self) { stub in
            stub.stopped = { stopped.fulfill() }
            started.fulfill()
        }
        let kiwi = KiwiVMMonitor(credentials: [], session: session)
        var messages: [String] = []
        let operations = [
            DeviceClient.autoPair(session: session, writeHostOnSuccess: true,
                                  progress: { messages.append($0) }) { _ in XCTFail("Late pairing") },
            DeviceClient.setMode("claude", session: session) { _ in XCTFail("Late mode") },
            DeviceClient.refresh("smart", session: session) { _ in XCTFail("Late refresh") },
            DeviceClient.setBridge("http://local", session: session) { _ in XCTFail("Late bridge") },
            UsageFetcher.validateClaudeToken("fake", session: session) { _ in XCTFail("Late token") },
            kiwi.probe(credential: .init(veid: "123", label: "Test", apiKey: "0123456789abcdef")) { _ in
                XCTFail("Late probe")
            },
        ]
        wait(for: [started], timeout: 3)
        operations.forEach { $0.cancel() }
        wait(for: [stopped], timeout: 3)
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(DeviceClient.host, "manual.local")
        XCTAssertTrue(kiwi.servers.isEmpty)
    }

    @MainActor
    func testPairingReturnsHostWithoutWritingByDefault() {
        configureDevice()
        let session = OperationURLProtocol.session(for: self) { stub in
            stub.respond(Data(#"{"device_type":"elink-agent"}"#.utf8))
        }
        let done = expectation(description: "Candidate verified")
        DeviceClient.autoPair(session: session, progress: { _ in }) { address in
            XCTAssertEqual(address, "192.0.2.2:8766")
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(DeviceClient.host, "manual.local")
    }

    @MainActor
    func testCancellationStopsEntireSubnetBatch() {
        let started = expectation(description: "First probe batch")
        let stopped = expectation(description: "All probes cancelled")
        started.expectedFulfillmentCount = 32
        stopped.expectedFulfillmentCount = 32
        let op = CancellableOperation()
        let session = OperationURLProtocol.session(for: self) { stub in
            XCTAssertFalse(op.isCancelled)
            stub.stopped = { stopped.fulfill() }
            started.fulfill()
        }
        DeviceClient.scanSubnet(local: "192.0.2.100", session: session, op: op,
                                progress: { _ in XCTAssertFalse(op.isCancelled) }) { _ in XCTFail("Late scan") }
        wait(for: [started], timeout: 3)
        op.cancel()
        wait(for: [stopped], timeout: 3)
        XCTAssertTrue(op.isCancelled)
    }

    @MainActor
    func testDeviceRetryDisabledOnlyWhileOtherDeviceOperationRuns() {
        let store = AsyncOperationStore()
        for (failed, active) in [(AsyncOperationScope.deviceAction, AsyncOperationScope.deviceAutoPair),
                                 (.deviceAutoPair, .deviceAction)] {
            store.fail(failed, message: "Offline", retry: {})
            let banner = AsyncStatusBanner(operations: store, scope: failed, theme: PanelTheme(.light))
            XCTAssertFalse(banner.isRetryDisabled)
            store.start(active, message: "Busy", handle: CancellableOperation())
            XCTAssertTrue(banner.isRetryDisabled)
            XCTAssertFalse(AsyncStatusBanner(operations: store, scope: .cloudSync,
                                             theme: PanelTheme(.light)).isRetryDisabled)
            if active == .deviceAutoPair {
                store.cancel(active)
            } else {
                store.succeed(active, message: "Done")
            }
            XCTAssertFalse(banner.isRetryDisabled)
        }
    }

    @MainActor
    func testBannerFitsOffscreen() {
        let phases: [AsyncOperationPhase] = [
            .idle, .running(message: "Please wait", cancellable: true),
            .running(message: "Downloading", progress: 0.42, cancellable: true),
            .succeeded(message: "Done"), .failed(message: "Offline", retryable: true),
        ]
        for compact in [false, true] {
            for phase in phases {
                let store = AsyncOperationStore()
                store.set(phase, for: .appUpdate)
                let view = AsyncStatusBanner(operations: store, scope: .appUpdate,
                                             theme: PanelTheme(.light), compact: compact)
                let size = NSHostingController(rootView: view).sizeThatFits(in: NSSize(width: 268, height: 120))
                XCTAssertLessThanOrEqual(size.width, 268)
                if phase == .idle { XCTAssertEqual(size.height, 0) }
                else { XCTAssertGreaterThan(size.height, 0) }
            }
        }
    }
}
