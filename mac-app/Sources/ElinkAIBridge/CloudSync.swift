import Foundation

struct CloudSync {
    let store: UsageStore
    let api: CloudAPI
    var historyTransfer = HistorySync.Transfer()

    struct Result {
        var live: [ClusterLiveStatus] = []
        var sessionQuotaExceeded = false
        var historySupported = false
        var historyRequested = false
        var historyQuotaExceeded = false
        var historyMore = false
    }

    func run(session: CloudSession, epoch: Int, live: ClusterLiveStatus?,
             sessions: [AgentSession]? = nil) async throws -> Result {
        var historySent = false
        do {
            return try await attempt(session: session, epoch: epoch, live: live, sessions: sessions, historySent: &historySent)
        } catch CloudAPIError.invalidCursor {
            try Task.checkCancellation()
            try store.resetCloudProgress(ifEpoch: epoch)
            return try await attempt(session: session, epoch: epoch, live: live, sessions: sessions, historySent: &historySent)
        }
    }

    private func attempt(session: CloudSession, epoch: Int, live: ClusterLiveStatus?,
                         sessions: [AgentSession]?, historySent: inout Bool) async throws -> Result {
        let cipher = try AccountCrypto.RecordCipher(session.secret)
        let pending = try store.cloudPending(ifEpoch: epoch)
        var cursor = pending.cursor
        var result = Result()
        let owner = CloudIdentity.active(session).owner
        let previous = try store.sessionSlots(for: owner, ifEpoch: epoch)
        var beforeUpload = previous
        let indices = 0..<ClusterSessionSnapshot.slotCount
        let clearing = !pending.sessionsEnabled && live != nil
            && indices.contains { previous.states[$0]?.content != .confirmedEmpty }
        let historyOwner = try UsageStore.cloudOwnerDigest(owner)
        // 历史表不可用时，没有开启历史同步的机器仍要能同步用量。
        let clearingHistory = (try? store.hasHistoryClears(owner: historyOwner, enabled: pending.historyEnabled,
                                                          ifEpoch: epoch)) ?? false
        result.historyRequested = pending.historyEnabled || clearingHistory
        let requested = (pending.sessionsEnabled ? ["sessions"] : []) + (pending.historyEnabled ? [HistorySync.stream] : [])
            + (pending.serversEnabled ? [SSHServerSync.stream] : [])
        let serverOwner = SSHServerSync.owner(of: session)
        var supportsServers = false
        var streams: [String]? = !requested.isEmpty || clearing || clearingHistory ? requested : nil
        var supportsSessions = false
        var batch = Batch()
        var uploadError: CloudAPIError?
        // 历史另有配额，服务器传不上去时照样同步历史，最后再报
        var serverError: CloudAPIError?
        var finishedPull = false

        func prepare(_ payload: Payload) -> CloudRecord? {
            do {
                return try payload.seal(cipher)
            } catch {
                uploadError = uploadError ?? (error as? CloudAPIError) ?? .invalidResponse
                return nil
            }
        }

        func invalidateSessionSlots() throws {
            // 回滚旧服务端会删除会话流。保留版本号，恢复支持后重新发布所有槽位。
            var slots = try store.sessionSlots(for: owner, ifEpoch: epoch)
            guard slots.states.values.contains(where: { $0.content != .unknown }) else { return }
            slots.states = slots.states.mapValues { .init(content: .unknown, revision: $0.revision) }
            try store.saveSessionSlots(slots, ifEpoch: epoch)
        }

        func exchange() async throws {
            while true {
                try Task.checkCancellation()
                guard store.clusterDataEpoch() == epoch else { throw CancellationError() }
                let page: CloudPage
                do {
                    page = try await api.sync(cursor: cursor, records: batch.records, streams: streams, token: session.token)
                    try Task.checkCancellation()
                    guard store.clusterDataEpoch() == epoch else { throw CancellationError() }
                    if streams != nil {
                        supportsSessions = page.supportedStreams?.contains("sessions") == true
                        result.historySupported = page.supportedStreams?.contains(HistorySync.stream) == true
                        if !supportsSessions && (pending.sessionsEnabled || clearing) {
                            try invalidateSessionSlots()
                        }
                        // 能力列表只列单独计配额的流，其他流名在支持分流的服务端上都能用
                        supportsServers = pending.serversEnabled && page.supportedStreams != nil
                        let keepSessions = supportsSessions && (pending.sessionsEnabled || clearing)
                        let keepHistory = result.historySupported && result.historyRequested
                        streams = keepSessions || keepHistory || supportsServers
                            ? requested.filter {
                                $0 == SSHServerSync.stream || page.supportedStreams?.contains($0) == true
                            } : nil
                    }
                } catch is CloudAPI.MissingStreamRoute {
                    if batch.history == nil { try invalidateSessionSlots() }
                    result.historySupported = false
                    return
                } catch CloudAPIError.quotaExceeded where !batch.records.isEmpty {
                    try Task.checkCancellation()
                    guard store.clusterDataEpoch() == epoch else { throw CancellationError() }
                    if let history = batch.history {
                        try store.restoreHistoryUploads(history.previous, ifEpoch: epoch)
                        historyTransfer.pauseUploads(owner: historyOwner)
                    } else if batch.sessionAck != nil {
                        // 服务端 413 回滚整个批次，恢复发送前的状态，包括更早丢失回包的槽位。
                        try store.saveSessionSlots(beforeUpload, ifEpoch: epoch)
                        result.sessionQuotaExceeded = true
                    } else if batch.records.contains(where: { $0.stream == SSHServerSync.stream }) {
                        serverError = .quotaExceeded
                    } else {
                        uploadError = .quotaExceeded
                    }
                    batch = Batch()
                    // 本轮已拉完所有页时无需再空拉。后续批次仍可能符合配额。
                    if finishedPull { return }
                    continue
                }
                try Task.checkCancellation()
                let decoded = try decode(page, after: cursor, cipher: cipher)
                let remote = decoded.live.filter { $0.nodeID != live?.nodeID }
                var sessionAck = supportsSessions ? batch.sessionAck : nil
                // 首次完整拉取可确认哪些槽位从未创建。不能据此覆盖已记录的在途发送。
                if pending.sessionsEnabled, pending.cursor == 0, supportsSessions, !finishedPull,
                   previous.states.count < indices.count, let live {
                    for snapshot in decoded.sessions where snapshot.nodeID == live.nodeID
                        && previous.states[snapshot.slot] == nil {
                        beforeUpload.states[snapshot.slot] = .init(
                            content: snapshot.session == nil ? .confirmedEmpty : .unknown,
                            revision: snapshot.revision ?? 0)
                    }
                    if !page.hasMore {
                        for slot in indices where beforeUpload.states[slot] == nil {
                            beforeUpload.states[slot] = .init(content: .confirmedEmpty, revision: 0)
                        }
                        sessionAck = beforeUpload
                    }
                }
                try store.applyCloudPage(cursor: page.cursor, snapshots: decoded.snapshots, live: remote,
                                         sessions: pending.sessionsEnabled ? decoded.sessions : [],
                                         sessionAck: sessionAck,
                                         history: pending.historyEnabled ? decoded.history : [],
                                         historyAck: result.historySupported ? batch.history?.acknowledged ?? [] : [],
                                         servers: pending.serversEnabled ? decoded.servers : [],
                                         serverOwner: serverOwner,
                                         acknowledged: batch.acknowledged, ifEpoch: epoch)
                if let history = batch.history, result.historySupported {
                    result.historyMore = history.more
                }
                result.live.append(contentsOf: remote)
                cursor = page.cursor
                batch = Batch()
                if !page.hasMore {
                    finishedPull = true
                    return
                }
            }
        }

        var slots: [(snapshot: ClusterSessionSnapshot, ack: ClusterSessionSnapshot.SlotState)] = []
        if var live {
            if let local = pending.sessionsEnabled ? sessions : (clearing ? [] : nil) {
                do {
                    slots = try ClusterSessionSnapshot.slots(local, live: live, previous: previous.states)
                    var revisions: [String: Int64] = [:]
                    for (snapshot, ack) in slots where snapshot.session?.isLive == true {
                        if previous.states[snapshot.slot] == ack {
                            revisions[String(snapshot.slot)] = ack.revision
                        }
                    }
                    if !revisions.isEmpty { live.liveSessionRevisions = revisions }
                } catch {
                    uploadError = .invalidResponse
                }
            }
            // Grok 数据装不下或异常时单独舍弃，不能连累其他服务的额度
            if live.grok != nil || live.grokDays != nil, (try? Payload.live(status: live).seal(cipher)) == nil {
                live.grok = nil
                live.grokDays = nil
            }
            if let record = prepare(.live(status: live)) { batch.append(record) }
        }
        let keys = pending.descriptors.map(\.key)
        for offset in stride(from: 0, to: keys.count, by: 256) {
            let chunk = Array(keys[offset...].prefix(256))
            for snapshot in try store.cloudSnapshots(keys: chunk, ifEpoch: epoch) {
                guard let record = prepare(.usage(snapshot: snapshot)) else { continue }
                if !batch.fits(record) { try await exchange() }
                batch.append(record)
                batch.acknowledged.append(snapshot.descriptor)
            }
        }
        try await exchange()
        // 先独立确认用量和在线状态。每轮都要收到本次服务端的明确声明，才可写会话（包括空标记）。
        if supportsSessions && !slots.isEmpty {
            var sending = beforeUpload
            var acknowledged = beforeUpload
            for (snapshot, ack) in slots where previous.states[snapshot.slot] != ack {
                guard let record = prepare(.session(snapshot: snapshot)) else { continue }
                batch.append(record)
                acknowledged.states[snapshot.slot] = ack
                sending.states[snapshot.slot] = .init(content: .unknown, revision: ack.revision)
            }
            // 最多 12 个 32 KiB 槽位，含 Base64 仍小于单次请求上限。
            if !batch.records.isEmpty {
                batch.sessionAck = acknowledged
                try store.saveSessionSlots(sending, ifEpoch: epoch)
                try await exchange()
            }
        }
        // 到这里已经收完其他设备的，同一台服务器先合并再上传。云端把上传的内容传回来才算成功。
        if supportsServers {
            for server in try store.prepareSSHServers(owner: serverOwner, ifEpoch: epoch) {
                guard let record = try? Payload.server(record: server).seal(cipher) else {
                    serverError = .quotaExceeded
                    continue
                }
                if !batch.fits(record) { try await exchange() }
                batch.append(record)
            }
            if !batch.records.isEmpty { try await exchange() }
        }
        if let uploadError { throw uploadError }
        let allowHistory = !historyTransfer.isCoolingDown(owner: historyOwner)
        if result.historySupported && result.historyRequested {
            if historySent {
                result.historyMore = clearingHistory || allowHistory
            } else {
                let upload = try store.prepareHistory(owner: historyOwner, enabled: pending.historyEnabled,
                                                      allowUpload: allowHistory, ifEpoch: epoch) { chunk in
                    let record = try Payload.history(chunk: chunk).seal(cipher)
                    guard batch.fits(record) else { return false }
                    batch.append(record)
                    return true
                }
                if !batch.records.isEmpty {
                    historySent = true
                    batch.history = upload
                    try await exchange()
                }
            }
        }
        if let serverError { throw serverError }
        result.historyQuotaExceeded = historyTransfer.isCoolingDown(owner: historyOwner)
        return result
    }

