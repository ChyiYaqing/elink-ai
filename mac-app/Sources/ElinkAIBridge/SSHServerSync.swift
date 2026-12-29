import Foundation

/// SSH 服务器随账户同步：每台一条端到端加密的记录，版本高的胜出，删除留下空记录。
///
/// 密码和私钥口令会同步，私钥文件不会，只带上路径。
enum SSHServerSync {
    static let stream = "servers"
    static let didChange = Notification.Name("ElinkSSHServersDidChange")

    /// 只看邮箱：忘记密码重置后换了密钥，仍是同一个人的账户，要能从本机补传。
    static func owner(of session: CloudSession) -> String {
        ClusterCrypto.sha256(Data(session.email.utf8)).base64EncodedString()
    }

    struct Record: Codable, Equatable {
        let id: String
        let revision: Int64
        /// nil 表示已删除
        var server: SSHServer?
    }

    struct Entry: Codable, Equatable {
        /// 绑定的账户。nil 表示还没有同步过。
        var owner: String?
        var revision: Int64
        var synced = false
        var deleted = false
        /// 关闭同步后仍记得属于哪个账户，免得换账户后传给别人；这时在本机删除不影响其他设备
        var paused = false
    }

    struct State: Codable, Equatable {
        var entries: [String: Entry] = [:]

        /// 比以往的都新。毫秒时间戳让晚改的一方胜出，加一防止时钟倒退。
        private func next(_ id: String, _ now: Date) -> Int64 {
            max(Int64(now.timeIntervalSince1970 * 1000), (entries[id]?.revision ?? 0) + 1)
        }

        mutating func saved(_ id: String, now: Date = Date()) {
            entries[id] = Entry(owner: entries[id]?.owner, revision: next(id, now), paused: entries[id]?.paused ?? false)
        }

        /// `everywhere` 为 false 时只删本机的，不影响其他设备。
        mutating func removed(_ id: String, everywhere: Bool = true, now: Date = Date()) {
            // 没进过云端的，删掉就完了
            guard everywhere, let entry = entries[id], let owner = entry.owner, !entry.paused else { return entries[id] = nil }
            entries[id] = Entry(owner: owner, revision: next(id, now), deleted: true)
        }

        /// 关闭同步：服务器留在本机。之后在本机删除不影响其他设备，重新打开时从云端补回。
        /// 关闭之前删的还没传上去，就留着等重新打开。
        mutating func pause(owner: String) {
            for (id, entry) in entries where entry.owner == owner && (!entry.deleted || entry.synced) {
                entries[id] = entry.deleted ? nil : Entry(owner: owner, revision: entry.revision, paused: true)
            }
        }

        /// 云端进度作废，全部重传。
        mutating func forgetUploads() {
            entries = entries.mapValues { Entry(owner: $0.owner, revision: $0.revision, deleted: $0.deleted, paused: $0.paused) }
        }

        /// 待上传的记录。没同步过的服务器在这里绑定到当前账户；绑定了其他账户的不动。
        mutating func pending(_ rows: [SSHServer], owner: String) -> [Record] {
            for row in rows {
                let entry = entries[row.id]
                guard entry?.owner == nil || (entry?.owner == owner && entry?.paused == true) else { continue }
                entries[row.id] = Entry(owner: owner, revision: entries[row.id]?.revision ?? 1)
            }
            return entries.filter { $0.value.owner == owner && !$0.value.synced }
                .sorted { $0.key < $1.key }
                .compactMap { id, entry in
                    if entry.deleted { return Record(id: id, revision: entry.revision, server: nil) }
                    guard var server = rows.first(where: { $0.id == id }) else { return nil }
                    // 各台 Mac 的用户目录不同
                    if server.hostKeys?.isEmpty == true { server.hostKeys = nil }
                    server.keyPath = (server.keyPath as NSString).abbreviatingWithTildeInPath
                    return Record(id: id, revision: entry.revision, server: server)
                }
        }

