import XCTest
@testable import ElinkAIBridge

final class CloudSyncTests: XCTestCase {
    private let session = CloudSession(email: "fixture@gmail.com", token: "token", secret: .generate(timezone: "UTC"))

    override func tearDown() {
        CloudAPIStub.handler = nil
        super.tearDown()
    }

    private func store(_ nodeID: String) -> UsageStore {
        let store = UsageStore(path: ":memory:")
        store.configureClusterStorage(nodeID: nodeID, nodeName: nodeID, aggregationEnabled: true)
        return store
    }

    private func sync(_ store: UsageStore,
                      reply: @escaping (Int64, [CloudRecord]) throws -> CloudPage) -> CloudSync {
        struct Upload: Decodable {
            let cursor: Int64
            let records: [CloudRecord]
        }
        struct Response: Encodable {
            let cursor: Int64
            let records: [CloudRecord]
            let has_more: Bool
        }
        CloudAPIStub.handler = { request in
            let body = try CloudAPIStub.rawBody(request)
            XCTAssertLessThanOrEqual(body.count, 1_048_576)
            let upload = try JSONDecoder().decode(Upload.self, from: body)
            XCTAssertLessThanOrEqual(upload.records.count, 256)
            let page = try reply(upload.cursor, upload.records)
            let response = Response(cursor: page.cursor, records: page.records, has_more: page.hasMore)
            return (200, String(decoding: try JSONEncoder().encode(response), as: UTF8.self))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CloudAPIStub.self]
        return CloudSync(store: store, api: CloudAPI(session: URLSession(configuration: configuration)))
    }

    func testTwoClientsRecoverLiveAndCompleteUsageAcrossPagesWithoutEcho() async throws {
        let a = store("a")
        let day = "2026-12-14"
        a.record(day: day, provider: "claude", models: ["opus": 12], expectedBucketTimeZone: nil)
        a.recordHourly(day: day, provider: "claude", hours: [9: ["opus": 12]], expectedBucketTimeZone: nil)
        a.recordModelCategories(day: day, provider: "claude", usage: ["opus": ["input": 12]],
                                expectedBucketTimeZone: nil)
        let status = ClusterLiveStatus(nodeID: "a", nodeName: "Mac", observedAt: Date(timeIntervalSince1970: 1_797_218_476.123),
                                       claude: AgentStatus(), codex: AgentStatus(), gemini: AgentStatus())
        var uploaded: [CloudRecord] = []
        let sender = sync(a) { cursor, records in
            XCTAssertEqual(cursor, 0)
            uploaded = records
            return CloudPage(cursor: 7, records: records, hasMore: false)
        }
        let echoed = try await sender.run(session: session, epoch: a.clusterDataEpoch(), live: status)
        XCTAssertTrue(echoed.isEmpty)
        XCTAssertEqual(uploaded.count, 2)
        let cipher = try AccountCrypto.RecordCipher(session.secret)
        let live = try XCTUnwrap(uploaded.first { $0.recordID == cipher.recordID(.live(node: "a")) })
        XCTAssertEqual(live.revision, 1_797_218_476_123)
        let usage = try XCTUnwrap(uploaded.first {
            $0.recordID == cipher.recordID(.usage(node: "a", day: day, provider: "claude"))
        })
        let usageJSON = try cipher.open(usage.sealed, recordID: usage.recordID, revision: usage.revision)
        let snapshotJSON = try XCTUnwrap((JSONSerialization.jsonObject(with: usageJSON) as? NSDictionary)?
            .value(forKeyPath: "usage.snapshot.key.originNodeID") as? String)
        XCTAssertEqual(snapshotJSON, "a")
        let liveJSON = try cipher.open(live.sealed, recordID: live.recordID, revision: live.revision)
        let observed = try XCTUnwrap((JSONSerialization.jsonObject(with: liveJSON) as? NSDictionary)?
            .value(forKeyPath: "live.status.observedAt") as? Double)
        XCTAssertEqual(observed, 1_797_218_476.123, accuracy: 0.000_001)

        let b = store("b")
        let receiver = sync(b) { cursor, records in
            XCTAssertTrue(records.isEmpty)
            if cursor == 0 { return CloudPage(cursor: 4, records: [live], hasMore: true) }
            XCTAssertEqual(cursor, 4)
            return CloudPage(cursor: 7, records: [usage], hasMore: false)
        }
        let received = try await receiver.run(session: session, epoch: b.clusterDataEpoch(), live: nil)
        XCTAssertEqual(received, [status])
        let pending = try b.cloudPending(ifEpoch: b.clusterDataEpoch())
        XCTAssertEqual(pending.cursor, 7)
        XCTAssertTrue(pending.descriptors.isEmpty)
        let keys = a.clusterManifest().map(\.key)
        let snapshot = try XCTUnwrap(b.clusterSnapshots(keys: keys).first)
        XCTAssertEqual(snapshot.models, ["opus": 12])
        XCTAssertEqual(snapshot.hours, ["9": ["opus": 12]])
        XCTAssertEqual(snapshot.categories, ["opus": ["input": 12]])
    }