    private struct Batch {
        var records: [CloudRecord] = []
        var acknowledged: [ClusterSnapshotDescriptor] = []
        var sessionAck: UsageStore.SessionSlots?
        var history: HistorySync.Upload?
        // CloudAPI 不转义斜杠。预留游标、订阅及外层 JSON 96 字节，每条另含 ID、版本和标点。
        private var bytes = 96
        private let recordOverhead = 128

        func fits(_ record: CloudRecord) -> Bool {
            records.count < 256 && bytes + size(record) <= 1_048_576
        }

        mutating func append(_ record: CloudRecord) {
            bytes += size(record)
            records.append(record)
        }

        private func size(_ record: CloudRecord) -> Int {
            record.sealed.utf8.count + recordOverhead + (record.stream == HistorySync.stream ? 24 : 0)
        }
    }

    private func decode(_ page: CloudPage, after cursor: Int64, cipher: AccountCrypto.RecordCipher) throws
        -> (snapshots: [ClusterUsageSnapshot], live: [ClusterLiveStatus], sessions: [ClusterSessionSnapshot],
            history: [HistorySync.Chunk], servers: [SSHServerSync.Record]) {
        guard page.records.count <= 256, page.cursor >= cursor,
              page.records.isEmpty ? (page.cursor == cursor && !page.hasMore)
                                   : page.cursor - cursor >= Int64(page.records.count) else {
            throw CloudAPIError.invalidResponse
        }
        var snapshots: [ClusterUsageSnapshot] = []
        var live: [ClusterLiveStatus] = []
        var sessions: [ClusterSessionSnapshot] = []
        var history: [HistorySync.Chunk] = []
        var servers: [SSHServerSync.Record] = []
        var bytes = 0
        var historyBytes = 0
        for record in page.records {
            let isHistory = record.stream == HistorySync.stream
            guard record.revision > 0, record.recordID.utf8.count == 64, record.sealed.utf8.count <= 87_384,
                  let data = try? cipher.open(record.sealed, recordID: record.recordID, revision: record.revision),
                  data.count + 28 <= 65_536,
                  let payload = try? ClusterCrypto.decoder.decode(Payload.self, from: data),
                  record.stream == payload.stream,
                  let identity = payload.identity, identity.revision == record.revision,
                  cipher.recordID(identity.kind) == record.recordID else {
                // 可能来自更新的版本，跳过看不懂的服务器，不能连累用量
                if record.stream == SSHServerSync.stream { continue }
                guard isHistory else { throw CloudAPIError.invalidResponse }
                HistorySync.skipRecord()
                continue
            }
            if isHistory {
                historyBytes += data.count + 28
                if case .history(let chunk) = payload, historyBytes <= 768 * 1024 {
                    history.append(chunk)
                } else {
                    HistorySync.skipRecord()
                }
                continue
            }
            bytes += data.count + 28
            guard bytes <= 768 * 1024 else { throw CloudAPIError.invalidResponse }
            switch payload {
            case .usage(let snapshot): snapshots.append(snapshot)
            case .live(let status): live.append(status)
            case .session(let snapshot):
                guard data.count + 28 <= ClusterSessionSnapshot.sealedLimit else { throw CloudAPIError.invalidResponse }
                sessions.append(snapshot)
            case .server(let server): servers.append(server)
            case .history: throw CloudAPIError.invalidResponse
            }
        }
        return (snapshots, live, sessions, history, servers)
    }

