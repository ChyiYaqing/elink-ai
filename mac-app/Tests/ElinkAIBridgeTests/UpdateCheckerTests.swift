import Combine
import CryptoKit
import XCTest
@testable import ElinkAIBridge

final class UpdateCheckerTests: XCTestCase {
    @MainActor
    private func makeUpdateRuntime(publicKey: String = "invalid-test-key", signature: Data = Data("invalid".utf8),
                                   relaunch: @escaping (URL) throws -> Void = { _ in XCTFail("Unexpected relaunch") },
                                   archive: @escaping (OperationURLProtocol) -> Void) throws -> AppRuntime {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".app")
        let contents = root.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: root.lastPathComponent)
            try FileManager.default.removeItem(at: root)
        }
        let info = ["CFBundleIdentifier": "local.elink-ai.bridge", "CFBundleExecutable": "ElinkAIBridge",
                    UpdateInstaller.publicKeyInfoKey: publicKey]
        try PropertyListEncoder().encode(info).write(to: contents.appendingPathComponent("Info.plist"))
        let bundle = try XCTUnwrap(Bundle(url: root))
        let release = """
        [{"tag_name":"v2.0","draft":false,"prerelease":false,"html_url":"https://github.com/example",
          "assets":[{"name":"elink-ai-v2.0.zip","browser_download_url":"https://github.com/example/update.zip"},
                    {"name":"elink-ai-v2.0.zip.sig","browser_download_url":"https://github.com/example/update.sig"}]}]
        """
        let session = OperationURLProtocol.session(for: self) { stub in
            switch stub.request.url?.pathExtension {
            case "sig": stub.respond(signature)
            case "zip":
                archive(stub)
            default: stub.respond(Data(release.utf8))
            }
        }
        let cli = contents.appendingPathComponent("gh")
        try Data("#!/bin/sh\nexec /bin/sleep 5\n".utf8).write(to: cli)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        let updater = UpdateChecker(currentVersion: "1.0", session: session, defaults: defaults,
                                    bundle: bundle, githubCLI: { cli }, relaunch: relaunch)
        return makeWindowRuntime(defaults: defaults, updater: updater)
    }

    @MainActor
    func testRelaunchFailureRetriesWithoutDownloadingAgain() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = try Data(contentsOf: UpdateInstallerTests.makeArchive(version: "2.0", in: directory))
        let key = Curve25519.Signing.PrivateKey()
        let signature = try key.signature(for: archive).base64EncodedData()
        var launches: [URL] = []
        let runtime = try makeUpdateRuntime(publicKey: key.publicKey.rawRepresentation.base64EncodedString(),
                                            signature: signature, relaunch: { url in
            launches.append(url)
            throw UpdateInstallError.relaunchFailed
        }) { stub in stub.respond(archive) }
        let updater = runtime.updater
        let ops = runtime.operations
        let checked = expectation(description: "Release checked")
        let failed = expectation(description: "Relaunch failed")
        var subscriptions = Set<AnyCancellable>()
        updater.$state.filter { $0 == .updateAvailable }.first()
            .sink { _ in checked.fulfill() }.store(in: &subscriptions)
        ops.$phases.sink { phases in
            if case .failed = phases[.appUpdate] { failed.fulfill() }
        }.store(in: &subscriptions)
        updater.check()
        wait(for: [checked], timeout: 3)
        updater.installAvailableUpdate()
        wait(for: [failed], timeout: 5)
        let error = UpdateInstallError.relaunchFailed.localizedDescription
        XCTAssertEqual(updater.installState, .relaunchFailed(error))
        XCTAssertFalse(updater.isInstalling)
        XCTAssertEqual(ops.phase(for: .appUpdate), .failed(message: error, retryable: true))
        let installed = try XCTUnwrap(launches.first)
        let executable = installed.appendingPathComponent("Contents/MacOS/ElinkAIBridge")
        XCTAssertTrue(FileManager.default.fileExists(atPath: executable.path))
        updater.$installState.filter { $0 == .downloading }
            .sink { _ in XCTFail("Retry started another download") }.store(in: &subscriptions)
        defer { updater.cancelInstall() }
        ops.retry(.appUpdate)
        XCTAssertEqual(launches, [installed, installed])
        XCTAssertEqual(updater.installState, .relaunchFailed(error))
        XCTAssertNil(updater.downloadProgress)

        let rechecked = expectation(description: "Checked again before relaunch")
        updater.$state.dropFirst().filter { $0 == .updateAvailable }
            .sink { _ in rechecked.fulfill() }.store(in: &subscriptions)
        updater.check()
        wait(for: [rechecked], timeout: 3)
        XCTAssertEqual(updater.installState, .relaunchFailed(error))
    }

    @MainActor
    func testUnknownArchiveLengthShowsCancellableIndeterminateProgress() throws {
        var archive: OperationURLProtocol?
        let runtime = try makeUpdateRuntime { stub in
            archive = stub
            let response = HTTPURLResponse(url: stub.request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                           headerFields: [:])!
            XCTAssertEqual(response.expectedContentLength, NSURLSessionTransferSizeUnknown)
            stub.client?.urlProtocol(stub, didReceive: response, cacheStoragePolicy: .notAllowed)
            stub.client?.urlProtocol(stub, didLoad: Data(repeating: 1, count: 65536))
        }
        let updater = runtime.updater
        let ops = runtime.operations
        let checked = expectation(description: "Release checked")
        let downloading = expectation(description: "Indeterminate archive download")
        let failed = expectation(description: "Invalid test signature")
        var values: [Double] = []
        var subscriptions = Set<AnyCancellable>()
        updater.$state.filter { $0 == .updateAvailable }.sink { _ in checked.fulfill() }.store(in: &subscriptions)
        updater.$downloadProgress.compactMap { $0 }.sink { values.append($0) }.store(in: &subscriptions)
        ops.$phases.sink { phases in
            if case .running(_, nil, true) = phases[.appUpdate] { downloading.fulfill() }
            if case .failed = phases[.appUpdate] { failed.fulfill() }
        }.store(in: &subscriptions)
        updater.check()
        wait(for: [checked], timeout: 3)
        updater.installAvailableUpdate()
        wait(for: [downloading], timeout: 3)
        XCTAssertNil(updater.downloadProgress)
        XCTAssertEqual(ops.phase(for: .appUpdate),
                       .running(message: tr("正在下载更新…", "Downloading update…"), progress: nil, cancellable: true))
        let stub = try XCTUnwrap(archive)
        stub.client?.urlProtocolDidFinishLoading(stub)
        wait(for: [failed], timeout: 3)
        XCTAssertEqual(values, [0])
    }

    @MainActor
    func testUpdateProgressRetryAndDownloadCancellation() throws {
        let stopped = expectation(description: "Cancelled archive request")
        let started = expectation(description: "Retry started")
        var archive: OperationURLProtocol?
        let runtime = try makeUpdateRuntime { stub in
            if archive == nil {
                archive = stub
                stub.respond(Data(repeating: 1, count: 65536), total: 131072)
            } else {
                stub.stopped = { stopped.fulfill() }
                started.fulfill()
            }
        }
        let updater = runtime.updater
        let ops = runtime.operations
        ops.successAutoDismissDelay = nil
        let checked = expectation(description: "Release checked")
        let halfway = expectation(description: "Delegate reported partial progress")
        let failed = expectation(description: "Invalid test key stops installation")
        var values: [Double] = []
        var verifying = false
        var subscriptions = Set<AnyCancellable>()
        updater.$state.filter { $0 == .updateAvailable }.sink { _ in checked.fulfill() }.store(in: &subscriptions)
        updater.$downloadProgress.compactMap { $0 }.sink { value in
            values.append(value)
            if value == 0.5 { halfway.fulfill() }
        }.store(in: &subscriptions)
        ops.$phases.sink { phases in
            if case let .running(message, nil, false) = phases[.appUpdate],
               message == tr("正在校验更新…", "Verifying update…") {
                verifying = true
            }
        }.store(in: &subscriptions)
        updater.$installState.sink { state in
            if case .failed = state { failed.fulfill() }
        }.store(in: &subscriptions)
        updater.check()
        XCTAssertTrue(ops.isRunning(.appUpdate))
        wait(for: [checked], timeout: 3)
        XCTAssertTrue(updater.canInstallAvailableUpdate)
        updater.installAvailableUpdate()
        wait(for: [halfway], timeout: 3)
        guard case .running(_, 0.5, true) = ops.phase(for: .appUpdate) else {
            updater.cancelInstall()
            return XCTFail("Expected cancellable 50% download, got \(ops.phase(for: .appUpdate))")
        }
        let first = try XCTUnwrap(archive)
        first.client?.urlProtocol(first, didLoad: Data(repeating: 2, count: 65536))
        first.client?.urlProtocolDidFinishLoading(first)
        wait(for: [failed], timeout: 3)
        XCTAssertTrue(verifying)
        XCTAssertEqual(values.first, 0)
        XCTAssertEqual(values.last, 1)
        XCTAssertEqual(values, values.sorted())
        guard case .failed(_, true) = ops.phase(for: .appUpdate) else { return XCTFail() }
        ops.retry(.appUpdate)
        wait(for: [started], timeout: 3)
        let staging = try XCTUnwrap(updater.downloadDirectory)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: staging.path).isEmpty)
        ops.cancel(.appUpdate)
        wait(for: [stopped], timeout: 3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
        XCTAssertEqual(updater.installState, .idle)
        XCTAssertNil(updater.downloadProgress)
        XCTAssertEqual(ops.phase(for: .appUpdate), .idle)

        let early = updater.installAvailableUpdate()
        updater.cancelInstall()
        XCTAssertTrue(early.isCancelled)
        XCTAssertNil(updater.downloadDirectory)
        XCTAssertEqual(updater.installState, .idle)
        XCTAssertEqual(ops.phase(for: .appUpdate), .idle)

        OperationURLProtocol.start = { stub in
            stub.client?.urlProtocol(stub, didFailWithError: URLError(.notConnectedToInternet))
        }
        let fallback = expectation(description: "CLI download has no percentage")
        ops.$phases.sink { phases in
            if case .running(_, nil, true) = phases[.appUpdate] { fallback.fulfill() }
        }.store(in: &subscriptions)
        let download = updater.installAvailableUpdate()
        wait(for: [fallback], timeout: 3)
        XCTAssertEqual(updater.installState, .downloading)
        XCTAssertNil(updater.downloadProgress)
        XCTAssertEqual(ops.phase(for: .appUpdate),
                       .running(message: tr("正在下载更新…", "Downloading update…"), progress: nil, cancellable: true))
        ops.cancel(.appUpdate)
        XCTAssertTrue(download.isCancelled)
        XCTAssertNil(updater.downloadDirectory)
        XCTAssertEqual(updater.installState, .idle)
        XCTAssertEqual(ops.phase(for: .appUpdate), .idle)
    }
}
