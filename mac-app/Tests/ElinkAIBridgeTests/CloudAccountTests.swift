import SQLite3
import XCTest
@testable import ElinkAIBridge

final class CloudAccountTests: XCTestCase {
    private let day = "2026-12-14"

    private func makeStore() throws -> UsageStore {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return UsageStore(path: directory.appendingPathComponent("usage.db").path)
    }

    private func session(_ email: String = "first@gmail.com") -> CloudSession {
        CloudSession(email: email, token: UUID().uuidString, secret: .generate(timezone: TimeZone.current.identifier))
    }

    private func seed(_ store: UsageStore) throws {
        store.record(day: day, provider: "claude", models: ["opus": 10], expectedBucketTimeZone: nil)
        let remote = ClusterUsageSnapshot(
            key: ClusterSnapshotKey(originNodeID: "remote", day: day, provider: "claude"),
            revision: 7, observedAt: Date(), models: ["opus": 40],
            hours: ["4": ["opus": 40]], categories: ["opus": ["input": 40]])
        let merged = try XCTUnwrap(store.mergeClusterSnapshots([remote], ifEpoch: store.clusterDataEpoch()))
        XCTAssertEqual(merged.count, 1)
    }

    @MainActor
    func testMigrationAndAccountSwitchKeepOnlyIntendedHistory() throws {
        let store = try makeStore()
        let legacy = ClusterCredentials(nodeID: "local", nodeName: "Local", clusterID: "old",
                                        clusterSecret: Data(repeating: 7, count: 32).base64EncodedString())
        let manager = ClusterManager(store: store, credentials: legacy)
        try seed(store)
        let first = session()
        let legacyEpoch = store.clusterDataEpoch()
        try manager.setCloudIdentity(.active(first))
        let migrated = try ClusterCrypto.decoder.decode(ClusterCredentials.self, from: XCTUnwrap(store.clusterCredentialsData()))
        XCTAssertNil(migrated.clusterID)
        XCTAssertNil(migrated.clusterSecret)
        XCTAssertTrue(manager.enabled)
        XCTAssertNil(store.mergeClusterSnapshots([], ifEpoch: legacyEpoch))
        let epoch = store.clusterDataEpoch()
        let initial = try store.cloudPending(ifEpoch: epoch)
        XCTAssertEqual(initial.descriptors.count, 2)
        try store.applyCloudPage(cursor: 18, snapshots: [], live: [],
                                 acknowledged: initial.descriptors, ifEpoch: epoch)
        try manager.setCloudIdentity(.signedOut(CloudIdentity.active(first).owner))
        XCTAssertFalse(manager.enabled)
        let signedOut = try ClusterCrypto.decoder.decode(ClusterCredentials.self, from: XCTUnwrap(store.clusterCredentialsData()))
        XCTAssertNil(signedOut.clusterSecret)
        XCTAssertNil(signedOut.cloud?.session)
        try manager.setCloudIdentity(.active(first))
        let same = try store.cloudPending(ifEpoch: store.clusterDataEpoch())
        XCTAssertEqual(same.cursor, 18)
        XCTAssertTrue(same.descriptors.isEmpty)
        try manager.setCloudIdentity(.active(session("second@gmail.com")))
        let other = try store.cloudPending(ifEpoch: store.clusterDataEpoch())
        XCTAssertEqual(other.cursor, 0)
        XCTAssertEqual(other.descriptors.map { $0.key.originNodeID }, ["local"])
        XCTAssertEqual(store.clusterUsage(provider: "claude", since: day).map(\.tokens), [10])
        XCTAssertThrowsError(try store.applyCloudPage(cursor: 19, snapshots: [], live: [], acknowledged: [], ifEpoch: epoch))
        let remote = ClusterUsageSnapshot(key: .init(originNodeID: "remote", day: day, provider: "claude"),
                                          revision: 1, observedAt: Date(), models: ["opus": 8])
        try store.applyCloudPage(cursor: 1, snapshots: [remote], live: [], acknowledged: [], ifEpoch: store.clusterDataEpoch())
        let received = try XCTUnwrap(store.clusterSnapshots(keys: [remote.key]).first)
        XCTAssertTrue(received.hours?.isEmpty ?? true)
        XCTAssertTrue(received.categories?.isEmpty ?? true)
        try manager.setCloudIdentity(.active(session("second@gmail.com")))
        XCTAssertEqual(try store.cloudPending(ifEpoch: store.clusterDataEpoch()).cursor, 0)
        XCTAssertEqual(store.clusterManifest().count, 1)
    }