        /// 合并收到的记录，返回列表有没有变化。
        mutating func apply(_ records: [Record], to rows: inout [SSHServer], owner: String, now: Date = Date()) -> Bool {
            let before = rows
            let changes = records.filter { $0.server != nil }, deletions = records.filter { $0.server == nil }
            merge(changes, into: &rows, owner: owner)
            // 先合并再删：本机选好的私钥要转给留下的那条。正要被删的不能当留下的那条。
            if rows != before {
                mergeDuplicates(&rows, received: Set(changes.map(\.id)), deleting: Set(deletions.map(\.id)),
                                owner: owner, now: now)
            }
            merge(deletions, into: &rows, owner: owner)
            return rows != before
        }

        private mutating func merge(_ records: [Record], into rows: inout [SSHServer], owner: String) {
            for record in records {
                let index = rows.firstIndex { $0.id == record.id }
                if let bound = entries[record.id]?.owner, bound != owner { continue }
                let local = entries[record.id]?.revision ?? (index == nil ? 0 : 1)
                // 版本相同而没确认过：是刚上传的回来了，或者另一台在同一毫秒也改了，都以云端收下的为准
                guard record.revision > local
                    || (record.revision == local && entries[record.id]?.synced != true) else {
                    // 云端的旧，下次上传本机的
                    entries[record.id] = Entry(owner: owner, revision: local, synced: record.revision == local,
                                               deleted: entries[record.id]?.deleted ?? false)
                    continue
                }
                if var server = record.server {
                    guard let valid = try? SSHServerStore.validated(server, requiringKeyFile: false) else { continue }
                    server = valid.keepingLocalLogin(of: index.map { rows[$0] })
                    if let index { rows[index] = server } else { rows.append(server) }
                } else if let index {
                    rows.remove(at: index)
                }
                entries[record.id] = Entry(owner: owner, revision: record.revision, synced: true,
                                           deleted: record.server == nil)
            }
        }

        /// 同一台服务器在几台 Mac 上各配过一次时只留一条。都留 id 最小的，各台得出的结果才一致。
        private mutating func mergeDuplicates(_ rows: inout [SSHServer], received: Set<String>, deleting: Set<String>,
                                              owner: String, now: Date) {
            var kept: [SSHServer] = []
            for row in rows {
                let bound = entries[row.id]?.owner
                guard bound == nil || bound == owner, let index = kept.firstIndex(where: {
                    let other = entries[$0.id]?.owner
                    return $0.sameLogin(as: row) && (other == nil || other == owner)
                }) else {
                    kept.append(row)
                    continue
                }
                func rank(_ server: SSHServer) -> (Int, String) { (deleting.contains(server.id) ? 1 : 0, server.id) }
                let (winner, loser) = rank(kept[index]) < rank(row) ? (kept[index], row) : (row, kept[index])
                // 只从本机原有的那条转：收到的路径在这里碰巧也能读，不代表是同一把私钥
                kept[index] = received.contains(winner.id) && !received.contains(loser.id)
                    ? winner.keepingLocalLogin(of: loser) : winner
                if !deleting.contains(loser.id) { removed(loser.id, now: now) }
            }
            rows = kept
        }
    }
}

private extension SSHServer {
    /// 收到的内容里，哪些要继续用这台 Mac 上的。
    func keepingLocalLogin(of local: SSHServer?) -> SSHServer {
        var server = self
        // 没带公钥时，本机连过的同一台照旧；否则标成待核实
        if server.hostKeys?.isEmpty ?? true {
            let same = local.map { ($0.host, $0.port) == (host, port) && ($0.hostKeys != nil || $0.password == password) }
            server.hostKeys = same == true ? local?.hostKeys : ""
        }
        // 私钥文件不同步。本机选好的还能用就继续用；口令属于那个文件，路径碰巧相同也不一定是同一把。
        if auth == .key, let local, local.auth == .key, SSHServerStore.isReadableFile(local.keyPath),
           local.keyPath != keyPath || !local.passphrase.isEmpty {
            (server.keyPath, server.passphrase) = (local.keyPath, local.passphrase)
        }
        return server
    }

    func sameLogin(as other: SSHServer) -> Bool {
        (host, port, user, auth, password) == (other.host, other.port, other.user, other.auth, other.password)
    }
}
