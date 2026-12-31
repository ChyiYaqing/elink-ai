import CryptoKit
import XCTest
@testable import ElinkAIBridge

final class ClusterTests: XCTestCase {
    // 断言依赖中文文案；语言默认跟随系统，这里固定为中文保证在英文系统的 CI 上稳定
    override func setUp() {
        super.setUp()
        UserDefaults.standard.set(AppLanguage.chinese.rawValue, forKey: AppLanguage.defaultsKey)
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: AppLanguage.defaultsKey)
        super.tearDown()
    }

    private func store(_ name: String = UUID().uuidString) -> (UsageStore, String) {
        let path = NSTemporaryDirectory() + "elink-cluster-\(name).db"
        try? FileManager.default.removeItem(atPath: path)
        return (UsageStore(path: path), path)
    }

    private func credentials(node: String, secret: Data = Data(repeating: 7, count: 32)) -> ClusterCredentials {
        ClusterCredentials(
            nodeID: node,
            nodeName: "Mac \(node)",
            clusterID: "cluster-test",
            clusterSecret: secret.base64EncodedString(),
            timezone: "Asia/Singapore"
        )
    }

    func testLocalClusterSnapshotReplacesCompleteModelSetAndIncrementsRevision() {
        let (store, path) = store()
        defer { try? FileManager.default.removeItem(atPath: path) }
        store.configureClusterStorage(nodeID: "node-a", nodeName: "Mac A", aggregationEnabled: true)

        store.record(day: "2026-07-15", provider: "claude",
                     models: ["opus": 10, "sonnet": 20], expectedBucketTimeZone: nil)
        XCTAssertEqual(store.clusterManifest().first?.revision, 1)
        XCTAssertEqual(store.clusterUsage(provider: "claude", since: "2026-07-15").count, 2)

        store.record(day: "2026-07-15", provider: "claude", models: ["sonnet": 25],
                     expectedBucketTimeZone: nil)
        XCTAssertEqual(store.clusterManifest().first?.revision, 2)
        XCTAssertEqual(store.clusterUsage(provider: "claude", since: "2026-07-15"), [
            DailyModelUsage(
                day: "2026-07-15", provider: "claude", model: "sonnet",
                tokens: 25, nodeID: "node-a"
            ),
        ])

        // 空集来自暂时读不到日志的场景，不能清掉已有快照或推高 revision
        store.record(day: "2026-07-15", provider: "claude", models: [:],
                     expectedBucketTimeZone: nil)
        XCTAssertEqual(store.clusterManifest().first?.revision, 2)
        XCTAssertEqual(store.clusterUsage(provider: "claude", since: "2026-07-15").first?.tokens, 25)
    }

    func testLiveRecordPreservesResidueFromDeletedLogs() {
        let (store, path) = store()
        defer { try? FileManager.default.removeItem(atPath: path) }
        store.configureClusterStorage(nodeID: "node-a", nodeName: "Mac A", aggregationEnabled: false)
        store.record(day: "2026-07-15", provider: "claude",
                     models: ["opus": 10, "sonnet": 20], expectedBucketTimeZone: nil,
                     preservingResidue: true)

        // 当日部分日志被删后重算变小：opus 整体消失、sonnet 缩水，二者都按残差保留
        store.record(day: "2026-07-15", provider: "claude",
                     models: ["sonnet": 15], expectedBucketTimeZone: nil,
                     preservingResidue: true)

        let rows = store.usage(provider: "claude", since: "2026-07-15")
        XCTAssertEqual(
            Dictionary(uniqueKeysWithValues: rows.map { ($0.model, $0.tokens) }),
            ["opus": 10, "sonnet": 20]
        )
    }

    /// 分类分布必须随快照落库，否则远端节点的用量算不出金额
    func testRemoteSnapshotCarriesTheCategoryBreakdown() {
        let (store, path) = store()
        defer { try? FileManager.default.removeItem(atPath: path) }
        store.configureClusterStorage(nodeID: "node-a", nodeName: "Mac A", aggregationEnabled: true)
        let key = ClusterSnapshotKey(originNodeID: "node-b", day: "2026-07-15", provider: "claude")
        _ = store.mergeClusterSnapshots([ClusterUsageSnapshot(
            key: key, revision: 1, observedAt: Date(),
            models: ["claude-opus-5": 300],
            categories: ["claude-opus-5": ["input": 100, "output": 200]]
        )], ifEpoch: store.clusterDataEpoch())

        let stored = store.clusterSnapshots(keys: [key]).first
        XCTAssertEqual(stored?.categories?["claude-opus-5"], ["input": 100, "output": 200])
    }

    /// 内容哈希只覆盖 models：把分类算进去，新旧版本对同一份用量会算出不同哈希，
    /// 混版集群从此互相不认。
    func testContentHashIgnoresTheCategoryBreakdown() {
        let key = ClusterSnapshotKey(originNodeID: "node-b", day: "2026-07-15", provider: "claude")
        let observedAt = Date()
        let bare = ClusterUsageSnapshot(key: key, revision: 1, observedAt: observedAt,
                                        models: ["claude-opus-5": 300])
        let detailed = ClusterUsageSnapshot(
            key: key, revision: 1, observedAt: observedAt,
            models: ["claude-opus-5": 300],
            categories: ["claude-opus-5": ["input": 100, "output": 200]]
        )
        XCTAssertEqual(bare.descriptor.contentHash, detailed.descriptor.contentHash)
    }

    /// 老节点不发分类（nil），不能把已经收到的那份抹掉——nil 与空字典意思不同
    func testSnapshotWithoutCategoriesKeepsThePreviousBreakdown() {
        let (store, path) = store()
        defer { try? FileManager.default.removeItem(atPath: path) }
        store.configureClusterStorage(nodeID: "node-a", nodeName: "Mac A", aggregationEnabled: true)
        let key = ClusterSnapshotKey(originNodeID: "node-b", day: "2026-07-15", provider: "claude")
        _ = store.mergeClusterSnapshots([ClusterUsageSnapshot(
            key: key, revision: 1, observedAt: Date(),
            models: ["claude-opus-5": 300],
            categories: ["claude-opus-5": ["input": 100, "output": 200]]
        )], ifEpoch: store.clusterDataEpoch())
        // 老版本节点的后续快照：只有 models
        _ = store.mergeClusterSnapshots([ClusterUsageSnapshot(
            key: key, revision: 2, observedAt: Date(), models: ["claude-opus-5": 500]
        )], ifEpoch: store.clusterDataEpoch())

        let stored = store.clusterSnapshots(keys: [key]).first
        XCTAssertEqual(stored?.models["claude-opus-5"], 500)
        XCTAssertEqual(stored?.categories?["claude-opus-5"], ["input": 100, "output": 200])
    }

    func testRemoteSnapshotsAreIdempotentAndOlderRevisionCannotOverwrite() {
        let (store, path) = store()
        defer { try? FileManager.default.removeItem(atPath: path) }
        store.configureClusterStorage(nodeID: "node-a", nodeName: "Mac A", aggregationEnabled: true)
        let key = ClusterSnapshotKey(originNodeID: "node-b", day: "2026-07-15", provider: "codex")
        let current = ClusterUsageSnapshot(
            key: key, revision: 2, observedAt: Date(), models: ["gpt-5": 300]
        )
        XCTAssertEqual(store.mergeClusterSnapshots(
            [current], ifEpoch: store.clusterDataEpoch()
        )?.count, 1)
        XCTAssertEqual(store.mergeClusterSnapshots(
            [current], ifEpoch: store.clusterDataEpoch()
        )?.isEmpty, true)
        XCTAssertEqual(store.mergeClusterSnapshots([ClusterUsageSnapshot(
            key: key, revision: 1, observedAt: Date(), models: ["gpt-5": 999]
        )], ifEpoch: store.clusterDataEpoch())?.isEmpty, true)
        XCTAssertEqual(store.clusterUsage(provider: "codex", since: "2026-07-15").first?.tokens, 300)
    }

    func testRemoteSnapshotClaimingLocalOriginIsRejected() {
        let (store, path) = store()
        defer { try? FileManager.default.removeItem(atPath: path) }
        store.configureClusterStorage(nodeID: "node-a", nodeName: "Mac A", aggregationEnabled: true)
        store.record(day: "2026-07-15", provider: "claude", models: ["sonnet": 100],
                     expectedBucketTimeZone: nil)

        let forged = ClusterUsageSnapshot(
            key: ClusterSnapshotKey(originNodeID: "node-a", day: "2026-07-15", provider: "claude"),
            revision: 999,
            observedAt: Date(),
            models: ["sonnet": 1]
        )
        XCTAssertEqual(store.mergeClusterSnapshots(
            [forged], ifEpoch: store.clusterDataEpoch()
        )?.isEmpty, true)
        XCTAssertEqual(store.clusterUsage(provider: "claude", since: "2026-07-15").first?.tokens, 100)
        XCTAssertEqual(store.clusterManifest().first?.revision, 1)
    }

    func testResettingClusterDropsRemoteDataButPreservesLocalHistory() {
        let (store, path) = store()
        defer { try? FileManager.default.removeItem(atPath: path) }
        store.configureClusterStorage(nodeID: "node-a", nodeName: "Mac A", aggregationEnabled: true)
        store.record(day: "2026-07-15", provider: "claude", models: ["sonnet": 100],
                     expectedBucketTimeZone: nil)
        _ = store.mergeClusterSnapshots([ClusterUsageSnapshot(
            key: ClusterSnapshotKey(originNodeID: "node-b", day: "2026-07-15", provider: "claude"),
            revision: 1,
            observedAt: Date(),
            models: ["opus": 200]
        )], ifEpoch: store.clusterDataEpoch())

        store.resetRemoteClusterData(localNodeID: "node-a")

        let rows = store.clusterUsage(provider: "claude", since: "2026-07-15")
        XCTAssertEqual(rows.map(\.nodeID), ["node-a"])
        XCTAssertEqual(rows.first?.tokens, 100)
        XCTAssertEqual(store.clusterManifest().map(\.key.originNodeID), ["node-a"])
    }

    func testCredentialsPersistInSQLiteAndMigrateLegacyFallback() throws {
        let (usageStore, databasePath) = store()
        defer { try? FileManager.default.removeItem(atPath: databasePath) }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("elink-credentials-\(UUID().uuidString)", isDirectory: true)
        let fallbackURL = directory.appendingPathComponent("credentials.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let expected = credentials(node: "fallback-node")
        try ClusterCrypto.encoder.encode(expected).write(to: fallbackURL)
        let credentialStore = ClusterCredentialStore(
            store: usageStore, legacyFallbackURL: fallbackURL
        )

        XCTAssertEqual(credentialStore.loadOrCreate(), expected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fallbackURL.path))
        XCTAssertEqual(credentialStore.loadOrCreate(), expected)

        let replacement = credentials(node: "sqlite-node", secret: Data(repeating: 8, count: 32))
        try credentialStore.save(replacement)
        XCTAssertEqual(credentialStore.loadOrCreate(), replacement)
        let attributes = try FileManager.default.attributesOfItem(atPath: databasePath)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testLocalDailyOverwriteDeletesAbsentModels() {
        let (store, path) = store()
        defer { try? FileManager.default.removeItem(atPath: path) }
        store.configureClusterStorage(nodeID: "node-a", nodeName: "Mac A", aggregationEnabled: false)

        store.record(day: "2026-07-15", provider: "claude",
                     models: ["opus": 10, "sonnet": 20], expectedBucketTimeZone: nil)
        store.record(day: "2026-07-15", provider: "claude", models: ["sonnet": 25],
                     expectedBucketTimeZone: nil)

        // 非集群读取路径走 daily_model_usage 表，消失的 opus 不应残留
        let rows = store.usage(provider: "claude", since: "2026-07-15")
        XCTAssertEqual(rows.map(\.model), ["sonnet"])
        XCTAssertEqual(rows.first?.tokens, 25)
    }

    func testClearLocalDayRemovesRowsAndPublishesEmptySnapshot() {
        let (store, path) = store()
        defer { try? FileManager.default.removeItem(atPath: path) }
        // aggregation 关闭时 usage() 走本地 daily 表，可直接验证行被删除
        store.configureClusterStorage(nodeID: "node-a", nodeName: "Mac A", aggregationEnabled: false)
        store.record(day: "2026-07-15", provider: "claude", models: ["sonnet": 100],
                     expectedBucketTimeZone: nil)
        XCTAssertEqual(store.clusterManifest().first?.revision, 1)

        store.clearLocalDay(day: "2026-07-15", provider: "claude")

        XCTAssertTrue(store.usage(provider: "claude", since: "2026-07-15").isEmpty)
        XCTAssertTrue(store.clusterUsage(provider: "claude", since: "2026-07-15").isEmpty)
        // 空快照必须递增 revision，才能把“清空”同步给对端
        XCTAssertEqual(store.clusterManifest().first?.revision, 2)
    }

    func testMergeClusterSnapshotsRejectsStaleEpoch() {
        let (store, path) = store()
        defer { try? FileManager.default.removeItem(atPath: path) }
        store.configureClusterStorage(nodeID: "node-a", nodeName: "Mac A", aggregationEnabled: true)
        let snapshot = ClusterUsageSnapshot(
            key: ClusterSnapshotKey(originNodeID: "node-b", day: "2026-07-15", provider: "claude"),
            revision: 1,
            observedAt: Date(),
            models: ["opus": 200]
        )
        let epoch = store.clusterDataEpoch()
        store.resetRemoteClusterData(localNodeID: "node-a")

        // 携带 reset 前纪元的在途回包必须被整体拒绝：返回 nil 而非“无新数据”的空数组
        XCTAssertNil(store.mergeClusterSnapshots([snapshot], ifEpoch: epoch))
        XCTAssertTrue(store.clusterUsage(provider: "claude", since: "2026-07-15").isEmpty)
        XCTAssertEqual(store.mergeClusterSnapshots([snapshot],
                                                   ifEpoch: store.clusterDataEpoch())?.count, 1)
    }

    func testOfflineNodeContributionRemainsInAggregate() {
        let secret = Data(repeating: 5, count: 32)
        let (store, path) = store()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let manager = ClusterManager(store: store, credentials: credentials(node: "node-a", secret: secret))
        store.record(day: StatusService.dayKey(Date()), provider: "claude", models: ["sonnet": 100],
                     expectedBucketTimeZone: nil)
        _ = store.mergeClusterSnapshots([ClusterUsageSnapshot(
            key: ClusterSnapshotKey(
                originNodeID: "node-b", day: StatusService.dayKey(Date()), provider: "claude"
            ),
            revision: 1,
            observedAt: Date().addingTimeInterval(-3600),
            models: ["opus": 250]
        )], ifEpoch: store.clusterDataEpoch())
        store.upsertClusterNode(ClusterNodeRecord(
            nodeID: "node-b", name: "Offline Mac", endpoint: nil,
            lastSeenAt: Date().addingTimeInterval(-3600), lastSyncAt: Date().addingTimeInterval(-3600)
        ))

        let aggregate = manager.aggregate(local: BridgeSnapshot())
        XCTAssertEqual(aggregate.claude.tokensToday, 350)
        XCTAssertEqual(aggregate.claude.modelUsageToday, [
            ModelUsage(model: "opus", tokens: 250),
            ModelUsage(model: "sonnet", tokens: 100),
        ])
        XCTAssertEqual(aggregate.cluster.nodeCount, 2)
        XCTAssertEqual(aggregate.cluster.onlineCount, 1)
    }

    func testAggregatePrefersRecentErrorFreeUsageStatus() throws {
        let now = Date(timeIntervalSince1970: 10_000)
        let limited = AgentStatus(
            primary: UsageWindow(percent: 102),
            error: "Claude 用量 HTTP 429",
            usageFetchedAt: now
        )
        let successful = AgentStatus(
            primary: UsageWindow(percent: 98),
            usageFetchedAt: now.addingTimeInterval(-300)
        )

        let preferred = try XCTUnwrap(ClusterManager.preferredUsageStatus(
            [(now, limited), (now, successful)],
            now: now
        ))

        XCTAssertEqual(preferred.primary.percent, 98)
        XCTAssertNil(preferred.error)
    }

    func testAggregateRefreshesScopedLimitCountdownsAndDropsExpiredOnes() throws {
        let now = Date(timeIntervalSince1970: 10_000)
        // 远端节点一小时前同步：那时算的剩余分钟已经过时，Sonnet 的窗口也已过期。
        let remote = AgentStatus(
            primary: UsageWindow(percent: 40),
            scopedLimits: [
                ScopedLimit(id: "opus", title: "Opus", window: UsageWindow(
                    percent: 61, resetMinutes: 180, resetAt: now.addingTimeInterval(7_200)
                )),
                ScopedLimit(id: "sonnet", title: "Sonnet", window: UsageWindow(
                    percent: 90, resetMinutes: 30, resetAt: now.addingTimeInterval(-1_800)
                )),
            ],
            usageFetchedAt: now.addingTimeInterval(-3_600)
        )

        let preferred = try XCTUnwrap(ClusterManager.preferredUsageStatus(
            [(now, remote)], now: now
        ))

        XCTAssertEqual(preferred.scopedLimits.map(\.id), ["opus"])
        XCTAssertEqual(preferred.scopedLimits.first?.window.resetMinutes, 120)
    }

    func testAggregateDoesNotReplaceFreshLimitedUsageWithStaleSuccess() throws {
        let now = Date(timeIntervalSince1970: 10_000)
        let limited = AgentStatus(
            primary: UsageWindow(percent: 102),
            error: "Claude 用量 HTTP 429",
            usageFetchedAt: now
        )
        let staleSuccess = AgentStatus(
            primary: UsageWindow(percent: 72),
            usageFetchedAt: now.addingTimeInterval(-1_200)
        )

        let preferred = try XCTUnwrap(ClusterManager.preferredUsageStatus(
            [(now, limited), (now, staleSuccess)],
            now: now
        ))

        XCTAssertEqual(preferred.primary.percent, 102)
        XCTAssertEqual(preferred.error, "Claude 用量 HTTP 429")
    }

    /// 「今日」那一档以前只有本机数据：小时表没有节点维度，同步也只搬天级快照。
    /// 于是同一个面板上，Week 能拆出设备而 Day 拆不出，且 Day 的总量在别的设备
    /// 也有今日用量时会偏小，界面还不说明。小时行现在跟着快照走。
    func testHourlyRowsTravelWithTheSnapshotAndKeepTheirNode() {
        let (store, path) = store()
        defer { try? FileManager.default.removeItem(atPath: path) }
        store.configureClusterStorage(nodeID: "node-a", nodeName: "Mac A", aggregationEnabled: true)
        store.recordHourly(day: "2026-07-31", provider: "claude",
                           hours: [9: ["opus": 100], 10: ["opus": 40]],
                           expectedBucketTimeZone: nil)

        let key = ClusterSnapshotKey(originNodeID: "node-b", day: "2026-07-31", provider: "claude")
        let remote = ClusterUsageSnapshot(
            key: key, revision: 1, observedAt: Date(), models: ["opus": 70],
            hours: ["9": ["opus": 70]]
        )
        XCTAssertEqual(
            store.mergeClusterSnapshots([remote], ifEpoch: store.clusterDataEpoch())?.count, 1
        )

        let rows = store.hourlyUsage(provider: "claude", day: "2026-07-31")
        XCTAssertEqual(rows.reduce(0) { $0 + $1.tokens }, 210, "两台设备的小时用量都要在")
        XCTAssertEqual(Set(rows.compactMap(\.nodeID)), ["node-a", "node-b"])

        // 「今日」的设备占比现在拆得出来，且悬停某个小时只统计那一个小时
        let devices = UsageStats.deviceTotals(hourly: rows)
        XCTAssertEqual(devices.map(\.nodeID), ["node-a", "node-b"])
        XCTAssertEqual(devices.first?.total, 140)
        XCTAssertEqual(UsageStats.deviceTotals(hourly: rows, bucketID: "10").map(\.total), [40])
    }

    /// 本机快照要带上自己的小时分布，否则对端的「今日」里这台永远缺席。
    func testLocalSnapshotCarriesItsOwnHourlyDistribution() {
        let (store, path) = store()
        defer { try? FileManager.default.removeItem(atPath: path) }
        store.configureClusterStorage(nodeID: "node-a", nodeName: "Mac A", aggregationEnabled: true)
        store.record(day: "2026-07-31", provider: "claude", models: ["opus": 140],
                     expectedBucketTimeZone: nil)
        store.recordHourly(day: "2026-07-31", provider: "claude",
                           hours: [9: ["opus": 100], 10: ["opus": 40]],
                           expectedBucketTimeZone: nil)

        let key = ClusterSnapshotKey(originNodeID: "node-a", day: "2026-07-31", provider: "claude")
        let snapshot = store.clusterSnapshots(keys: [key]).first
        XCTAssertEqual(snapshot?.hours?["9"], ["opus": 100])
        XCTAssertEqual(snapshot?.hours?["10"], ["opus": 40])
    }

    /// 老版本节点不发这一段。nil 是「没告诉我」，不能当成「这天没有用量」——
    /// 那会让一次来自旧节点的同步把已经拿到的分布抹掉。
    func testAbsentHoursFromAnOlderPeerDoNotEraseWhatWeHave() {
        let (store, path) = store()
        defer { try? FileManager.default.removeItem(atPath: path) }
        store.configureClusterStorage(nodeID: "node-a", nodeName: "Mac A", aggregationEnabled: true)
        let key = ClusterSnapshotKey(originNodeID: "node-b", day: "2026-07-31", provider: "claude")
        _ = store.mergeClusterSnapshots([ClusterUsageSnapshot(
            key: key, revision: 1, observedAt: Date(), models: ["opus": 70],
            hours: ["9": ["opus": 70]]
        )], ifEpoch: store.clusterDataEpoch())

        _ = store.mergeClusterSnapshots([ClusterUsageSnapshot(
            key: key, revision: 2, observedAt: Date(), models: ["opus": 90], hours: nil
        )], ifEpoch: store.clusterDataEpoch())
        XCTAssertEqual(store.hourlyUsage(provider: "claude", day: "2026-07-31")
            .reduce(0) { $0 + $1.tokens }, 70, "旧节点没提供小时数据，不能抹掉已有的")

        // 空字典是「确实没有」，可以覆盖
        _ = store.mergeClusterSnapshots([ClusterUsageSnapshot(
            key: key, revision: 3, observedAt: Date(), models: ["opus": 90], hours: [:]
        )], ifEpoch: store.clusterDataEpoch())
        XCTAssertTrue(store.hourlyUsage(provider: "claude", day: "2026-07-31").isEmpty)
    }

    /// 刚升级完的那几分钟：集群表里还没有本机今天的小时行，要等下一轮采集。
    /// 这段窗口里「今日」不能少掉本机自己。
    func testLocalHoursFillInUntilTheClusterTableHasThem() {
        let (store, path) = store()
        defer { try? FileManager.default.removeItem(atPath: path) }
        store.recordHourly(day: "2026-07-31", provider: "claude", hours: [9: ["opus": 100]],
                           expectedBucketTimeZone: nil)
        // 采集发生在组集群之前，所以集群表里没有本机这一份
        store.configureClusterStorage(nodeID: "node-a", nodeName: "Mac A", aggregationEnabled: true)
        _ = store.mergeClusterSnapshots([ClusterUsageSnapshot(
            key: ClusterSnapshotKey(originNodeID: "node-b", day: "2026-07-31", provider: "claude"),
            revision: 1, observedAt: Date(), models: ["opus": 70], hours: ["9": ["opus": 70]]
        )], ifEpoch: store.clusterDataEpoch())

        let rows = store.hourlyUsage(provider: "claude", day: "2026-07-31")
        XCTAssertEqual(rows.reduce(0) { $0 + $1.tokens }, 170, "本机那份要补上")
        XCTAssertEqual(rows.filter { $0.nodeID == "node-a" }.count, 1, "补上的只能有一份")

        // 下一轮采集把本机写进集群表后，不能再补一次
        store.recordHourly(day: "2026-07-31", provider: "claude", hours: [9: ["opus": 120]],
                           expectedBucketTimeZone: nil)
        XCTAssertEqual(
            store.hourlyUsage(provider: "claude", day: "2026-07-31").reduce(0) { $0 + $1.tokens },
            190
        )
    }

    /// 升级重启后如果这台机器当天不再产生用量，`recordHourly` 的「无变化就回滚」守卫
    /// 会一直挡着，它今天已有的小时分布就永远镜像不出去——别人看得到它的天级用量，
    /// 却看不到今日分布。组集群的那一刻要把本地小时行补进去。
    func testConfiguringTheClusterSeedsExistingLocalHours() {
        let (store, path) = store()
        defer { try? FileManager.default.removeItem(atPath: path) }
        // 采集发生在组集群之前，且此后不再变化
        store.record(day: "2026-07-31", provider: "claude", models: ["opus": 140],
                     expectedBucketTimeZone: nil)
        store.recordHourly(day: "2026-07-31", provider: "claude",
                           hours: [9: ["opus": 100], 10: ["opus": 40]],
                           expectedBucketTimeZone: nil)
        store.recordHourly(day: "2026-07-31", provider: "codex", hours: [9: ["gpt-5": 7]],
                           expectedBucketTimeZone: nil)

        store.configureClusterStorage(nodeID: "node-a", nodeName: "Mac A", aggregationEnabled: true)

        let key = ClusterSnapshotKey(originNodeID: "node-a", day: "2026-07-31", provider: "claude")
        let snapshot = store.clusterSnapshots(keys: [key]).first
        XCTAssertEqual(snapshot?.hours?["9"], ["opus": 100], "对端拉到的快照要带上小时分布")
        XCTAssertEqual(snapshot?.hours?["10"], ["opus": 40])
        // 直接查集群表：hourlyUsage 有「本机缺席就用本地表补」的回退，会掩盖没补种的情况
        XCTAssertEqual(
            store.clusterHourlyUsage(provider: "codex", day: "2026-07-31")
                .reduce(0) { $0 + $1.tokens },
            7, "另一个 provider 的小时行同样要补种"
        )
        XCTAssertEqual(
            Set(store.clusterHourlyUsage(provider: "claude", day: "2026-07-31")
                .compactMap(\.nodeID)),
            ["node-a"]
        )
    }

    func testAggregateSkipsLocalEmailHintsEvaluationWhenNotClustered() {
        let (store, path) = store()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let manager = ClusterManager(
            store: store,
            credentials: ClusterCredentials(
                nodeID: "node-solo",
                nodeName: "Solo Mac",
                clusterID: nil,
                clusterSecret: nil,
                timezone: nil
            )
        )
        var evaluated = false
        func computeHints() -> [String: [String: String]] {
            evaluated = true
            return ["claude": ["id": "solo@example.test"]]
        }
        _ = manager.aggregate(local: BridgeSnapshot(), localEmailHints: computeHints())
        XCTAssertFalse(evaluated, "localEmailHints must not be evaluated when clustering is inactive")
    }

    func testAggregateScopesLocalEmailHintsPerProvider() throws {
        let (store, path) = store()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let creds = credentials(node: "node-a")
        store.configureClusterStorage(nodeID: creds.nodeID, nodeName: creds.nodeName, aggregationEnabled: true)
        let manager = ClusterManager(store: store, credentials: creds)
        let now = Date()
        var local = BridgeSnapshot()
        local.claude = AgentStatus(accounts: [
            QuotaAccount(
                id: "shared-id",
                label: "Shared",
                usage: ProviderUsage(primary: .init(percent: 15), fetchedAt: now),
                email: nil
            ),
        ])
        local.codex = AgentStatus(accounts: [
            QuotaAccount(
                id: "shared-id",
                label: "Shared",
                usage: ProviderUsage(primary: .init(percent: 25), fetchedAt: now),
                email: nil
            ),
        ])

        let aggregated = manager.aggregate(
            local: local,
            now: now,
            localEmailHints: ["claude": ["shared-id": "claude-only@example.test"]]
        )
        XCTAssertEqual(aggregated.claude.accounts?.first?.email, "claude-only@example.test")
        XCTAssertNil(aggregated.codex.accounts?.first?.email, "Claude email hint must never apply to Codex")
    }
}