    func testLostReplyAndConcurrentEditRetryLatestRevision() async throws {
        let a = store("a")
        func record(_ value: Int) {
            a.record(day: "2026-12-14", provider: "codex", models: ["gpt": value], expectedBucketTimeZone: nil)
        }
        record(1)
        let epoch = a.clusterDataEpoch()
        var calls = 0
        let client = sync(a) { cursor, records in
            calls += 1
            let item = try XCTUnwrap(records.first)
            XCTAssertEqual(item.revision, calls < 3 ? 1 : 2)
            XCTAssertEqual(cursor, calls < 3 ? 0 : 1)
            if calls == 1 { throw URLError(.networkConnectionLost) }
            if calls == 2 { record(2) }
            return CloudPage(cursor: item.revision, records: records, hasMore: false)
        }
        do {
            _ = try await client.run(session: session, epoch: epoch, live: nil)
            XCTFail("Lost reply must not acknowledge changes")
        } catch {
            XCTAssertEqual(error as? CloudAPIError, .unavailable)
        }
        XCTAssertEqual(try a.cloudPending(ifEpoch: epoch).cursor, 0)
        _ = try await client.run(session: session, epoch: epoch, live: nil)
        XCTAssertEqual(try a.cloudPending(ifEpoch: epoch).descriptors.map(\.revision), [2])
        _ = try await client.run(session: session, epoch: epoch, live: nil)
        XCTAssertTrue(try a.cloudPending(ifEpoch: epoch).descriptors.isEmpty)
        XCTAssertEqual(calls, 3)
    }

    func testRejectsTamperingMismatchedPayloadAndStalledPageBeforeCommit() async throws {
        let a = store("a")
        let cipher = try AccountCrypto.RecordCipher(session.secret)
        func record(node: String, tokens: Int = 1) throws -> CloudRecord {
            let key = ClusterSnapshotKey(originNodeID: node, day: "2026-12-14", provider: "codex")
            let snapshot = ClusterUsageSnapshot(key: key, revision: 1, observedAt: Date(), models: ["gpt": tokens])
            let id = cipher.recordID(.usage(node: "b", day: key.day, provider: key.provider))
            let bytes = try ClusterCrypto.encoder.encode(["usage": ["snapshot": snapshot]])
            return CloudRecord(recordID: id, revision: 1, sealed: try cipher.seal(bytes, recordID: id, revision: 1))
        }
        let valid = try record(node: "b")
        let changed = CloudRecord(recordID: valid.recordID, revision: 2, sealed: valid.sealed)
        let pages = [
            CloudPage(cursor: 2, records: [valid, changed], hasMore: false),
            CloudPage(cursor: 1, records: [try record(node: "c")], hasMore: false),
            CloudPage(cursor: 1, records: [try record(node: "b", tokens: -1)], hasMore: false),
            CloudPage(cursor: 0, records: [valid], hasMore: false),
            CloudPage(cursor: 0, records: [], hasMore: true),
        ]
        for page in pages {
            var requests = 0
            let client = sync(a) { _, _ in
                requests += 1
                guard requests == 1 else { throw URLError(.badServerResponse) }
                return page
            }
            do {
                _ = try await client.run(session: session, epoch: a.clusterDataEpoch(), live: nil)
                XCTFail("Invalid page must fail")
            } catch {
                XCTAssertEqual(error as? CloudAPIError, .invalidResponse)
            }
            XCTAssertEqual(try a.cloudPending(ifEpoch: a.clusterDataEpoch()).cursor, 0)
            XCTAssertTrue(a.clusterManifest().isEmpty)
        }
    }

