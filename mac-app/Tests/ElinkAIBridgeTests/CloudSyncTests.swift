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
        return store
    }

    private func sync(_ store: UsageStore, supportsSessions: Bool = true,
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
                XCTAssertTrue(supportsSessions)
                XCTAssertTrue(upload.records.allSatisfy { $0.stream == "sessions" })
            }
            let page: CloudPage
            do {
                page = try reply(upload.cursor, upload.records)
            } catch let rejection as Rejection {
                let body = rejection == .invalidCursor ? #"{"error":"invalid_request","field":"cursor"}"# : ""
                return (rejection.rawValue, body)
            }
            let advertised = supportsSessions && upload.streams != nil
            let response = Response(supported_streams: advertised ? (page.supportedStreams ?? ["sessions"]) : nil,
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