    enum Payload: Codable {
        case usage(snapshot: ClusterUsageSnapshot)
        case live(status: ClusterLiveStatus)
        case session(snapshot: ClusterSessionSnapshot)
        case history(chunk: HistorySync.Chunk)
        case server(record: SSHServerSync.Record)

        var stream: String? {
            switch self {
            case .session: return "sessions"
            case .history: return HistorySync.stream
            case .server: return SSHServerSync.stream
            default: return nil
            }
        }

        func seal(_ cipher: AccountCrypto.RecordCipher) throws -> CloudRecord {
            guard let identity else { throw CloudAPIError.invalidResponse }
            let id = cipher.recordID(identity.kind)
            let data: Data
            if case .history = self {
                let encoder = JSONEncoder()
                encoder.outputFormatting = .withoutEscapingSlashes
                data = try encoder.encode(self)
            } else {
                data = try ClusterCrypto.encoder.encode(self)
            }
            if case .session = self, data.count + 28 > ClusterSessionSnapshot.sealedLimit {
                throw CloudAPIError.quotaExceeded
            }
            guard data.count + 28 <= 65_536 else { throw CloudAPIError.quotaExceeded }
            let sealed = try cipher.seal(data, recordID: id, revision: identity.revision)
            return CloudRecord(recordID: id, revision: identity.revision, sealed: sealed, stream: stream)
        }