    func testCountAndJSONByteLimitsSplitMigrationWithoutDroppingSnapshots() async throws {
        let a = store("a")
        let epoch = a.clusterDataEpoch()
        let snapshots = (0..<280).map { index in
            let node = String(format: "peer-%03d", index)
            let key = ClusterSnapshotKey(originNodeID: node, day: "2026-12-14", provider: "gemini")
            let model = index < 256 ? "flash" : String(repeating: "x", count: 52_000)
            return ClusterUsageSnapshot(key: key, revision: 1, observedAt: Date(), models: [model: 1])
        }
        XCTAssertEqual(a.mergeClusterSnapshots(snapshots, ifEpoch: epoch)?.count, snapshots.count)
        var batches: [Int] = []
        var uploaded = Set<String>()
        let client = sync(a) { cursor, records in
            batches.append(records.count)
            for item in records { XCTAssertTrue(uploaded.insert(item.recordID).inserted) }
            return CloudPage(cursor: cursor, records: [], hasMore: false)
        }
        _ = try await client.run(session: session, epoch: epoch, live: nil)
        XCTAssertEqual(batches.first, 256)
        XCTAssertGreaterThanOrEqual(batches.count, 3)
        XCTAssertEqual(uploaded.count, snapshots.count)
        XCTAssertTrue(try a.cloudPending(ifEpoch: epoch).descriptors.isEmpty)
    }

    func testResponseFromPreviousAccountCannotAdvanceCursorOrAcknowledgeLocalUsage() async throws {
        let a = store("a")
        let epoch = a.clusterDataEpoch()
        a.record(day: "2026-12-14", provider: "codex", models: ["gpt": 7], expectedBucketTimeZone: nil)
        let client = sync(a) { _, records in
            try a.saveCloudCredentials(Data("new".utf8), resetRemote: true, resetProgress: true)
            return CloudPage(cursor: 8, records: records, hasMore: false)
        }
        do {
            _ = try await client.run(session: session, epoch: epoch, live: nil)
            XCTFail("Old account response was accepted")
        } catch {
            XCTAssertNotEqual(a.clusterDataEpoch(), epoch)
        }
        let pending = try a.cloudPending(ifEpoch: a.clusterDataEpoch())
        XCTAssertEqual(pending.cursor, 0)
        XCTAssertEqual(pending.descriptors.count, 1)
    }

    func testRelaunchResumesAfterLastCommittedPageWhenSecondRequestFails() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        defer { try? FileManager.default.removeItem(atPath: path) }
        do {
            let store = UsageStore(path: path)
            store.configureClusterStorage(nodeID: "a", nodeName: "Mac", aggregationEnabled: true)
            store.record(day: "2026-12-14", provider: "codex", models: ["gpt": 7], expectedBucketTimeZone: nil)
            let client = sync(store) { cursor, records in
                if cursor == 0 {
                    XCTAssertEqual(records.count, 1)
                    return CloudPage(cursor: 9, records: records, hasMore: true)
                }
                XCTAssertEqual(cursor, 9)
                XCTAssertTrue(records.isEmpty)
                throw URLError(.networkConnectionLost)
            }
            do {
                _ = try await client.run(session: session, epoch: store.clusterDataEpoch(), live: nil)
                XCTFail("Second page should fail")
            } catch {
                XCTAssertEqual(error as? CloudAPIError, .unavailable)
            }
        }
        let reopened = UsageStore(path: path)
        reopened.configureClusterStorage(nodeID: "a", nodeName: "Mac", aggregationEnabled: true)
        let client = sync(reopened) { cursor, records in
            XCTAssertEqual(cursor, 9)
            XCTAssertTrue(records.isEmpty)
            return CloudPage(cursor: cursor, records: [], hasMore: false)
        }
        _ = try await client.run(session: session, epoch: reopened.clusterDataEpoch(), live: nil)
        XCTAssertEqual(reopened.clusterManifest().count, 1)
    }

    func testOversizeRecordIsNotAcknowledgedOrSent() async throws {
        let a = store("a")
        let epoch = a.clusterDataEpoch()
        a.record(day: "2026-12-14", provider: "codex", models: [String(repeating: "x", count: 65_536): 1],
                 expectedBucketTimeZone: nil)
        let client = sync(a) { _, _ in
            XCTFail("Oversize record escaped to the network")
            throw URLError(.badURL)
        }
        do {
            _ = try await client.run(session: session, epoch: epoch, live: nil)
            XCTFail("Oversize record accepted")
        } catch {
            XCTAssertEqual(error as? CloudAPIError, .quotaExceeded)
        }
        XCTAssertEqual(try a.cloudPending(ifEpoch: epoch).descriptors.count, 1)
    }
}