    @MainActor
    func testCodeCooldownOnlyBlocksSameEmailAfterSuccess() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudAPIStub.self]
        let manager = ClusterManager(store: try makeStore(), cloudAPI: CloudAPI(session: URLSession(configuration: config)))
        defer { CloudAPIStub.handler = nil }
        CloudAPIStub.handler = { _ in throw URLError(.notConnectedToInternet) }
        let failed = await manager.cloud.sendCode(email: "first@gmail.com")
        XCTAssertFalse(failed)

        var requests = 0
        CloudAPIStub.handler = { _ in
            requests += 1
            return (202, "")
        }
        let email = "first@gmail.com"
        let before = ContinuousClock.now
        let sent = await manager.cloud.sendCode(email: email)
        let after = ContinuousClock.now
        let other = await manager.cloud.sendCode(email: "other@gmail.com")
        let duplicate = await manager.cloud.sendCode(email: " FIRST@gmail.com ")
        XCTAssertTrue(sent)
        XCTAssertTrue(other)
        XCTAssertFalse(duplicate)
        XCTAssertEqual(requests, 2)

        let deadline = try XCTUnwrap(manager.cloud.resendDeadline(for: email))
        XCTAssertGreaterThanOrEqual(deadline, before + .seconds(60))
        XCTAssertLessThanOrEqual(deadline, after + .seconds(60))
        XCTAssertEqual(manager.cloud.resendSeconds(for: email, at: deadline - .seconds(60)), 60)
        XCTAssertEqual(manager.cloud.resendSeconds(for: email, at: deadline - .seconds(59)), 59)
        XCTAssertEqual(manager.cloud.resendSeconds(for: email, at: deadline - .milliseconds(1)), 1)
        XCTAssertEqual(manager.cloud.resendSeconds(for: email, at: deadline), 0)
    }

    @MainActor
    func testSyncRefreshesSignedInDevicesAndKeepsLastListOnFailure() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudAPIStub.self]
        let manager = ClusterManager(store: try makeStore(),
                                     credentials: .init(nodeID: "local", nodeName: "Local", cloud: .active(session())),
                                     cloudAPI: CloudAPI(session: URLSession(configuration: config)))
        let local = #"{"id":"local","name":"Mac","last_seen_at":42}"#
        let mini = #"{"id":"mini","name":"Mini","last_seen_at":43}"#
        var reply = (200, #"{"devices":[\#(local)]}"#)
        CloudAPIStub.handler = { request in
            if request.url?.path == "/v1/sync" {
                return (200, #"{"records":[],"cursor":0,"has_more":false}"#)
            }
            XCTAssertEqual(request.url?.path, "/v1/devices")
            return reply
        }
        defer { CloudAPIStub.handler = nil }
        let cloud = manager.cloud
        await cloud.refreshDevices()
        XCTAssertEqual(cloud.devices.map(\.id), ["local"])

        reply = (200, #"{"devices":[\#(local),\#(mini)]}"#)
        await cloud.syncNow()
        XCTAssertEqual(cloud.devices.map(\.id), ["local", "mini"])

        reply = (503, "{}")
        let synced = await cloud.syncNow()
        XCTAssertTrue(synced)
        XCTAssertNotNil(cloud.lastSync)
        XCTAssertEqual(cloud.devices.map(\.id), ["local", "mini"])

        reply = (200, #"{"devices":[\#(local)]}"#)
        await cloud.syncNow()
        XCTAssertEqual(cloud.devices.map(\.id), ["local"])

        reply = (401, "{}")
        let revoked = await cloud.syncNow()
        XCTAssertFalse(revoked)
        XCTAssertTrue(cloud.needsLogin)
        XCTAssertTrue(cloud.devices.isEmpty)
    }

    @MainActor
    func testOfflineThenRevocationKeepsLocalHistoryAndPersistsExpiredState() async throws {
        let store = try makeStore()
        let account = session()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudAPIStub.self]
        let api = CloudAPI(session: URLSession(configuration: config))
        let manager = ClusterManager(store: store, credentials: .init(nodeID: "local", nodeName: "Local",
                                                                     cloud: .active(account)), cloudAPI: api)
        try seed(store)
        defer { CloudAPIStub.handler = nil }
        CloudAPIStub.handler = { _ in throw URLError(.notConnectedToInternet) }
        let offline = await manager.cloud.syncNow()
        XCTAssertFalse(offline)
        XCTAssertTrue(manager.cloud.signedIn)
        XCTAssertEqual(try store.cloudPending(ifEpoch: store.clusterDataEpoch()).descriptors.count, 2)
        CloudAPIStub.handler = { _ in (401, "{}") }
        let revoked = await manager.cloud.syncNow()
        XCTAssertFalse(revoked)
        XCTAssertTrue(manager.cloud.needsLogin)
        XCTAssertFalse(manager.enabled)
        XCTAssertEqual(store.usage(provider: "claude", since: day).map(\.tokens), [10])
        let restarted = ClusterManager(store: store, cloudAPI: api)
        XCTAssertTrue(restarted.cloud.needsLogin)
        XCTAssertEqual(restarted.cloud.email, account.email)
        XCTAssertNil(restarted.cloud.identity?.session)
        XCTAssertFalse(restarted.enabled)
    }

    @MainActor
    func testLogoutOfAlreadyRemovedDeviceClearsLocalSecrets() async throws {
        let store = try makeStore()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudAPIStub.self]
        let account = session()
        let manager = ClusterManager(store: store, credentials: .init(nodeID: "local", nodeName: "Local",
                                                                     cloud: .active(account)),
                                     cloudAPI: CloudAPI(session: URLSession(configuration: config)))
        CloudAPIStub.handler = { request in
            XCTAssertEqual(request.url?.path, "/v1/devices/local")
            XCTAssertEqual(request.httpMethod, "DELETE")
            return (401, "{}")
        }
        defer { CloudAPIStub.handler = nil }
        let result = await manager.cloud.logout()
        XCTAssertTrue(result)
        XCTAssertFalse(manager.cloud.signedIn)
        XCTAssertFalse(manager.cloud.needsLogin)
        let saved = try XCTUnwrap(store.clusterCredentialsData())
        let credentials = try ClusterCrypto.decoder.decode(ClusterCredentials.self, from: saved)
        XCTAssertNil(credentials.cloud?.session)
        XCTAssertNil(credentials.clusterSecret)
        XCTAssertEqual(credentials.cloud?.owner.email, account.email)
    }

    @MainActor
    func testTwoProcessesCannotMoveCachedHistoryToAnotherAccount() throws {
        let path = NSTemporaryDirectory() + UUID().uuidString + ".db"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let a = UsageStore(path: path)
        let local = ClusterCredentials(nodeID: "local", nodeName: "Local")
        XCTAssertTrue(a.saveClusterCredentialsData(try ClusterCrypto.encoder.encode(local)))
        let b = UsageStore(path: path)
        let first = ClusterManager(store: a)
        let stale = ClusterManager(store: b)
        let epoch = b.clusterDataEpoch()
        let account = session()
        try first.setCloudIdentity(.active(account))
        try seed(a)
        XCTAssertThrowsError(try stale.setCloudIdentity(.active(session("other@gmail.com"))))
        XCTAssertFalse(b.hasCurrentSyncIdentity())
        XCTAssertNil(b.mergeClusterSnapshots([], ifEpoch: epoch))
        XCTAssertThrowsError(try b.cloudPending(ifEpoch: epoch))
        XCTAssertThrowsError(try b.cloudSnapshots(keys: a.clusterManifest().map(\.key), ifEpoch: epoch))
        XCTAssertThrowsError(try b.applyCloudPage(cursor: 11, snapshots: [], live: [], acknowledged: [], ifEpoch: epoch))
        let restored = ClusterManager(store: UsageStore(path: path))
        XCTAssertEqual(restored.cloud.email, account.email)
        XCTAssertEqual(try a.cloudPending(ifEpoch: a.clusterDataEpoch()).cursor, 0)
    }

    @MainActor
    func testOldProcessReadsOnlyItsOwnUsageAfterAnotherProcessSwitchesAccount() async throws {
        let path = NSTemporaryDirectory() + UUID().uuidString + ".db"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let a = UsageStore(path: path)
        let manager = ClusterManager(store: a, credentials: .init(nodeID: "local", nodeName: "Local"))
        try manager.setCloudIdentity(.active(session()))
        let b = UsageStore(path: path)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudAPIStub.self]
        CloudAPIStub.handler = { _ in
            XCTFail("Stale process made a request")
            return (401, "{}")
        }
        defer { CloudAPIStub.handler = nil }
        let stale = ClusterManager(store: b, cloudAPI: CloudAPI(session: URLSession(configuration: config)))
        XCTAssertTrue(stale.cloud.signedIn)
        try manager.setCloudIdentity(.active(session("new@gmail.com")))
        try seed(a)
        a.recordHourly(day: day, provider: "claude", hours: [7: ["opus": 10]], expectedBucketTimeZone: nil)
        a.recordModelCategories(day: day, provider: "claude", usage: ["opus": ["output": 10]],
                                expectedBucketTimeZone: nil)
        XCTAssertEqual(a.usage(provider: "claude", since: day).map(\.tokens).sorted(), [10, 40])
        XCTAssertEqual(b.usage(provider: "claude", since: day).map(\.tokens), [10])
        XCTAssertEqual(b.hourlyUsage(provider: "claude", day: day).map(\.tokens), [10])
        XCTAssertEqual(b.modelCategoryUsage(provider: "claude", since: day).map(\.tokens), [10])
        XCTAssertTrue(b.clusterUsage(provider: "claude", since: day, nodeID: "remote").isEmpty)
        XCTAssertTrue(b.clusterHourlyUsage(provider: "claude", day: day).isEmpty)
        XCTAssertTrue(b.clusterModelCategoryUsage(provider: "claude", since: day, nodeID: "remote").isEmpty)
        XCTAssertTrue(b.clusterManifest().isEmpty)
        XCTAssertTrue(b.clusterSnapshots(keys: a.clusterManifest().map(\.key)).isEmpty)
        let local = BridgeSnapshot()
        XCTAssertEqual(stale.aggregate(local: local).cluster, local.cluster)
        let synced = await stale.cloud.syncNow()
        XCTAssertFalse(synced)
        XCTAssertNotNil(stale.cloud.errorMessage)
    }

    @MainActor
    func testDamagedCredentialsCannotTurnRemoteDataIntoMigration() throws {
        let store = try makeStore()
        XCTAssertTrue(store.saveClusterCredentialsData(Data("corrupt".utf8)))
        let manager = ClusterManager(store: store)
        XCTAssertEqual(store.clusterCredentialsData(), Data("corrupt".utf8))
        XCTAssertThrowsError(try manager.setCloudIdentity(.active(session())))
    }

    @MainActor
    func testOriginalBeatsLegacyCopyEvenWhenOriginalLogsInLast() throws {
        let a = try makeStore()
        let b = try makeStore()
        func legacy(_ node: String) -> ClusterCredentials {
            .init(nodeID: node, nodeName: node, clusterID: "legacy",
                  clusterSecret: Data(repeating: 2, count: 32).base64EncodedString())
        }
        let first = ClusterManager(store: a, credentials: legacy("a"))
        let second = ClusterManager(store: b, credentials: legacy("b"))
        b.record(day: day, provider: "claude", models: ["opus": 8], expectedBucketTimeZone: nil)
        b.recordHourly(day: day, provider: "claude", hours: [9: ["opus": 8]], expectedBucketTimeZone: nil)
        let original = try XCTUnwrap(b.clusterManifest().first)
        let copy = ClusterUsageSnapshot(key: original.key, revision: original.revision, observedAt: Date(),
                                        models: ["opus": 8])
        _ = a.mergeClusterSnapshots([copy], ifEpoch: a.clusterDataEpoch())
        let login = session()
        try first.setCloudIdentity(.active(login))
        try second.setCloudIdentity(.active(login))
        let old = try XCTUnwrap(a.clusterManifest().first)
        let latest = try XCTUnwrap(b.clusterManifest().first)
        XCTAssertEqual(old.revision, original.revision)
        XCTAssertGreaterThan(latest.revision, old.revision)
        let full = try XCTUnwrap(b.clusterSnapshots(keys: [latest.key]).first)
        let c = try makeStore()
        c.configureClusterStorage(nodeID: "c", nodeName: "C", aggregationEnabled: true)
        let winner = latest.revision > old.revision ? full : copy
        try c.applyCloudPage(cursor: 2, snapshots: [winner], live: [], acknowledged: [], ifEpoch: c.clusterDataEpoch())
        XCTAssertEqual(c.clusterSnapshots(keys: [latest.key]).first?.hours?["9"], ["opus": 8])
    }

    func testDetailChangesAfterUploadAreNotLost() throws {
        let store = try makeStore()
        store.configureClusterStorage(nodeID: "local", nodeName: "Local", aggregationEnabled: true)
        store.record(day: day, provider: "claude", models: ["opus": 10], expectedBucketTimeZone: nil)
        let epoch = store.clusterDataEpoch()
        func confirm(_ cursor: Int64) throws {
            let pending = try store.cloudPending(ifEpoch: epoch)
            XCTAssertEqual(pending.descriptors.count, 1)
            try store.applyCloudPage(cursor: cursor, snapshots: [], live: [],
                                     acknowledged: pending.descriptors, ifEpoch: epoch)
        }
        try confirm(1)
        store.recordHourly(day: day, provider: "claude", hours: [10: ["opus": 10]], expectedBucketTimeZone: nil)
        try confirm(2)
        store.recordModelCategories(day: day, provider: "claude", usage: ["opus": ["input": 10]],
                                    expectedBucketTimeZone: nil)
        try confirm(3)
        for index in 1...2 {
            XCTAssertTrue(store.backfillModelCategories(expectedTimeZone: nil,
                usage: ["claude": [day: ["opus": ["input": 8, "output": 2]]]]))
            if index == 1 { try confirm(4) }
        }
        XCTAssertTrue(try store.cloudPending(ifEpoch: epoch).descriptors.isEmpty)
    }

    func testRejectedCursorWriteRollsBackSnapshotsAndAcknowledgements() throws {
        let path = NSTemporaryDirectory() + UUID().uuidString + ".db"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let store = UsageStore(path: path)
        store.configureClusterStorage(nodeID: "local", nodeName: "Local", aggregationEnabled: true)
        store.record(day: day, provider: "claude", models: ["opus": 1], expectedBucketTimeZone: nil)
        let epoch = store.clusterDataEpoch()
        let initial = try store.cloudPending(ifEpoch: epoch)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
        CREATE TRIGGER reject_cursor BEFORE INSERT ON usage_metadata WHEN NEW.key = 'cloud_cursor'
        BEGIN SELECT RAISE(ABORT, 'blocked'); END
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        let remote = ClusterUsageSnapshot(key: .init(originNodeID: "other", day: day, provider: "codex"),
                                          revision: 1, observedAt: Date(), models: ["model": 12])
        XCTAssertThrowsError(try store.applyCloudPage(cursor: 8, snapshots: [remote], live: [],
                                                      acknowledged: initial.descriptors, ifEpoch: epoch))
        XCTAssertTrue(store.clusterSnapshots(keys: [remote.key]).isEmpty)
        let after = try store.cloudPending(ifEpoch: epoch)
        XCTAssertEqual(after.cursor, 0)
        XCTAssertEqual(after.descriptors, initial.descriptors)
    }
}