        var identity: (kind: AccountCrypto.RecordKind, revision: Int64)? {
            switch self {
            case .usage(let snapshot):
                let key = snapshot.key
                let format = Date.ISO8601FormatStyle().year().month().day()
                guard Self.validName(key.originNodeID), snapshot.revision > 0, Self.validDate(snapshot.observedAt),
                      ["claude", "codex", "gemini"].contains(key.provider),
                      key.day.utf8.count == 10, let day = try? format.parse(key.day), format.format(day) == key.day,
                      Self.validCounts(snapshot.models),
                      snapshot.hours?.allSatisfy({ hour, models in
                          guard let h = Int(hour), (0...23).contains(h), String(h) == hour else { return false }
                          return Self.validCounts(models)
                      }) ?? true,
                      snapshot.categories?.allSatisfy({ Self.validName($0.key) && Self.validCounts($0.value) }) ?? true
                else { return nil }
                return (.usage(node: key.originNodeID, day: key.day, provider: key.provider), snapshot.revision)
            case .session(let snapshot):
                guard Self.validName(snapshot.nodeID), Self.validName(snapshot.nodeName),
                      (0..<ClusterSessionSnapshot.slotCount).contains(snapshot.slot), Self.validDate(snapshot.observedAt),
                      let revision = snapshot.revision, revision > 0 else { return nil }
                if let session = snapshot.session {
                    guard Self.validName(session.id), Self.validDate(session.lastModified),
                          session.lastActivity.map(Self.validDate) ?? true else { return nil }
                }
                return (.session(node: snapshot.nodeID, slot: snapshot.slot), revision)
            case .server(let record):
                guard Self.validName(record.id), record.revision > 0,
                      record.server.map({ $0.id == record.id }) ?? true else { return nil }
                return (.server(id: record.id), record.revision)
            case .history(let chunk):
                guard chunk.valid else { return nil }
                return (.history(node: chunk.nodeID, provider: chunk.provider, session: chunk.sessionID, chunk: chunk.index),
                        chunk.revision)
            case .live(let status):
                guard Self.validName(status.nodeID), Self.validName(status.nodeName), Self.validDate(status.observedAt),
                      let revision = Int64(exactly: (status.observedAt.timeIntervalSince1970 * 1000).rounded()),
                      revision > 0,
                      [status.claude, status.codex, status.gemini, status.grok].compactMap({ $0 }).allSatisfy({ agent in
                          Self.validQuota(agent.quota) && (agent.accounts?.allSatisfy { Self.validQuota($0.usage) } ?? true)
                      }),
                      status.grokDays?.values.allSatisfy({ models in
                          Self.validCounts(models.mapValues(\.tokens))
                              && models.values.allSatisfy { (0...1e9).contains($0.cost) }
                      }) ?? true else { return nil }
                return (.live(node: status.nodeID), revision)
            }
        }

        private static func validName(_ value: String) -> Bool {
            !value.isEmpty && !value.utf8.contains(0)
        }

        private static func validCounts(_ counts: [String: Int]) -> Bool {
            // 即使整个 20 MiB 账户都只含计数，合计也不能溢出。
            let maximum = Int.max / (20 * 1024 * 1024)
            return counts.allSatisfy { validName($0.key) && (0...maximum).contains($0.value) }
        }

        private static func validDate(_ date: Date) -> Bool {
            (Date.distantPast...Date.distantFuture).contains(date)
        }

        private static func validQuota(_ quota: ProviderUsage) -> Bool {
            let windows = [quota.primary, quota.weekly] + quota.scopedLimits.map(\.window)
            let dates = windows.compactMap(\.resetAt) + [quota.fetchedAt].compactMap { $0 }
            let percents = windows.compactMap(\.percent) + [quota.extraUsage?.percent].compactMap { $0 }
            return dates.allSatisfy(validDate)
                && percents.allSatisfy { Int(exactly: $0.rounded()) != nil }
        }
    }
}
