import XCTest
@testable import ElinkAIBridge

final class CloudSyncTests: XCTestCase {
    private let session = CloudSession(email: "fixture@gmail.com", token: "token", secret: .generate(timezone: "UTC"))

    private enum Rejection: Int, Error {
        case invalidCursor = 400, revoked = 401, missingRoute = 404, quota = 413
    }

    override func tearDown() {
        CloudAPIStub.handler = nil
        super.tearDown()
    }

    private func store(_ nodeID: String) -> UsageStore {
        let store = UsageStore(path: ":memory:")
        store.configureClusterStorage(nodeID: nodeID, nodeName: nodeID, aggregationEnabled: true)
        // 服务器同步默认打开，单独在 SSHServerSyncTests 里测
        XCTAssertNoThrow(try store.setCloudServerSyncEnabled(false))
        return store
    }

    private func sync(_ store: UsageStore, supportsSessions: Bool = true, supportsHistory: Bool = false,
                      inspectStreams: (([String]?) -> Void)? = nil,
                      reply: @escaping (Int64, [CloudRecord]) throws -> CloudPage) -> CloudSync {
        struct Upload: Decodable {
            let streams: [String]?
            let cursor: Int64
            let records: [CloudRecord]
        }
        struct Response: Encodable {
            let supported_streams: [String]?
            let cursor: Int64
            let records: [CloudRecord]
            let has_more: Bool
        }
        CloudAPIStub.handler = { request in
            let body = try CloudAPIStub.rawBody(request)
            XCTAssertLessThanOrEqual(body.count, 1_048_576)
            let upload = try JSONDecoder().decode(Upload.self, from: body)
            XCTAssertLessThanOrEqual(upload.records.count, 256)
            inspectStreams?(upload.streams)
            let tagged = upload.records.contains { $0.stream != nil }
            XCTAssertEqual(request.url?.path, tagged ? "/v1/sync/streams" : "/v1/sync")
            if tagged {
                let stream = upload.records.first?.stream
                XCTAssertTrue(stream == "sessions" ? supportsSessions : stream == "history" && supportsHistory)
                XCTAssertTrue(upload.records.allSatisfy { $0.stream == stream })
            }
            let page: CloudPage
            do {
                page = try reply(upload.cursor, upload.records)
            } catch let rejection as Rejection {
                let body = rejection == .invalidCursor ? #"{"error":"invalid_request","field":"cursor"}"# : ""
                return (rejection.rawValue, body)
            }
            let capabilities = (supportsSessions ? ["sessions"] : []) + (supportsHistory ? ["history"] : [])
            let advertised = !capabilities.isEmpty && upload.streams != nil
            let response = Response(supported_streams: advertised ? (page.supportedStreams ?? capabilities) : nil,
                                    cursor: page.cursor, records: page.records, has_more: page.hasMore)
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
        let sender = sync(a, supportsSessions: false) { cursor, records in
            XCTAssertEqual(cursor, 0)
            uploaded = records
            return CloudPage(cursor: 7, records: records, hasMore: false)
        }
        let echoed = try await sender.run(session: session, epoch: a.clusterDataEpoch(), live: status)
        XCTAssertTrue(echoed.live.isEmpty)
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
        XCTAssertEqual(received.live, [status])
        let pending = try b.cloudPending(ifEpoch: b.clusterDataEpoch())
        XCTAssertEqual(pending.cursor, 7)
        XCTAssertTrue(pending.descriptors.isEmpty)
        let keys = a.clusterManifest().map(\.key)
        let snapshot = try XCTUnwrap(b.clusterSnapshots(keys: keys).first)
        XCTAssertEqual(snapshot.models, ["opus": 12])
        XCTAssertEqual(snapshot.hours, ["9": ["opus": 12]])
        XCTAssertEqual(snapshot.categories, ["opus": ["input": 12]])
    }

    func testOversizeGrokUsageIsDroppedWithoutLosingOtherQuota() async throws {
        let store = store("a")
        var local = BridgeSnapshot()
        local.claude.weekly = UsageWindow(percent: 40)
        local.grok.modelUsageToday = [ModelUsage(model: String(repeating: "m", count: 70_000), tokens: 1)]
        local.grokDays = ["2026-12-24": Dictionary(uniqueKeysWithValues: (0..<2000).map {
            ("model-\($0)", GrokUsage.DayUsage(tokens: 1, cost: 1))
        })]
        let cipher = try AccountCrypto.RecordCipher(session.secret)
        var sent: [ClusterLiveStatus] = []
        let sync = sync(store) { cursor, records in
            for record in records {
                let data = try cipher.open(record.sealed, recordID: record.recordID, revision: record.revision)
                if case .live(let status) = try ClusterCrypto.decoder.decode(CloudSync.Payload.self, from: data) {
                    sent.append(status)
                }
            }
            return CloudPage(cursor: cursor, records: [], hasMore: false)
        }
        _ = try await sync.run(session: session, epoch: store.clusterDataEpoch(), live: ClusterLiveStatus(
            nodeID: "a", nodeName: "Mac", observedAt: Date(), local: local))
        XCTAssertEqual(sent.map(\.claude.weekly.percent), [40])
        XCTAssertNil(sent.first?.grok)
        XCTAssertNil(sent.first?.grokDays)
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
            let old = ClusterCredentials(nodeID: "a", nodeName: "Mac")
            var next = old
            next.cloud = .active(self.session)
            try a.saveCloudCredentials(next, replacing: old)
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
            let live = ClusterLiveStatus(nodeID: "b", nodeName: "Mini", observedAt: Date(),
                                         claude: AgentStatus(), codex: AgentStatus())
            let cipher = try AccountCrypto.RecordCipher(session.secret)
            let id = cipher.recordID(.live(node: "b"))
            let revision = Int64((live.observedAt.timeIntervalSince1970 * 1000).rounded())
            let bytes = try ClusterCrypto.encoder.encode(["live": ["status": live]])
            let remote = CloudRecord(recordID: id, revision: revision,
                                     sealed: try cipher.seal(bytes, recordID: id, revision: revision))
            let client = sync(store) { cursor, records in
                if cursor == 0 {
                    XCTAssertEqual(records.count, 1)
                    return CloudPage(cursor: 9, records: records + [remote], hasMore: true)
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
        XCTAssertEqual(reopened.cloudLiveStatuses()["b"]?.nodeName, "Mini")
        let client = sync(reopened) { cursor, records in
            XCTAssertEqual(cursor, 9)
            XCTAssertTrue(records.isEmpty)
            return CloudPage(cursor: cursor, records: [], hasMore: false)
        }
        _ = try await client.run(session: session, epoch: reopened.clusterDataEpoch(), live: nil)
        XCTAssertEqual(reopened.clusterManifest().count, 1)
    }

    func testInvalidCursorAfterServerRollbackResendsAllHistoryOnlyOnce() async throws {
        for rejectRetry in [false, true] {
            let a = store("a")
            let epoch = a.clusterDataEpoch()
            a.record(day: "2026-12-14", provider: "codex", models: ["gpt": 7], expectedBucketTimeZone: nil)
            try a.applyCloudPage(cursor: 12, snapshots: [], live: [], acknowledged: a.clusterManifest(), ifEpoch: epoch)
            var cursors: [Int64] = []
            let client = sync(a) { cursor, records in
                cursors.append(cursor)
                if cursors.count == 1 {
                    XCTAssertTrue(records.isEmpty)
                    throw Rejection.invalidCursor
                }
                guard cursors.count == 2 else { throw URLError(.badServerResponse) }
                XCTAssertEqual(records.count, 1)
                if rejectRetry { throw Rejection.invalidCursor }
                return CloudPage(cursor: 1, records: records, hasMore: false)
            }
            do {
                _ = try await client.run(session: session, epoch: epoch, live: nil)
                XCTAssertFalse(rejectRetry)
            } catch {
                XCTAssertTrue(rejectRetry)
                XCTAssertEqual(error as? CloudAPIError, .invalidCursor)
            }
            XCTAssertEqual(cursors, [12, 0])
            let pending = try a.cloudPending(ifEpoch: epoch)
            XCTAssertEqual(pending.cursor, rejectRetry ? 0 : 1)
            XCTAssertEqual(pending.descriptors.count, rejectRetry ? 1 : 0)
        }
    }

    func testOversizeRecordDoesNotBlockValidUploadsOrSubsequentRevocation() async throws {
        let a = store("a")
        let epoch = a.clusterDataEpoch()
        a.record(day: "2026-12-14", provider: "codex", models: [String(repeating: "x", count: 65_536): 1],
                 expectedBucketTimeZone: nil)
        a.record(day: "2026-12-15", provider: "codex", models: ["gpt": 7], expectedBucketTimeZone: nil)
        let client = sync(a) { cursor, records in
            if cursor == 0 {
                XCTAssertEqual(records.count, 1)
                return CloudPage(cursor: 5, records: records, hasMore: false)
            }
            XCTAssertEqual(cursor, 5)
            XCTAssertTrue(records.isEmpty)
            throw Rejection.revoked
        }
        for expected in [CloudAPIError.quotaExceeded, .unauthorized] {
            do {
                _ = try await client.run(session: session, epoch: epoch, live: nil)
                XCTFail("Expected \(expected)")
            } catch {
                XCTAssertEqual(error as? CloudAPIError, expected)
            }
            let pending = try a.cloudPending(ifEpoch: epoch)
            XCTAssertEqual(pending.cursor, 5)
            XCTAssertEqual(pending.descriptors.map(\.key.day), ["2026-12-14"])
        }
    }

    func testQuotaRejectionsPullOnceAndKeepOnlyRejectedBatchesPending() async throws {
        let snapshots = (0..<257).map { index in
            let key = ClusterSnapshotKey(originNodeID: String(format: "peer-%03d", index),
                                         day: "2026-12-14", provider: "codex")
            return ClusterUsageSnapshot(key: key, revision: 1, observedAt: Date(), models: ["gpt": 1])
        }
        for rejectedSizes in [[256, 1], [256], [1]] {
            let a = store("a")
            let epoch = a.clusterDataEpoch()
            XCTAssertEqual(a.mergeClusterSnapshots(snapshots, ifEpoch: epoch)?.count, snapshots.count)
            var counts: [Int] = []
            let client = sync(a) { cursor, records in
                counts.append(records.count)
                if rejectedSizes.contains(records.count) { throw Rejection.quota }
                return CloudPage(cursor: cursor + Int64(records.count), records: records, hasMore: false)
            }
            do {
                _ = try await client.run(session: session, epoch: epoch, live: nil)
                XCTFail("Expected quota error even after a later successful upload")
            } catch {
                XCTAssertEqual(error as? CloudAPIError, .quotaExceeded)
            }
            XCTAssertEqual(counts, rejectedSizes.contains(256) ? [256, 0, 1] : [256, 1])
            let pending = try a.cloudPending(ifEpoch: epoch)
            XCTAssertEqual(pending.descriptors.count, rejectedSizes.reduce(0, +))
            XCTAssertEqual(pending.cursor, Int64(snapshots.count - pending.descriptors.count))

            var retries: [Int] = []
            let retry = sync(a) { cursor, records in
                retries.append(records.count)
                return CloudPage(cursor: cursor + Int64(records.count), records: records, hasMore: false)
            }
            _ = try await retry.run(session: session, epoch: epoch, live: nil)
            XCTAssertEqual(retries, rejectedSizes)
            XCTAssertTrue(try a.cloudPending(ifEpoch: epoch).descriptors.isEmpty)
        }
    }

    func testInvalidLocalPayloadAndRejectedBatchStillPullRemoteChanges() async throws {
        let peer = store("b")
        peer.record(day: "2026-12-14", provider: "claude", models: ["opus": 11], expectedBucketTimeZone: nil)
        peer.record(day: "2026-12-15", provider: "claude", models: ["opus": 12], expectedBucketTimeZone: nil)
        var incoming: [CloudRecord] = []
        let sender = sync(peer) { _, records in
            incoming = records
            return CloudPage(cursor: 2, records: records, hasMore: false)
        }
        _ = try await sender.run(session: session, epoch: peer.clusterDataEpoch(), live: nil)
        for invalid in [true, false] {
            let a = store("a")
            let epoch = a.clusterDataEpoch()
            a.record(day: "2026-12-14", provider: "codex", models: ["gpt": invalid ? Int.max : 7],
                     expectedBucketTimeZone: nil)
            var counts: [Int] = []
            let client = sync(a) { cursor, records in
                counts.append(records.count)
                if !records.isEmpty { throw Rejection.quota }
                if cursor == 0 { return CloudPage(cursor: 1, records: Array(incoming.prefix(1)), hasMore: true) }
                XCTAssertEqual(cursor, 1)
                return CloudPage(cursor: 2, records: Array(incoming.dropFirst()), hasMore: false)
            }
            do {
                _ = try await client.run(session: session, epoch: epoch, live: nil)
                XCTFail("Expected a deferred upload error")
            } catch {
                XCTAssertEqual(error as? CloudAPIError, invalid ? .invalidResponse : .quotaExceeded)
            }
            XCTAssertEqual(counts, invalid ? [0, 0] : [1, 0, 0])
            let pending = try a.cloudPending(ifEpoch: epoch)
            XCTAssertEqual(pending.cursor, 2)
            XCTAssertEqual(pending.descriptors.map(\.key.originNodeID), ["a"])
            XCTAssertEqual(a.clusterUsage(provider: "claude", since: "2026-12-14").map(\.tokens).sorted(), [11, 12])
        }
    }
}

extension CloudSyncTests {
    private func status(_ now: Date) -> ClusterLiveStatus {
        ClusterLiveStatus(nodeID: "a", nodeName: "Studio@home", observedAt: now,
                          claude: AgentStatus(), codex: AgentStatus())
    }

    private func agent(_ id: String, at date: Date, live: Bool = false) -> AgentSession {
        AgentSession(id: id, kind: .codex, title: "title", snippet: "snippet", model: "model",
                     lastModified: date, prompt: "prompt", isLive: live, lastActivity: date,
                     metrics: SessionMetrics(totalTokens: 123), projectDirectory: "/project")
    }

    func testSessionSlotsPrioritizeLiveThenActivityAndKeepOnlyNewestTranscriptThatFits() throws {
        let now = Date()
        var recent = (0..<15).map { agent(String($0), at: now.addingTimeInterval(-Double($0))) }
        var active = agent("live", at: now.addingTimeInterval(-100_000), live: true)
        active.transcript = (0..<40).map {
            TranscriptEntry(id: String($0), role: .assistant, title: "", text: String(repeating: "你好\n", count: 2000),
                            detail: "local only")
        }
        recent.append(active)
        let slots = try ClusterSessionSnapshot.slots(recent, live: status(now), previous: [:])
        XCTAssertEqual(slots.count, 12)
        XCTAssertEqual(slots.compactMap { $0.snapshot.session?.id }, ["live"] + (0..<11).map(String.init))
        let snapshot = slots[0].snapshot
        let tail = try XCTUnwrap(snapshot.session?.transcript)
        XCTAssertFalse(tail.isEmpty)
        XCTAssertLessThan(tail.count, active.transcript.count)
        XCTAssertEqual(tail.map(\.id), active.transcript.suffix(tail.count).map(\.id))
        XCTAssertEqual(tail.last?.text.unicodeScalars.count, 2048)
        XCTAssertTrue(tail.allSatisfy { $0.detail == nil }, "工具的完整参数和输出只留在本机")
        let cipher = try AccountCrypto.RecordCipher(session.secret)
        let record = try CloudSync.Payload.session(snapshot: snapshot).seal(cipher)
        XCTAssertLessThanOrEqual(try XCTUnwrap(Data(base64Encoded: record.sealed)).count, 32 * 1024)
        var expired = agent("expired", at: now)
        expired.lastActivity = now.addingTimeInterval(-86_401)
        let empty = try ClusterSessionSnapshot.slots([expired], live: status(now), previous: [:])
        XCTAssertTrue(empty.allSatisfy { $0.snapshot.session == nil })
    }

    func testSessionWaitingForTheUserKeepsASyncSlot() throws {
        let now = Date()
        var sessions = (0..<20).map { agent(String($0), at: now.addingTimeInterval(-Double($0)), live: true) }
        sessions[19].turn = .needsYou
        let slots = try ClusterSessionSnapshot.slots(sessions, live: status(now), previous: [:])
        XCTAssertTrue(slots.contains { $0.snapshot.session?.id == "19" })
    }

    func testSyncedTurnFromOtherVersionsIsTreatedAsUnrecorded() throws {
        var source = agent("/s", at: Date(), live: true)
        source.turn = .working
        let snapshot = try ClusterSessionSnapshot.slots([source], live: status(Date()), previous: [:])[0].snapshot
        let json = try XCTUnwrap(String(data: ClusterCrypto.encoder.encode(snapshot), encoding: .utf8))
        let field = #""turn":"working""#
        XCTAssertTrue(json.contains(field))
        for (replacement, expected) in [(field, SessionTurn.working), (#""turn":"future""#, nil), (#""x":0"#, nil)]
            as [(String, SessionTurn?)] {
            let data = Data(json.replacingOccurrences(of: field, with: replacement).utf8)
            let decoded = try ClusterCrypto.decoder.decode(ClusterSessionSnapshot.self, from: data)
            XCTAssertEqual(ClusterSessionSnapshot.roots([decoded]).map(\.turn), [expected], replacement)
        }
    }

    func testSessionsDefaultOffEvenWithLocalHistory() async throws {
        let a = store("a")
        let now = Date()
        let cipher = try AccountCrypto.RecordCipher(session.secret)
        var markers = 0
        let client = sync(a) { cursor, records in
            for record in records where record.stream != nil {
                let data = try cipher.open(record.sealed, recordID: record.recordID, revision: record.revision)
                guard case .session(let snapshot) = try ClusterCrypto.decoder.decode(CloudSync.Payload.self, from: data)
                else { throw CloudAPIError.invalidResponse }
                XCTAssertNil(snapshot.session)
                markers += 1
            }
            return CloudPage(cursor: cursor, records: [], hasMore: false)
        }
        for _ in 0..<2 {
            _ = try await client.run(session: session, epoch: a.clusterDataEpoch(), live: status(now),
                                     sessions: [agent("private", at: now)])
        }
        XCTAssertEqual(markers, ClusterSessionSnapshot.slotCount)
    }

    func testOldServerGetsOnlyLiveAndUsageEvenWhenOptedIn() async throws {
        let a = store("a")
        try a.setCloudSessionSyncEnabled(true)
        let epoch = a.clusterDataEpoch()
        a.record(day: "2026-12-14", provider: "claude", models: ["opus": 12], expectedBucketTimeZone: nil)
        let now = Date()
        let client = sync(a, supportsSessions: false, inspectStreams: { XCTAssertEqual($0, ["sessions"]) }) {
            cursor, records in
            XCTAssertEqual(records.count, 2)
            XCTAssertTrue(records.allSatisfy { $0.stream == nil })
            return CloudPage(cursor: cursor + 2, records: records, hasMore: false)
        }
        _ = try await client.run(session: session, epoch: epoch, live: status(now), sessions: [agent("one", at: now)])
        let pending = try a.cloudPending(ifEpoch: epoch)
        XCTAssertTrue(pending.descriptors.isEmpty)
        XCTAssertTrue(try a.sessionSlots(for: CloudIdentity.active(session).owner, ifEpoch: epoch).states.isEmpty)
    }

    func testRollbackAndUpgradeRepublishUnchangedSessionSlotsOnce() async throws {
        let a = store("a")
        try a.setCloudSessionSyncEnabled(true)
        let epoch = a.clusterDataEpoch()
        let now = Date()
        let local = [agent("one", at: now)]
        var batches: [[CloudRecord]] = []
        func publish() async throws {
            let client = sync(a) { cursor, records in
                if records.first?.stream != nil { batches.append(records) }
                return CloudPage(cursor: cursor + Int64(records.count), records: records, hasMore: false)
            }
            _ = try await client.run(session: session, epoch: epoch, live: status(now), sessions: local)
        }
        try await publish()
        let initial = try XCTUnwrap(batches.first)
        XCTAssertEqual(initial.count, ClusterSessionSnapshot.slotCount)
        for advertised in [false, true] {
            let old = sync(a, supportsSessions: advertised) { cursor, records in
                XCTAssertTrue(records.allSatisfy { $0.stream == nil })
                return CloudPage(cursor: cursor, records: [], hasMore: false, supportedStreams: [])
            }
            _ = try await old.run(session: session, epoch: epoch, live: status(now), sessions: local)
            batches.removeAll()
            try await publish()
            try await publish()
            XCTAssertEqual(batches.map { $0.map(\.recordID) }, [initial.map(\.recordID)])
            let resent = try XCTUnwrap(batches.first?.first)
            XCTAssertGreaterThan(resent.revision, initial[0].revision)
            let cipher = try AccountCrypto.RecordCipher(session.secret)
            let data = try cipher.open(resent.sealed, recordID: resent.recordID, revision: resent.revision)
            guard case .session(let snapshot) = try ClusterCrypto.decoder.decode(CloudSync.Payload.self, from: data)
            else { return XCTFail("Expected republished session") }
            XCTAssertEqual(snapshot.session?.id, "one")
        }
    }

    func testMissingStreamRouteInvalidatesEvenUnchangedSlots() async throws {
        let a = store("a")
        try a.setCloudSessionSyncEnabled(true)
        let epoch = a.clusterDataEpoch()
        let now = Date()
        let local = [agent("one", at: now)]
        var uploads: [Int] = []
        let client = sync(a) { cursor, records in
            if records.first?.stream != nil {
                uploads.append(records.count)
                if uploads.count == 2 { throw Rejection.missingRoute }
            }
            return CloudPage(cursor: cursor, records: [], hasMore: false)
        }
        _ = try await client.run(session: session, epoch: epoch, live: status(now), sessions: local)
        let changed = local + [agent("second", at: now)]
        for _ in 0..<2 {
            _ = try await client.run(session: session, epoch: epoch, live: status(now), sessions: changed)
        }
        XCTAssertEqual(uploads, [ClusterSessionSnapshot.slotCount, 1, ClusterSessionSnapshot.slotCount])
    }

    func testLegacyPullSkipsSlotsAndOptInBackfillsWithoutReuploadingUsage() async throws {
        enum LegacyPayload: Decodable {
            case live(status: ClusterLiveStatus)
            case usage(snapshot: ClusterUsageSnapshot)
        }
        let a = store("a"), b = store("b")
        try a.setCloudSessionSyncEnabled(true)
        let now = Date()
        var history: [CloudRecord] = []
        let writer = sync(a) { cursor, batch in
            history.append(contentsOf: batch)
            return CloudPage(cursor: cursor + Int64(batch.count), records: batch, hasMore: false)
        }
        let local = [agent("one", at: now, live: true)]
        _ = try await writer.run(session: session, epoch: a.clusterDataEpoch(), live: status(now), sessions: local)
        a.record(day: "2026-12-14", provider: "claude", models: ["opus": 12], expectedBucketTimeZone: nil)
        _ = try await writer.run(session: session, epoch: a.clusterDataEpoch(),
                                 live: status(now.addingTimeInterval(30)), sessions: local)
        let cipher = try AccountCrypto.RecordCipher(session.secret)
        let legacy = history.filter { $0.stream == nil }
        XCTAssertEqual(legacy.count, 3)
        for record in legacy {
            let data = try cipher.open(record.sealed, recordID: record.recordID, revision: record.revision)
            _ = try ClusterCrypto.decoder.decode(LegacyPayload.self, from: data)
        }
        let cursor = Int64(history.count)
        XCTAssertEqual(cursor, 15)
        let reader = sync(b, inspectStreams: { XCTAssertNil($0) }) { _, _ in
            CloudPage(cursor: cursor, records: legacy, hasMore: false)
        }
        _ = try await reader.run(session: session, epoch: b.clusterDataEpoch(), live: nil)
        XCTAssertTrue(b.cloudSessions().isEmpty)
        XCTAssertEqual(try b.cloudPending(ifEpoch: b.clusterDataEpoch()).cursor, cursor)
        try b.setCloudSessionSyncEnabled(true)
        let upgraded = sync(b, inspectStreams: { XCTAssertEqual($0, ["sessions"]) }) { start, records in
            XCTAssertEqual(start, 0)
            XCTAssertTrue(records.isEmpty)
            return CloudPage(cursor: cursor, records: history, hasMore: false)
        }
        let epoch = b.clusterDataEpoch()
        _ = try await upgraded.run(session: session, epoch: epoch, live: nil)
        XCTAssertEqual(b.cloudSessions().first?.session?.id, "one")
        try b.setCloudSessionSyncEnabled(false)
        XCTAssertTrue(b.cloudSessions().isEmpty)
        XCTAssertThrowsError(try b.applyCloudPage(cursor: 16, snapshots: [], live: [], acknowledged: [], ifEpoch: epoch))
    }

    func testSessionQuotaOnlyRetriesSlotsAndDoesNotBlockNewLiveStatus() async throws {
        let a = store("a")
        try a.setCloudSessionSyncEnabled(true)
        let epoch = a.clusterDataEpoch()
        let now = Date()
        a.record(day: "2026-12-14", provider: "claude", models: ["opus": 12], expectedBucketTimeZone: nil)
        var counts: [Int] = []
        let client = sync(a) { cursor, records in
            counts.append(records.count)
            if records.first?.stream == "sessions" { throw Rejection.quota }
            return CloudPage(cursor: cursor + Int64(records.count), records: records, hasMore: false)
        }
        for offset in [0.0, 30.0] {
            let result = try await client.run(session: session, epoch: epoch, live: status(now.addingTimeInterval(offset)),
                                              sessions: [agent("one", at: now)])
            XCTAssertTrue(result.sessionQuotaExceeded)
            let pending = try a.cloudPending(ifEpoch: epoch)
            XCTAssertTrue(pending.descriptors.isEmpty)
        }
        XCTAssertEqual(counts, [2, 12, 1, 1])
    }

    func testSessionSyncRoundTripAcknowledgementHeartbeatAndTombstone() async throws {
        let a = store("a"), b = store("b")
        try a.setCloudSessionSyncEnabled(true)
        try b.setCloudSessionSyncEnabled(true)
        let now = Date()
        var root = agent("/same/path", at: now, live: true)
        root.transcript = [TranscriptEntry(id: "1", role: .user, title: "", text: "hello")]
        root.children = [agent("child", at: now.addingTimeInterval(-10))]
        root.turn = .needsYou
        let cipher = try AccountCrypto.RecordCipher(session.secret)
        var uploads: [[CloudRecord]] = []
        let sender = sync(a) { cursor, records in
            uploads.append(records)
            if uploads.count == 2 { throw URLError(.networkConnectionLost) }
            return CloudPage(cursor: cursor + Int64(records.count), records: records, hasMore: false)
        }
        func send(_ seconds: TimeInterval, _ sessions: [AgentSession]) async throws {
            _ = try await sender.run(session: session, epoch: a.clusterDataEpoch(),
                                     live: status(now.addingTimeInterval(seconds)), sessions: sessions)
        }
        do {
            try await send(0, [root])
            XCTFail("Lost reply must not acknowledge session slots")
        } catch { XCTAssertEqual(error as? CloudAPIError, .unavailable) }
        try await send(1, [root])
        try await send(61, [root])
        root.children = []
        try await send(62, [root])
        try await send(63, [])
        XCTAssertEqual(uploads.map(\.count), [1, 12, 1, 12, 1, 1, 1, 1, 1])
        XCTAssertEqual(uploads[4][0].recordID, cipher.recordID(.live(node: "a")))
        XCTAssertTrue(a.cloudSessions().isEmpty)
        func receive(_ records: [CloudRecord]) async throws {
            let receiver = sync(b) { cursor, outgoing in
                XCTAssertTrue(outgoing.isEmpty)
                return CloudPage(cursor: cursor + Int64(records.count), records: records, hasMore: false)
            }
            _ = try await receiver.run(session: session, epoch: b.clusterDataEpoch(), live: nil)
        }
        func roots(_ seconds: TimeInterval) -> [AgentSession] {
            ClusterSessionSnapshot.roots(b.cloudSessions(), now: now.addingTimeInterval(seconds))
        }
        try await receive(uploads[3])
        XCTAssertEqual(roots(2).count, 1)
        let remote = try XCTUnwrap(roots(2).first)
        XCTAssertTrue(remote.isLive)
        XCTAssertTrue(remote.isRemote)
        XCTAssertTrue(remote.needsYou)
        XCTAssertEqual(remote.deviceLabel, QuotaIdentity.nodeLabel("a", name: "Studio@home"))
        XCTAssertNotEqual(remote.id, root.id)
        XCTAssertEqual(remote.transcript.first?.text, "hello")
        XCTAssertEqual(remote.metrics, root.metrics)
        XCTAssertEqual(remote.projectDirectory, root.projectDirectory)
        XCTAssertEqual(remote.children.first?.deviceLabel, remote.deviceLabel)
        XCTAssertFalse(try XCTUnwrap(roots(100).first).isLive)
        try await receive(uploads[4])
        XCTAssertTrue(try XCTUnwrap(roots(100).first).isLive)
        XCTAssertFalse(try XCTUnwrap(roots(152).first).isLive)
        try await receive(uploads[6])
        XCTAssertTrue(try XCTUnwrap(roots(64).first).children.isEmpty)
        try await receive(uploads[8])
        try await receive(uploads[3])
        XCTAssertTrue(b.cloudSessions().isEmpty)
    }

    func testSessionClearedAfterLostReplyEvenIfLastAcknowledgedSlotWasEmpty() async throws {
        let a = store("a")
        try a.setCloudSessionSyncEnabled(true)
        let now = Date()
        var uploads: [[CloudRecord]] = []
        let client = sync(a) { cursor, records in
            uploads.append(records)
            if uploads.count == 4 { throw URLError(.networkConnectionLost) }
            return CloudPage(cursor: cursor, records: [], hasMore: false)
        }
        let epoch = a.clusterDataEpoch()
        _ = try await client.run(session: session, epoch: epoch, live: status(now), sessions: [])
        do {
            _ = try await client.run(session: session, epoch: epoch, live: status(now.addingTimeInterval(1)),
                                     sessions: [agent("temporary", at: now)])
            XCTFail("Expected lost reply")
        } catch { XCTAssertEqual(error as? CloudAPIError, .unavailable) }
        let retry = sync(a) { cursor, records in
            if records.first?.stream != nil { throw Rejection.quota }
            return CloudPage(cursor: cursor, records: [], hasMore: false)
        }
        let rejected = try await retry.run(session: session, epoch: epoch, live: status(now.addingTimeInterval(2)),
                                           sessions: [agent("temporary", at: now), agent("new", at: now)])
        XCTAssertTrue(rejected.sessionQuotaExceeded)
        try a.setCloudSessionSyncEnabled(false)
        let cleanup = sync(a, inspectStreams: { XCTAssertEqual($0, []) }) { cursor, records in
            uploads.append(records)
            return CloudPage(cursor: cursor, records: [], hasMore: false)
        }
        _ = try await cleanup.run(session: session, epoch: a.clusterDataEpoch(), live: status(now.addingTimeInterval(2)),
                                  sessions: [agent("ignored", at: now)])
        let id = try AccountCrypto.RecordCipher(session.secret).recordID(.session(node: "a", slot: 0))
        let update = try XCTUnwrap(uploads[3].first { $0.recordID == id })
        let cleared = try XCTUnwrap(uploads[5].first { $0.recordID == id })
        XCTAssertGreaterThan(cleared.revision, update.revision)
        XCTAssertEqual(uploads[5].count, 1)
        let cipher = try AccountCrypto.RecordCipher(session.secret)
        let data = try cipher.open(cleared.sealed, recordID: id, revision: cleared.revision)
        guard case .session(let marker) = try ClusterCrypto.decoder.decode(CloudSync.Payload.self, from: data) else {
            return XCTFail("Expected empty session marker")
        }
        XCTAssertNil(marker.session)
        let idle = sync(a, inspectStreams: { XCTAssertNil($0) }) { cursor, records in
            XCTAssertTrue(records.allSatisfy { $0.stream == nil })
            return CloudPage(cursor: cursor, records: [], hasMore: false)
        }
        _ = try await idle.run(session: session, epoch: a.clusterDataEpoch(), live: status(now.addingTimeInterval(3)))
    }

    func testOptOutClearsPublishedSlotsEvenAfterInvalidCursorAndOldServer() async throws {
        let a = store("a")
        try a.setCloudSessionSyncEnabled(true)
        let now = Date()
        let sender = sync(a) { cursor, records in
            CloudPage(cursor: cursor + Int64(records.count), records: records, hasMore: false)
        }
        _ = try await sender.run(session: session, epoch: a.clusterDataEpoch(), live: status(now),
                                 sessions: [agent("one", at: now)])
        try a.setCloudSessionSyncEnabled(false)
        let epoch = a.clusterDataEpoch()
        let old = sync(a, supportsSessions: false) { cursor, records in
            XCTAssertTrue(records.allSatisfy { $0.stream == nil })
            if cursor > 0 { throw Rejection.invalidCursor }
            return CloudPage(cursor: 1, records: records, hasMore: false)
        }
        _ = try await old.run(session: session, epoch: epoch, live: status(now.addingTimeInterval(1)))
        var cleared = 0
        let retry = sync(a, inspectStreams: { XCTAssertEqual($0, []) }) { cursor, records in
            if records.first?.stream == "sessions" { cleared += records.count }
            return CloudPage(cursor: cursor, records: [], hasMore: false)
        }
        _ = try await retry.run(session: session, epoch: epoch, live: status(now.addingTimeInterval(2)))
        XCTAssertEqual(cleared, ClusterSessionSnapshot.slotCount)
    }

    private func checkCleanup(_ store: UsageStore, after published: CloudRecord, at now: Date) async throws {
        var markers: [CloudRecord] = []
        let client = sync(store) { cursor, records in
            markers += records.filter { $0.stream != nil }
            return CloudPage(cursor: cursor, records: [], hasMore: false)
        }
        for _ in 0..<2 {
            _ = try await client.run(session: session, epoch: store.clusterDataEpoch(), live: status(now))
        }
        XCTAssertEqual(markers.map(\.recordID), [published.recordID])
        let marker = try XCTUnwrap(markers.first)
        XCTAssertGreaterThan(marker.revision, published.revision)
        let cipher = try AccountCrypto.RecordCipher(session.secret)
        let data = try cipher.open(marker.sealed, recordID: marker.recordID, revision: marker.revision)
        guard case .session(let snapshot) = try ClusterCrypto.decoder.decode(CloudSync.Payload.self, from: data)
        else { return XCTFail("Expected session marker") }
        XCTAssertNil(snapshot.session)
    }

    func testDisabledAccountClearsItsSlotsAfterSwitchingBack() async throws {
        let a = store("a")
        let initial = ClusterCredentials(nodeID: "a", nodeName: "Mac")
        var first = initial
        first.cloud = .active(session)
        try a.saveCloudCredentials(first, replacing: initial)
        try a.setCloudSessionSyncEnabled(true)
        let now = Date()
        var published: CloudRecord?
        let sender = sync(a) { cursor, records in
            if records.first?.stream != nil { published = records.first }
            return CloudPage(cursor: cursor, records: [], hasMore: false)
        }
        _ = try await sender.run(session: session, epoch: a.clusterDataEpoch(), live: status(now),
                                 sessions: [agent("one", at: now)])
        try a.setCloudSessionSyncEnabled(false)
        let other = CloudSession(email: "other@gmail.com", token: "other", secret: .generate(timezone: "UTC"))
        var second = initial
        second.cloud = .active(other)
        try a.saveCloudCredentials(second, replacing: first)
        var count = 0
        let client = sync(a) { cursor, records in
            count += records.filter { $0.stream != nil }.count
            return CloudPage(cursor: cursor, records: [], hasMore: false)
        }
        _ = try await client.run(session: other, epoch: a.clusterDataEpoch(), live: status(now))
        XCTAssertEqual(count, ClusterSessionSnapshot.slotCount)
        try a.saveCloudCredentials(first, replacing: second)
        try await checkCleanup(a, after: XCTUnwrap(published), at: now)
    }

    func testCursorResetWhileEnabledThenDisableBeforeScanClearsPublishedSlots() async throws {
        let a = store("a")
        try a.setCloudSessionSyncEnabled(true)
        let now = Date()
        var published: CloudRecord?
        let sender = sync(a) { cursor, records in
            if records.first?.stream != nil { published = records.first }
            return CloudPage(cursor: cursor + Int64(records.count), records: records, hasMore: false)
        }
        _ = try await sender.run(session: session, epoch: a.clusterDataEpoch(), live: status(now),
                                 sessions: [agent("one", at: now)])
        var cursors: [Int64] = []
        let retry = sync(a) { cursor, records in
            cursors.append(cursor)
            if cursor > 0 { throw Rejection.invalidCursor }
            return CloudPage(cursor: cursor, records: [], hasMore: false)
        }
        _ = try await retry.run(session: session, epoch: a.clusterDataEpoch(), live: status(now))
        XCTAssertEqual(cursors.last, 0)
        XCTAssertEqual(cursors.count, 2)
        try a.setCloudSessionSyncEnabled(false)
        try await checkCleanup(a, after: XCTUnwrap(published), at: now)
    }

    func testFirstSessionUploadRejectedByQuotaDoesNotRequireCleanup() async throws {
        let a = store("a")
        try a.setCloudSessionSyncEnabled(true)
        let now = Date()
        var attempts = 0
        let client = sync(a) { cursor, records in
            if records.first?.stream != nil {
                attempts += 1
                throw Rejection.quota
            }
            return CloudPage(cursor: cursor, records: [], hasMore: false)
        }
        let result = try await client.run(session: session, epoch: a.clusterDataEpoch(), live: status(now),
                                          sessions: [agent("one", at: now)])
        XCTAssertTrue(result.sessionQuotaExceeded)
        try a.setCloudSessionSyncEnabled(false)
        let disabled = try await client.run(session: session, epoch: a.clusterDataEpoch(), live: status(now))
        XCTAssertFalse(disabled.sessionQuotaExceeded)
        XCTAssertEqual(attempts, 1)
    }

    func testSessionCacheClearedOnSignOutEpochAndCursorReset() throws {
        let b = store("b")
        let old = ClusterCredentials(nodeID: "b", nodeName: "b")
        var active = old
        active.cloud = .active(session)
        try b.saveCloudCredentials(active, replacing: old)
        XCTAssertFalse(b.cloudSessionSyncEnabled)
        try b.setCloudSessionSyncEnabled(true)
        let now = Date()
        let snapshot = ClusterSessionSnapshot(nodeID: "a", nodeName: "a", slot: 3, observedAt: now,
                                               session: SyncedSession(agent("one", at: now), parentID: nil))
        func insert() throws {
            try b.applyCloudPage(cursor: 5, snapshots: [], live: [], sessions: [snapshot],
                                 acknowledged: [], ifEpoch: b.clusterDataEpoch())
            XCTAssertEqual(b.cloudSessions().count, 1)
        }
        try insert()
        try b.resetCloudProgress(ifEpoch: b.clusterDataEpoch())
        XCTAssertTrue(b.cloudSessions().isEmpty)
        try insert()
        b.resetRemoteClusterData(localNodeID: "b")
        XCTAssertTrue(b.cloudSessions().isEmpty)
        try insert()
        var signedOut = active
        signedOut.cloud = .signedOut(CloudIdentity.active(session).owner)
        let epoch = b.clusterDataEpoch()
        try b.saveCloudCredentials(signedOut, replacing: active)
        XCTAssertTrue(b.cloudSessions().isEmpty)
        XCTAssertThrowsError(try b.applyCloudPage(cursor: 6, snapshots: [], live: [], sessions: [snapshot],
                                                  acknowledged: [], ifEpoch: epoch))
        try b.saveCloudCredentials(active, replacing: signedOut)
        XCTAssertEqual(try b.cloudPending(ifEpoch: b.clusterDataEpoch()).cursor, 0)
        XCTAssertTrue(b.cloudSessionSyncEnabled)
        var other = active
        other.cloud = .active(CloudSession(email: "other@gmail.com", token: "other", secret: .generate(timezone: "UTC")))
        try b.saveCloudCredentials(other, replacing: active)
        XCTAssertFalse(b.cloudSessionSyncEnabled)
    }
}

extension CloudSyncTests {
    private func historyStore(_ nodeID: String, path: String? = nil) throws -> UsageStore {
        let path = try path ?? historyPath()
        let store = UsageStore(path: path)
        store.configureClusterStorage(nodeID: nodeID, nodeName: nodeID, aggregationEnabled: true)
        // 服务器同步默认打开，单独在 SSHServerSyncTests 里测
        XCTAssertNoThrow(try store.setCloudServerSyncEnabled(false))
        return store
    }

    private func historyPath() throws -> String {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("history.db").path
    }

    @discardableResult
    private func saveHistory(_ store: UsageStore, node: String, id: String = "chat", text: String = "合成正文",
                             updatedAt: Date = Date(timeIntervalSince1970: 1234.56789)) throws -> HistoryKey {
        let key = HistoryKey(nodeID: node, provider: .codex, sessionID: id)
        let session = HistorySession(key: key, title: "标题 e\u{301}", projectDirectory: "/synthetic/路径", model: "fixture",
                                     startedAt: Date(timeIntervalSince1970: 1234), updatedAt: updatedAt,
                                     continuedFrom: HistoryOrigin(nodeID: "prior", sessionID: "origin/会话"))
        _ = try HistoryArchive(store: store).save(.init(session: session, messages: [
            HistoryMessage(seq: 0, role: .user, sentAt: nil, text: "e\u{301} é \u{0} 👩🏾‍💻 \u{2028}\r\n"),
            HistoryMessage(seq: 2, role: .assistant, sentAt: updatedAt, text: text)
        ]))
        return key
    }

    private func syntheticBody(_ count: Int) -> String {
        var state: UInt64 = 42
        let bytes = (0..<count).map { _ -> UInt8 in
            state = state &* 6364136223846793005 &+ 1
            return UInt8(truncatingIfNeeded: state >> 33)
        }
        return Data(bytes).base64EncodedString()
    }

    private func historyChunk(_ record: CloudRecord) throws -> HistorySync.Chunk {
        let cipher = try AccountCrypto.RecordCipher(session.secret)
        let data = try cipher.open(record.sealed, recordID: record.recordID, revision: record.revision)
        guard case .history(let chunk) = try ClusterCrypto.decoder.decode(CloudSync.Payload.self, from: data) else {
            throw CloudAPIError.invalidResponse
        }
        return chunk
    }

    private func historyState(_ store: UsageStore) throws -> [(String, Int, Int64, Bool)] {
        try store.writeHistory { db in
            try HistorySQLite.query(db, "SELECT owner, chunks, revision, synced FROM history_uploads ORDER BY owner") {
                ($0.text(0) ?? "", Int($0.integer(1)), $0.integer(2), $0.integer(3) == 1)
            }
        }
    }

    func testHistoryRoundTripAcrossBatchesPagesAndReceiverRestart() async throws {
        let sender = try historyStore("a")
        let receiverPath = try historyPath()
        let large = syntheticBody(1_100_000)
        let key = try saveHistory(sender, node: "a", text: large)
        let exact = 0.12345678901234567
        try sender.writeHistory { db in
            try HistorySQLite.run(db, "UPDATE history_sessions SET started_at = ?", [.real(exact)])
            try HistorySQLite.run(db, "UPDATE history_messages SET sent_at = ? WHERE seq = 2", [.real(exact.nextUp)])
        }
        try sender.setCloudHistorySyncEnabled(true)
        var wire: [CloudRecord] = []
        var historyRequests = 0
        let client = sync(sender, supportsHistory: true, inspectStreams: { XCTAssertEqual($0, ["history"]) }) { cursor, records in
            if !records.isEmpty {
                historyRequests += 1
                wire += records
            }
            return CloudPage(cursor: cursor, records: [], hasMore: false)
        }
        let first = try await client.run(session: session, epoch: sender.clusterDataEpoch(), live: nil)
        XCTAssertTrue(first.historyMore)
        XCTAssertEqual(historyRequests, 1)
        XCTAssertEqual(try historyState(sender).map(\.3), [false])
        let second = try await client.run(session: session, epoch: sender.clusterDataEpoch(), live: nil)
        XCTAssertFalse(second.historyMore)
        XCTAssertEqual(historyRequests, 2)
        XCTAssertEqual(try historyState(sender).map(\.3), [true])
        let chunks = try wire.map(historyChunk)
        XCTAssertEqual(chunks.map(\.index), Array(1..<chunks.count) + [0], "断点续传不重发已确认的段，头最后发送")
        XCTAssertTrue(chunks.allSatisfy { $0.part.count <= HistorySync.chunkLimit })

        let pages = Array(wire.reversed())
        do {
            let receiver = try historyStore("b", path: receiverPath)
            try receiver.setCloudHistorySyncEnabled(true)
            let partial = sync(receiver, supportsHistory: true) { cursor, _ in
                if cursor == 0 { return CloudPage(cursor: 1, records: [pages[0]], hasMore: true) }
                throw URLError(.networkConnectionLost)
            }
            do {
                _ = try await partial.run(session: session, epoch: receiver.clusterDataEpoch(), live: nil)
                XCTFail("Expected lost page")
            } catch {
                XCTAssertEqual(error as? CloudAPIError, .unavailable)
            }
            XCTAssertTrue(try HistoryArchive(store: receiver).sessions().isEmpty)
            XCTAssertEqual(try receiver.cloudPending(ifEpoch: receiver.clusterDataEpoch()).cursor, 1)
        }

        let receiver = try historyStore("b", path: receiverPath)
        let scanner = HistoryScanner(archive: HistoryArchive(store: receiver),
                                     home: URL(fileURLWithPath: receiverPath).deletingLastPathComponent(), nodeID: "b")
        let refreshed = expectation(description: "history scanner notified after commit")
        let observer = scanner.scanResults.compactMap { $0 }.sink { _ in refreshed.fulfill() }
        defer { observer.cancel() }
        let echoed = expectation(description: "下载的历史不算本机新内容，不能再触发一次同步")
        echoed.isInverted = true
        let localObserver = scanner.localChanges.sink { echoed.fulfill() }
        defer { localObserver.cancel() }
        let resumed = sync(receiver, supportsHistory: true) { cursor, _ in
            XCTAssertGreaterThan(cursor, 0)
            let next = Int(cursor) + 1
            return CloudPage(cursor: Int64(next), records: [pages[Int(cursor)]], hasMore: next < wire.count)
        }
        _ = try await resumed.run(session: session, epoch: receiver.clusterDataEpoch(), live: nil)
        await fulfillment(of: [refreshed], timeout: 2)
        await fulfillment(of: [echoed], timeout: 0.2)
        let received = try receiver.writeHistory { try XCTUnwrap(HistorySync.Body.read($0, key: key)) }
        let original = try sender.writeHistory { try XCTUnwrap(HistorySync.Body.read($0, key: key)) }
        XCTAssertEqual(received.startedAt.bitPattern, exact.bitPattern)
        XCTAssertEqual(received.updatedAt.bitPattern, original.updatedAt.bitPattern)
        XCTAssertEqual(received.messages[1].sentAt?.bitPattern, exact.nextUp.bitPattern)
        XCTAssertNil(received.messages[0].sentAt)
        XCTAssertEqual(received.continuedFrom, original.continuedFrom)
        XCTAssertEqual(received.title, original.title)
        XCTAssertEqual(received.projectDirectory, original.projectDirectory)
        XCTAssertEqual(received.model, original.model)
        XCTAssertEqual(received.messages.map(\.seq), [0, 2])
        for (actual, expected) in zip(received.messages, original.messages) {
            XCTAssertTrue(actual.text.utf8.elementsEqual(expected.text.utf8))
        }
        XCTAssertEqual(try receiver.writeHistory {
            try HistorySQLite.query($0, "SELECT count(*) FROM history_parts") { $0.integer(0) }
        }, [Int64(wire.count)])
    }

    func testAppendingSendsOnlyTheLastPartAndReachesThePeer() async throws {
        let sender = try historyStore("a")
        let receiver = try historyStore("b")
        try sender.setCloudHistorySyncEnabled(true)
        try receiver.setCloudHistorySyncEnabled(true)
        let key = HistoryKey(nodeID: "a", provider: .codex, sessionID: "growing")
        var texts = (0..<40).map { "\($0) " + syntheticBody(6_000) }
        func save() throws {
            let session = HistorySession(key: key, title: "标题 \(texts.count)", projectDirectory: nil, model: nil,
                                         startedAt: Date(timeIntervalSince1970: 1), updatedAt: Date(), continuedFrom: nil)
            _ = try HistoryArchive(store: sender).save(.init(session: session, messages: texts.enumerated().map {
                HistoryMessage(seq: $0.offset, role: $0.offset % 2 == 0 ? .user : .assistant, sentAt: nil, text: $0.element)
            }))
        }
        var sent: [CloudRecord] = []
        /// 上传一轮，再把同一批记录交给另一台，返回本轮发送的块号。
        func round() async throws -> [Int] {
            sent = []
            let up = sync(sender, supportsHistory: true) { cursor, records in
                sent += records
                return CloudPage(cursor: cursor, records: [], hasMore: false)
            }
            _ = try await up.run(session: session, epoch: sender.clusterDataEpoch(), live: nil)
            let batch = sent
            guard !batch.isEmpty else { return [] }
            var delivered = false
            let down = sync(receiver, supportsHistory: true) { cursor, _ in
                defer { delivered = true }
                return delivered ? CloudPage(cursor: cursor, records: [], hasMore: false)
                    : CloudPage(cursor: cursor + Int64(batch.count), records: batch, hasMore: false)
            }
            _ = try await down.run(session: session, epoch: receiver.clusterDataEpoch(), live: nil)
            XCTAssertEqual(try HistoryArchive(store: receiver).messages(for: key).map(\.text), texts)
            XCTAssertEqual(try HistoryArchive(store: receiver).sessions().map(\.title), ["标题 \(texts.count)"])
            return try batch.map { try historyChunk($0).index }
        }

        try save()
        let full = try await round()
        let last = try XCTUnwrap(full.max())
        XCTAssertGreaterThan(last, 5)
        let idle = try await round()
        XCTAssertEqual(idle, [])

        texts.append("新消息")
        try save()
        let appended = try await round()
        XCTAssertEqual(appended, [last, 0], "追加一条只传最后一段和头")

        texts[39] = "改写靠后的消息"
        try save()
        let edited = try await round()
        XCTAssertFalse(edited.contains(1), "改写之前的段不重传")
        XCTAssertTrue(edited.contains(0))

        texts.removeLast(30)
        try save()
        let shrunk = try await round()
        XCTAssertFalse(shrunk.contains(1))
        XCTAssertEqual(try receiver.writeHistory {
            try HistorySQLite.query($0, "SELECT max(chunk) FROM history_parts") { Int($0.integer(0)) }
        }, [try historyState(sender)[0].1 - 1], "多出的段要从两端删除")
        XCTAssertLessThan(try historyState(sender)[0].1, last)
    }

    func testLostReplyResendsPartsEvenWhenTextReturnsToTheAcknowledgedVersion() async throws {
        let sender = try historyStore("a")
        let receiver = try historyStore("b")
        try sender.setCloudHistorySyncEnabled(true)
        try receiver.setCloudHistorySyncEnabled(true)
        var cloud: [String: CloudRecord] = [:]
        var loseReply = false
        let up = sync(sender, supportsHistory: true) { cursor, records in
            for record in records where record.revision > cloud[record.recordID]?.revision ?? 0 {
                cloud[record.recordID] = record
            }
            if loseReply, !records.isEmpty { throw URLError(.networkConnectionLost) }
            return CloudPage(cursor: cursor, records: [], hasMore: false)
        }
        let key = try saveHistory(sender, node: "a", text: "一")
        _ = try await up.run(session: session, epoch: sender.clusterDataEpoch(), live: nil)
        loseReply = true
        try saveHistory(sender, node: "a", text: "二")
        _ = try? await up.run(session: session, epoch: sender.clusterDataEpoch(), live: nil)
        loseReply = false
        try saveHistory(sender, node: "a", text: "一")
        _ = try await up.run(session: session, epoch: sender.clusterDataEpoch(), live: nil)

        let records = Array(cloud.values)
        let down = sync(receiver, supportsHistory: true) { cursor, _ in
            cursor > 0 ? CloudPage(cursor: cursor, records: [], hasMore: false)
                : CloudPage(cursor: Int64(records.count), records: records, hasMore: false)
        }
        _ = try await down.run(session: session, epoch: receiver.clusterDataEpoch(), live: nil)
        XCTAssertEqual(try HistoryArchive(store: receiver).messages(for: key).last?.text, "一")
    }

    func testLateRepliesFromAnotherProcessDoNotOverrideNewerState() async throws {
        let sender = try historyStore("a")
        try saveHistory(sender, node: "a", text: "一")
        func prepare() throws -> HistorySync.Upload {
            try sender.writeHistory {
                try HistorySync.prepare($0, owner: "owner", localID: "a", enabled: true, allowUpload: true) { _ in true }
            }
        }
        let early = try prepare()
        let late = try prepare()
        try sender.writeHistory {
            try HistorySync.acknowledge(late.acknowledged, in: $0)
            try HistorySync.acknowledge(early.acknowledged, in: $0)
        }
        let known = try sender.writeHistory {
            try HistorySQLite.query($0, "SELECT revision FROM history_sent WHERE length(hash) > 0") { $0.integer(0) }
        }
        XCTAssertEqual(known, [try XCTUnwrap(late.acknowledged.first?.revision)])

        let receiver = try historyStore("b")
        let key = HistoryKey(nodeID: "a", provider: .codex, sessionID: "chat")
        func apply(_ index: Int, _ revision: Int64, _ part: Data) throws {
            let chunk = HistorySync.Chunk(nodeID: "a", provider: "codex", sessionID: "chat", index: index,
                                          revision: revision, part: part)
            try receiver.writeHistory { _ = try HistorySync.apply([chunk], to: $0, localID: "b") }
        }
        var body = try sender.writeHistory { try XCTUnwrap(HistorySync.Body.read($0, key: key)) }
        let content = try HistorySync.compress(HistorySync.encodeMessages(body.messages))
        body.messages = []
        try apply(1, 5, content)
        try apply(0, 5, HistorySync.compress(JSONEncoder().encode(HistorySync.Head(body: body, parts: [5]))))
        func parts() throws -> Int64? {
            try receiver.writeHistory { try HistorySQLite.query($0, "SELECT count(*) FROM history_parts") { $0.integer(0) }.first }
        }
        try apply(0, 4, Data())
        XCTAssertEqual(try parts(), 2, "迟到的撤下标记无效")
        try apply(0, 6, Data())
        XCTAssertEqual(try parts(), 0)
        XCTAssertEqual(try HistoryArchive(store: receiver).messages(for: key).last?.text, "一", "对方撤下后仍保留对话")
    }

    func testOlderCloudCopyDoesNotOverwriteLongerConversation() async throws {
        let sender = try historyStore("a")
        let receiver = try historyStore("b")
        try sender.setCloudHistorySyncEnabled(true)
        try receiver.setCloudHistorySyncEnabled(true)
        let key = HistoryKey(nodeID: "a", provider: .codex, sessionID: "chat")
        func save(_ count: Int) throws {
            // 撤回消息后，会话时间也会变早
            let session = HistorySession(key: key, title: "标题", projectDirectory: nil, model: nil,
                                         startedAt: Date(timeIntervalSince1970: 1),
                                         updatedAt: Date(timeIntervalSince1970: Double(count)), continuedFrom: nil)
            _ = try HistoryArchive(store: sender).save(.init(session: session, messages: (0..<count).map {
                HistoryMessage(seq: $0, role: .user, sentAt: nil, text: "\($0)")
            }))
        }
        func upload() async throws -> [CloudRecord] {
            var sent: [CloudRecord] = []
            let client = sync(sender, supportsHistory: true) { cursor, records in
                sent += records
                return CloudPage(cursor: cursor, records: [], hasMore: false)
            }
            _ = try await client.run(session: session, epoch: sender.clusterDataEpoch(), live: nil)
            return sent
        }
        func deliver(_ records: [CloudRecord]) async throws -> Int {
            var delivered = false
            let client = sync(receiver, supportsHistory: true) { cursor, _ in
                defer { delivered = true }
                return delivered ? CloudPage(cursor: cursor, records: [], hasMore: false)
                    : CloudPage(cursor: cursor + Int64(records.count), records: records, hasMore: false)
            }
            _ = try await client.run(session: session, epoch: receiver.clusterDataEpoch(), live: nil)
            return try HistoryArchive(store: receiver).messages(for: key).count
        }
        try save(2)
        let old = try await upload()
        try save(4)
        let new = try await upload()
        var count = try await deliver(new)
        XCTAssertEqual(count, 4)
        try receiver.resetCloudProgress(ifEpoch: receiver.clusterDataEpoch())
        count = try await deliver(old)
        XCTAssertEqual(count, 4, "云端回滚后的旧副本不能覆盖更完整的对话")
        try save(3)
        count = try await deliver(try await upload())
        XCTAssertEqual(count, 3, "来源设备撤回消息照常更新")

        try receiver.setCloudHistorySyncEnabled(false)
        try receiver.setCloudHistorySyncEnabled(true)
        XCTAssertEqual(try receiver.writeHistory {
            try HistorySQLite.query($0, "SELECT count(*) FROM history_parts") { $0.integer(0) }
        }, [0])
        XCTAssertEqual(try HistoryArchive(store: receiver).messages(for: key).count, 3)
    }

    /// 同一会话的两个版本，每个版本依次是正文块和头。
    private func twoVersions() async throws -> (old: [CloudRecord], new: [CloudRecord]) {
        let sender = try historyStore("a")
        try sender.setCloudHistorySyncEnabled(true)
        var sent: [CloudRecord] = []
        let client = sync(sender, supportsHistory: true) { cursor, records in
            sent += records
            return CloudPage(cursor: cursor, records: [], hasMore: false)
        }
        for text in ["旧", "新"] {
            try saveHistory(sender, node: "a", text: text)
            _ = try await client.run(session: session, epoch: sender.clusterDataEpoch(), live: nil)
        }
        XCTAssertEqual(try sent.map { try historyChunk($0).index }, [1, 0, 1, 0])
        return (Array(sent.prefix(2)), Array(sent.suffix(2)))
    }

    /// 从头拉取一次，云端只有这些记录。
    private func pullAll(_ records: [CloudRecord], into store: UsageStore) async throws {
        let client = sync(store, supportsHistory: true) { cursor, _ in
            guard cursor <= Int64(records.count) else { throw Rejection.invalidCursor }
            return CloudPage(cursor: Int64(records.count), records: Array(records.dropFirst(Int(cursor))), hasMore: false)
        }
        _ = try await client.run(session: session, epoch: store.clusterDataEpoch(), live: nil)
    }

    func testPullingFromTheStartIgnoresLeftoverParts() async throws {
        let (old, new) = try await twoVersions()
        let key = HistoryKey(nodeID: "a", provider: .codex, sessionID: "chat")
        let initial = ClusterCredentials(nodeID: "b", nodeName: "b")
        var active = initial
        active.cloud = .active(session)
        var signedOut = initial
        signedOut.cloud = .signedOut(CloudIdentity.active(session).owner)
        let rewinds: [(String, (UsageStore) throws -> Void)] = [
            ("重新登录", {
                try $0.saveCloudCredentials(signedOut, replacing: active)
                try $0.saveCloudCredentials(active, replacing: signedOut)
            }),
            ("打开会话同步", { try $0.setCloudSessionSyncEnabled(true) }),
            ("打开服务器同步", { try $0.setCloudServerSyncEnabled(true) }),
            ("重新打开历史同步", {
                try $0.setCloudHistorySyncEnabled(false)
                try $0.setCloudHistorySyncEnabled(true)
            })
        ]
        for (name, rewind) in rewinds {
            let store = try historyStore("b")
            try store.saveCloudCredentials(active, replacing: initial)
            try store.setCloudHistorySyncEnabled(true)
            // 只收到新版的正文块，头还没到
            let now = Date()
            let remote = ClusterSessionSnapshot(nodeID: "a", nodeName: "a", slot: 0, observedAt: now,
                                                session: SyncedSession(agent("one", at: now), parentID: nil))
            try store.applyCloudPage(cursor: 2, snapshots: [], live: [], sessions: [remote],
                                     history: [try historyChunk(new[0])], acknowledged: [], ifEpoch: store.clusterDataEpoch())
            try rewind(store)
            XCTAssertEqual(try store.cloudPending(ifEpoch: store.clusterDataEpoch()).cursor, 0, name)
            try await pullAll(old, into: store)
            XCTAssertEqual(try HistoryArchive(store: store).messages(for: key).last?.text, "旧", name)
        }
    }

    func testUpgradeRecordsVersionsOfDownloadedConversations() async throws {
        let (old, new) = try await twoVersions()
        let key = HistoryKey(nodeID: "a", provider: .codex, sessionID: "chat")
        let path = try historyPath()
        do {
            let store = try historyStore("b", path: path)
            try store.setCloudHistorySyncEnabled(true)
            try await pullAll(new, into: store)
            // 旧版没有这张表
            try store.writeHistory { try HistorySQLite.execute($0, "DROP TABLE history_applied") }
        }
        let store = try historyStore("b", path: path)
        try store.resetCloudProgress(ifEpoch: store.clusterDataEpoch())
        try await pullAll(old, into: store)
        XCTAssertEqual(try HistoryArchive(store: store).messages(for: key).last?.text, "新", "升级后云端回滚不能覆盖已下载的对话")
    }

    func testUpgradeIgnoresHeadsWhosePartsHaveNotArrived() async throws {
        let (old, new) = try await twoVersions()
        let key = HistoryKey(nodeID: "a", provider: .codex, sessionID: "chat")
        let path = try historyPath()
        do {
            let store = try historyStore("b", path: path)
            try saveHistory(store, node: "a", text: "更早")
            try store.setCloudHistorySyncEnabled(true)
            // 新版只到了头，正文还没到，本机保存的仍是更早的版本
            try store.applyCloudPage(cursor: 2, snapshots: [], live: [], history: [try historyChunk(new[1])],
                                     acknowledged: [], ifEpoch: store.clusterDataEpoch())
        }
        let store = try historyStore("b", path: path)
        try store.resetCloudProgress(ifEpoch: store.clusterDataEpoch())
        try await pullAll(old, into: store)
        XCTAssertEqual(try HistoryArchive(store: store).messages(for: key).last?.text, "旧")
    }

    func testUpgradeRecordsVersionWhenTheNextOneIsPartlyDownloaded() async throws {
        let (old, new) = try await twoVersions()
        let path = try historyPath()
        do {
            let store = try historyStore("b", path: path)
            try store.setCloudHistorySyncEnabled(true)
            try await pullAll(old, into: store)
            try store.applyCloudPage(cursor: 3, snapshots: [], live: [], history: [try historyChunk(new[0])],
                                     acknowledged: [], ifEpoch: store.clusterDataEpoch())
            try store.writeHistory { try HistorySQLite.execute($0, "DROP TABLE history_applied") }
        }
        let applied = try historyStore("b", path: path).writeHistory {
            try HistorySQLite.query($0, "SELECT revision FROM history_applied") { $0.integer(0) }
        }
        XCTAssertEqual(applied, [old[1].revision])
    }

    func testBrokenHistoryTableDoesNotStopUsageWhenPullingFromTheStart() async throws {
        let store = try historyStore("b")
        try store.writeHistory {
            try HistorySQLite.execute($0, "DROP TABLE history_parts; CREATE VIEW history_parts AS SELECT 1 AS chunk")
        }
        try store.setCloudServerSyncEnabled(true)
        XCTAssertEqual(try store.cloudPending(ifEpoch: store.clusterDataEpoch()).cursor, 0)
    }

    func testVeryLongTitleDoesNotBlockOtherConversations() async throws {
        let store = try historyStore("a")
        try saveHistory(store, node: "a", id: "long")
        try saveHistory(store, node: "a", id: "normal")
        // 组合符号让一个字符占很多字节
        var state: UInt64 = 7
        let marks = (0..<60_000).map { _ -> Character in
            state = state &* 6364136223846793005 &+ 1
            return Character(Unicode.Scalar(0x300 + UInt32(state >> 33) % 0x70)!)
        }
        try store.writeHistory {
            try HistorySQLite.run($0, "UPDATE history_sessions SET title = ? WHERE session_id = 'long'", [.text("a" + String(marks))])
        }
        try store.setCloudHistorySyncEnabled(true)
        let client = sync(store, supportsHistory: true) { cursor, _ in CloudPage(cursor: cursor, records: [], hasMore: false) }
        _ = try await client.run(session: session, epoch: store.clusterDataEpoch(), live: nil)
        XCTAssertEqual(try historyState(store).map(\.3), [true, true])
    }

    func testUpgradeResendsHistoryAndPullsFromTheStartOnce() async throws {
        let path = try historyPath()
        try {
            let old = try historyStore("a", path: path)
            try saveHistory(old, node: "a")
            try old.setCloudHistorySyncEnabled(true)
            try old.writeHistory {
                try HistorySQLite.execute($0, """
                    CREATE TABLE history_chunks (node_id TEXT);
                    INSERT INTO history_uploads VALUES ('owner', 'codex', 'chat', 3, 7, 1);
                    INSERT INTO history_uploads VALUES ('owner', 'codex', 'cleared', 0, 7, 0);
                    INSERT OR REPLACE INTO usage_metadata (key, value) VALUES ('cloud_cursor', '42');
                    """)
            }
        }()
        for reopened in 0..<2 {
            let store = try historyStore("a", path: path)
            XCTAssertEqual(try store.cloudPending(ifEpoch: store.clusterDataEpoch()).cursor, reopened == 0 ? 0 : 9)
            XCTAssertEqual(try historyState(store).map(\.3), [reopened == 1, reopened == 1])
            XCTAssertEqual(try historyState(store).map(\.1), [3, 1], "旧格式多出的块仍要能删除，已清空的会话重发删除标记")
            try store.writeHistory {
                try HistorySQLite.execute($0, """
                    UPDATE history_uploads SET synced = 1;
                    UPDATE usage_metadata SET value = '9' WHERE key = 'cloud_cursor';
                    """)
            }
        }
    }

    func testHistoryLostReplyShrinkAndEditDuringSend() async throws {
        let sender = try historyStore("a")
        try saveHistory(sender, node: "a", text: syntheticBody(110_000))
        try sender.setCloudHistorySyncEnabled(true)
        let epoch = sender.clusterDataEpoch()
        var original: [CloudRecord] = []
        var resized: [CloudRecord] = []
        var edited: [CloudRecord] = []
        let client = sync(sender, supportsHistory: true) { cursor, records in
            if records.isEmpty { return CloudPage(cursor: cursor, records: [], hasMore: false) }
            if original.isEmpty {
                original = records
                throw URLError(.networkConnectionLost)
            }
            if resized.isEmpty {
                resized = records
                try self.saveHistory(sender, node: "a", text: "edited in flight")
            } else {
                edited = records
            }
            return CloudPage(cursor: cursor, records: [], hasMore: false)
        }
        do {
            _ = try await client.run(session: session, epoch: epoch, live: nil)
            XCTFail("Expected lost reply")
        } catch {
            XCTAssertEqual(error as? CloudAPIError, .unavailable)
        }
        XCTAssertGreaterThan(original.count, 1)
        XCTAssertEqual(try historyState(sender).map(\.1), [original.count])
        try saveHistory(sender, node: "a", text: "short")
        _ = try await client.run(session: session, epoch: epoch, live: nil)
        XCTAssertEqual(resized.count, original.count)
        XCTAssertEqual(try resized.map(historyChunk).filter { !$0.part.isEmpty }.map(\.index), [1, 0])
        XCTAssertEqual(try historyState(sender).map(\.3), [false])
        _ = try await client.run(session: session, epoch: epoch, live: nil)
        XCTAssertEqual(try historyState(sender).map(\.1), [2])
        XCTAssertEqual(try historyState(sender).map(\.3), [true])
        XCTAssertGreaterThan(try XCTUnwrap(edited.first?.revision), try XCTUnwrap(resized.first?.revision))

        let receiver = try historyStore("b")
        try receiver.setCloudHistorySyncEnabled(true)
        let pulled = sync(receiver, supportsHistory: true) { cursor, _ in
            switch cursor {
            case 0: return CloudPage(cursor: Int64(original.count), records: original, hasMore: true)
            case Int64(original.count): return CloudPage(cursor: Int64(2 * original.count),
                                                        records: resized.reversed(), hasMore: true)
            default:
                let archive = HistoryArchive(store: receiver)
                let key = try XCTUnwrap(archive.sessions().first?.key)
                XCTAssertEqual(try archive.messages(for: key).last?.text, "short")
                return CloudPage(cursor: cursor + Int64(edited.count), records: edited, hasMore: false)
            }
        }
        _ = try await pulled.run(session: session, epoch: receiver.clusterDataEpoch(), live: nil)
        let archive = HistoryArchive(store: receiver)
        let key = try XCTUnwrap(archive.sessions().first?.key)
        XCTAssertEqual(try archive.messages(for: key).last?.text, "edited in flight")
    }

    func testHistoryQuotaKeepsUsageAndLiveMovingAndClearsDuringCooldown() async throws {
        let store = try historyStore("a")
        try saveHistory(store, node: "a", text: syntheticBody(100_000))
        try saveHistory(store, node: "b", id: "remote")
        try store.setCloudHistorySyncEnabled(true)
        let day = "2026-12-14"
        let live = ClusterLiveStatus(nodeID: "a", nodeName: "Mac", observedAt: Date(),
                                     claude: AgentStatus(), codex: AgentStatus(), gemini: AgentStatus())
        var attempts = 0
        var usageAndLive = 0
        var cleared: [HistorySync.Chunk] = []
        let client = sync(store, supportsHistory: true) { cursor, records in
            if records.first?.stream == "history" {
                attempts += 1
                if attempts == 2 { throw Rejection.quota }
                if attempts > 2 { cleared += try records.map(self.historyChunk) }
            } else {
                usageAndLive += records.filter { $0.stream == nil }.count
            }
            return CloudPage(cursor: cursor, records: [], hasMore: false)
        }
        _ = try await client.run(session: session, epoch: store.clusterDataEpoch(), live: nil)
        let expected = try XCTUnwrap(historyState(store).first?.1)
        try saveHistory(store, node: "a", id: "rejected")
        for value in [1, 2] {
            store.record(day: day, provider: "codex", models: ["gpt": value], expectedBucketTimeZone: nil)
            let result = try await client.run(session: session, epoch: store.clusterDataEpoch(), live: live)
            XCTAssertTrue(result.historyQuotaExceeded)
            XCTAssertFalse(result.historyMore)
            XCTAssertTrue(try store.cloudPending(ifEpoch: store.clusterDataEpoch()).descriptors.isEmpty)
        }
        XCTAssertEqual(usageAndLive, 4)
        XCTAssertEqual(attempts, 2)
        let epoch = store.clusterDataEpoch()
        try store.setCloudHistorySyncEnabled(false)
        XCTAssertThrowsError(try store.applyCloudPage(cursor: 0, snapshots: [], live: [], acknowledged: [], ifEpoch: epoch))
        _ = try await client.run(session: session, epoch: store.clusterDataEpoch(), live: live)
        XCTAssertEqual(cleared.map(\.index), Array((0..<expected).reversed()))
        XCTAssertTrue(cleared.allSatisfy { $0.part.isEmpty })
        XCTAssertEqual(try historyState(store).map(\.1), [0, 0])
        XCTAssertEqual(try HistoryArchive(store: store).sessions().map(\.key.nodeID).sorted(), ["a", "a", "b"], "关闭同步不删除已下载的对话")

        let peer = try historyStore("b")
        try saveHistory(peer, node: "a")
        try saveHistory(peer, node: "b")
        try peer.setCloudHistorySyncEnabled(true)
        let cipher = try AccountCrypto.RecordCipher(session.secret)
        let markers = try cleared.map { try CloudSync.Payload.history(chunk: $0).seal(cipher) }
        let receiver = sync(peer, supportsHistory: true) { cursor, _ in
            CloudPage(cursor: cursor + Int64(markers.count), records: markers.reversed(), hasMore: false)
        }
        _ = try await receiver.run(session: session, epoch: peer.clusterDataEpoch(), live: nil)
        XCTAssertEqual(try HistoryArchive(store: peer).sessions().map(\.key.nodeID).sorted(), ["a", "b"], "对方关闭同步也不删除")
    }

    func testRejectedChunksAreNotClearedAndClearedRevisionIsKept() async throws {
        let store = try historyStore("a")
        try saveHistory(store, node: "a", text: syntheticBody(1_100_000))
        try store.setCloudHistorySyncEnabled(true)
        var batches: [[CloudRecord]] = []
        let client = sync(store, supportsHistory: true) { cursor, records in
            if !records.isEmpty { batches.append(records) }
            if batches.count == 2 && !records.isEmpty { throw Rejection.quota }
            return CloudPage(cursor: cursor, records: [], hasMore: false)
        }
        for _ in 0..<2 { _ = try await client.run(session: session, epoch: store.clusterDataEpoch(), live: nil) }
        // 第 1 批没有头，块号从 1 开始
        XCTAssertEqual(try historyState(store).map(\.1), [batches[0].count + 1], "被拒绝的块没有写入云端")

        // 时钟回拨后，新版本仍要高于云端的空标记，否则服务端会静默忽略正文
        let future = Int64(Date().timeIntervalSince1970 * 1000) + 86_400_000
        try store.writeHistory { try HistorySQLite.run($0, "UPDATE history_uploads SET revision = ?", [.integer(future)]) }
        try store.setCloudHistorySyncEnabled(false)
        _ = try await client.run(session: session, epoch: store.clusterDataEpoch(), live: nil)
        XCTAssertEqual(batches[2].count, batches[0].count + 1)
        XCTAssertEqual(batches[2].first?.revision, future + 1)
        _ = try await client.run(session: session, epoch: store.clusterDataEpoch(), live: nil)
        XCTAssertEqual(batches.count, 3)

        try store.setCloudHistorySyncEnabled(true)
        let fresh = sync(store, supportsHistory: true) { cursor, records in
            if !records.isEmpty { batches.append(records) }
            return CloudPage(cursor: cursor, records: [], hasMore: false)
        }
        _ = try await fresh.run(session: session, epoch: store.clusterDataEpoch(), live: nil)
        XCTAssertEqual(batches[3].first?.revision, future + 2)
    }

    func testMissingHistoryTableDoesNotStopUsageWhenOff() async throws {
        let store = try historyStore("a")
        try store.writeHistory { try HistorySQLite.execute($0, "DROP TABLE history_uploads") }
        let client = sync(store, supportsHistory: true) { cursor, _ in CloudPage(cursor: cursor, records: [], hasMore: false) }
        _ = try await client.run(session: session, epoch: store.clusterDataEpoch(), live: nil)
        try store.resetCloudProgress(ifEpoch: store.clusterDataEpoch())
        try store.writeHistory { try HistorySQLite.execute($0, "DROP TABLE history_uploads") }
        let old = ClusterCredentials(nodeID: "a", nodeName: "a")
        var active = old
        active.cloud = .active(session)
        try store.saveCloudCredentials(active, replacing: old)
    }

    func testConfirmedCopiesAreClearedBeforeUnknownOnesWhenFull() async throws {
        let store = try historyStore("a")
        try saveHistory(store, node: "a", id: "z-stored")
        try store.setCloudHistorySyncEnabled(true)
        var stored = Set<String>()
        // 模拟配额已满：带有新增记录的批次整批拒绝
        let client = sync(store, supportsHistory: true) { cursor, records in
            let added = records.filter { !stored.contains($0.recordID) }.count
            if stored.count > 0 && added > 0 { throw Rejection.quota }
            stored.formUnion(records.map(\.recordID))
            return CloudPage(cursor: cursor, records: [], hasMore: false)
        }
        _ = try await client.run(session: session, epoch: store.clusterDataEpoch(), live: nil)
        try saveHistory(store, node: "a", id: "a-lost", text: syntheticBody(100_000))
        // 发送前已登记块数，请求没有到达服务端
        try store.writeHistory {
            try HistorySQLite.run($0, "INSERT INTO history_uploads SELECT owner, provider, 'a-lost', 3, revision, 0 FROM history_uploads", [])
        }
        try store.setCloudHistorySyncEnabled(false)
        _ = try await client.run(session: session, epoch: store.clusterDataEpoch(), live: nil)
        let left = try store.writeHistory {
            try HistorySQLite.query($0, "SELECT session_id FROM history_uploads WHERE chunks > 0") { $0.text(0) ?? "" }
        }
        XCTAssertEqual(left, ["a-lost"], "确认存在的副本不能被未知的块挡住")
    }

    func testDeletedLocalHistoryIsClearedWhileSyncRemainsEnabled() async throws {
        let store = try historyStore("a")
        let key = try saveHistory(store, node: "a")
        try store.setCloudHistorySyncEnabled(true)
        var sent: [HistorySync.Chunk] = []
        let client = sync(store, supportsHistory: true, inspectStreams: { XCTAssertEqual($0, ["history"]) }) {
            sent += try $1.map(self.historyChunk)
            return CloudPage(cursor: $0 + Int64($1.count), records: $1, hasMore: false)
        }
        _ = try await client.run(session: session, epoch: store.clusterDataEpoch(), live: nil)
        let uploadedRevision = try XCTUnwrap(historyState(store).first?.2)
        _ = try HistoryArchive(store: store).save(nil, remove: key)
        XCTAssertEqual(try historyState(store).map(\.2), [uploadedRevision + 1])
        _ = try await client.run(session: session, epoch: store.clusterDataEpoch(), live: nil)
        XCTAssertEqual(sent.map(\.index), [1, 0, 1, 0])
        XCTAssertEqual(sent.map(\.part.isEmpty), [false, false, true, true])
        XCTAssertEqual(try historyState(store).map(\.1), [0])
    }

    func testHistoryStreamCombinationsAndUnsupportedServer() async throws {
        for (sessions, history, expected) in [(false, false, nil), (true, false, ["sessions"]),
                                                (false, true, ["history"]), (true, true, ["sessions", "history"])] {
            let store = self.store("a")
            if sessions { try store.setCloudSessionSyncEnabled(true) }
            if history { try store.setCloudHistorySyncEnabled(true) }
            let client = sync(store, supportsHistory: true, inspectStreams: { XCTAssertEqual($0, expected) }) {
                CloudPage(cursor: $0, records: $1, hasMore: false)
            }
            let result = try await client.run(session: session, epoch: store.clusterDataEpoch(), live: nil)
            XCTAssertEqual(result.historySupported, sessions || history)
        }

        let sender = try historyStore("a")
        try saveHistory(sender, node: "a")
        try sender.setCloudHistorySyncEnabled(true)
        let old = sync(sender, inspectStreams: { XCTAssertEqual($0, ["history"]) }) { cursor, records in
            XCTAssertTrue(records.isEmpty)
            return CloudPage(cursor: cursor, records: [], hasMore: false)
        }
        let unsupported = try await old.run(session: session, epoch: sender.clusterDataEpoch(), live: nil)
        XCTAssertFalse(unsupported.historySupported)
        XCTAssertTrue(try historyState(sender).isEmpty)

        try saveHistory(sender, node: "a", id: "still-active", updatedAt: Date())
        let publish = sync(sender, supportsHistory: true) { cursor, records in
            if !records.isEmpty {
                XCTAssertEqual(Set(try records.map(self.historyChunk).map(\.sessionID)), ["chat", "still-active"], "仍在聊的会话也要上传")
            }
            return CloudPage(cursor: cursor + Int64(records.count), records: records, hasMore: false)
        }
        _ = try await publish.run(session: session, epoch: sender.clusterDataEpoch(), live: nil)
        try sender.setCloudHistorySyncEnabled(false)
        let clear = sync(sender, supportsHistory: true, inspectStreams: { XCTAssertEqual($0, []) }) {
            CloudPage(cursor: $0 + Int64($1.count), records: $1, hasMore: false)
        }
        _ = try await clear.run(session: session, epoch: sender.clusterDataEpoch(), live: nil)
        XCTAssertEqual(try historyState(sender).map(\.1), [0, 0])

        try sender.setCloudHistorySyncEnabled(true)
        XCTAssertEqual(try sender.cloudPending(ifEpoch: sender.clusterDataEpoch()).cursor, 0)
        let republish = sync(sender, supportsHistory: true) {
            CloudPage(cursor: $0 + Int64($1.count), records: $1, hasMore: false)
        }
        _ = try await republish.run(session: session, epoch: sender.clusterDataEpoch(), live: nil)
        try sender.setCloudSessionSyncEnabled(true)
        try sender.setCloudHistorySyncEnabled(false)
        let clearWithSessions = sync(sender, supportsHistory: true, inspectStreams: { XCTAssertEqual($0, ["sessions"]) }) {
            CloudPage(cursor: $0 + Int64($1.count), records: $1, hasMore: false)
        }
        _ = try await clearWithSessions.run(session: session, epoch: sender.clusterDataEpoch(), live: nil)
        XCTAssertEqual(try historyState(sender).map(\.1), [0, 0])
    }

    func testBadHistoryRecordsDoNotBlockUsageOrLive() async throws {
        let store = self.store("b")
        try store.setCloudHistorySyncEnabled(true)
        let cipher = try AccountCrypto.RecordCipher(session.secret)
        let key = ClusterSnapshotKey(originNodeID: "a", day: "2026-12-14", provider: "codex")
        let usage = try CloudSync.Payload.usage(snapshot: ClusterUsageSnapshot(
            key: key, revision: 1, observedAt: Date(), models: ["gpt": 7])).seal(cipher)
        let live = try CloudSync.Payload.live(status: ClusterLiveStatus(
            nodeID: "a", nodeName: "Mac", observedAt: Date(), claude: AgentStatus(),
            codex: AgentStatus(), gemini: AgentStatus())).seal(cipher)
        let records = [
            CloudRecord(recordID: String(repeating: "1", count: 64), revision: 1, sealed: "invalid", stream: "history"),
            try CloudSync.Payload.history(chunk: .init(nodeID: "a", provider: "unknown", sessionID: "unknown",
                                                      index: 0, revision: 1, part: Data([1]))).seal(cipher),
            try CloudSync.Payload.history(chunk: .init(nodeID: "a", provider: "codex", sessionID: "broken",
                                                      index: 0, revision: 1, part: Data([2]))).seal(cipher),
            usage, live
        ]
        let client = sync(store, supportsHistory: true) { _, _ in
            CloudPage(cursor: Int64(records.count), records: records, hasMore: false)
        }
        let result = try await client.run(session: session, epoch: store.clusterDataEpoch(), live: nil)
        XCTAssertEqual(result.live.map(\.nodeID), ["a"])
        XCTAssertEqual(store.clusterSnapshots(keys: [key]).first?.models, ["gpt": 7])
        XCTAssertEqual(try store.cloudPending(ifEpoch: store.clusterDataEpoch()).cursor, Int64(records.count))
        XCTAssertEqual(try store.writeHistory {
            try HistorySQLite.query($0, "SELECT count(*) FROM history_sessions") { $0.integer(0) }
        }, [0])
    }

    func testHistoryAccountTransitionsAndInvalidCursorRetransmit() async throws {
        let store = try historyStore("a")
        let local = try saveHistory(store, node: "a")
        let owner = CloudIdentity.active(session).owner
        let old = ClusterCredentials(nodeID: "a", nodeName: "a")
        var active = old
        active.cloud = .active(session)
        try store.saveCloudCredentials(active, replacing: old)
        try store.setCloudHistorySyncEnabled(true)
        try saveHistory(store, node: "c")
        var records: [CloudRecord] = []
        var rejected = false
        let client = sync(store, supportsHistory: true) { cursor, batch in
            if !batch.isEmpty {
                records += batch
                return CloudPage(cursor: cursor + Int64(batch.count), records: batch, hasMore: false)
            }
            if cursor == 2 && !rejected {
                rejected = true
                throw Rejection.invalidCursor
            }
            return CloudPage(cursor: cursor, records: [], hasMore: false)
        }
        for _ in 0..<2 {
            _ = try await client.run(session: session, epoch: store.clusterDataEpoch(), live: nil)
        }
        XCTAssertTrue(rejected)
        XCTAssertEqual(try HistoryArchive(store: store).sessions().map(\.key.nodeID).sorted(), ["a", "c"], "游标失效不删除已下载的对话")
        try store.writeHistory { try HistoryArchive.delete($0, key: HistoryKey(nodeID: "c", provider: .codex, sessionID: "chat")) }
        XCTAssertEqual(records.count, 4)
        XCTAssertGreaterThan(records[2].revision, records[1].revision)
        XCTAssertEqual(try historyState(store).map(\.3), [true])

        let archive = HistoryArchive(store: store)
        let downloaded = HistoryKey(nodeID: "b", provider: .codex, sessionID: "downloaded")
        store.upsertClusterNode(ClusterNodeRecord(nodeID: "b", name: "书房 iMac", endpoint: nil, lastSeenAt: nil, lastSyncAt: nil))
        for identity in [CloudIdentity.expired(owner), .signedOut(owner),
                         .active(CloudSession(email: "other@gmail.com", token: "other", secret: .generate(timezone: "UTC")))] {
            try saveHistory(store, node: "b", id: "downloaded")
            let epoch = store.clusterDataEpoch()
            let part = HistorySync.Chunk(nodeID: "b", provider: "codex", sessionID: "partial", index: 1,
                                         revision: 1, part: Data([1]))
            try store.applyCloudPage(cursor: 20, snapshots: [], live: [], history: [part], acknowledged: [], ifEpoch: epoch)
            var next = active
            next.cloud = identity
            try store.saveCloudCredentials(next, replacing: active)
            let same = identity.owner == owner
            XCTAssertEqual(Set(try archive.sessions().map(\.key)), [local, downloaded])
            XCTAssertEqual(try archive.messages(for: downloaded).last?.text, "合成正文")
            XCTAssertEqual(try store.cloudPending(ifEpoch: store.clusterDataEpoch()).cursor, same ? 20 : 0)
            XCTAssertEqual(try store.writeHistory {
                try HistorySQLite.query($0, "SELECT count(*) FROM history_parts") { $0.integer(0) }
            }, [same ? 1 : 0])
            XCTAssertEqual(store.cloudHistorySyncEnabled, same)
            active = next
        }
        XCTAssertFalse(store.clusterNodes().contains { $0.nodeID == "b" })
        XCTAssertEqual(try archive.deviceNames(), ["b": "书房 iMac"])
        try store.setCloudHistorySyncEnabled(true)
        let other = try XCTUnwrap(active.cloud?.session)
        var uploaded: [CloudRecord] = []
        let otherClient = sync(store, supportsHistory: true) {
            uploaded += $1
            return CloudPage(cursor: $0 + Int64($1.count), records: $1, hasMore: false)
        }
        _ = try await otherClient.run(session: other, epoch: store.clusterDataEpoch(), live: nil)
        let otherCipher = try AccountCrypto.RecordCipher(other.secret)
        let nodes = try uploaded.map { record -> String? in
            let data = try otherCipher.open(record.sealed, recordID: record.recordID, revision: record.revision)
            guard case .history(let chunk) = try ClusterCrypto.decoder.decode(CloudSync.Payload.self, from: data) else { return nil }
            return chunk.nodeID
        }
        XCTAssertEqual(Set(nodes), ["a"], "旧账户其他设备的对话不能传给新账户")
        XCTAssertEqual(Set(try historyState(store).map(\.0)), [
            try UsageStore.cloudOwnerDigest(owner), try UsageStore.cloudOwnerDigest(CloudIdentity.active(other).owner)
        ])
    }
}
