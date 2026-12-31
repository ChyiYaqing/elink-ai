import Foundation
import Darwin

final class DeviceClient {
    private static let hostKey = "elink_device_host"
    private static let seenKey = "elink_device_last_seen"
    private static let enabledKey = "elink_device_connection_enabled"
    private static let pairingLock = NSLock()
    private static var lastDevicePoll = Date.distantPast
    private static var lastUnknownPoll = Date.distantPast
    private static var healing = false
    private static var lastHealAttempt = Date.distantPast

    static var host: String {
        get { UserDefaults.standard.string(forKey: hostKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: hostKey) }
    }
    static var lastSeenIP: String {
        get { UserDefaults.standard.string(forKey: seenKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: seenKey) }
    }
    static var isEnabled: Bool {
        get { connectionEnabled(in: .standard) }
        set { setConnectionEnabled(newValue, in: .standard) }
    }
    static var baseURL: URL? {
        guard isEnabled else { return nil }
        let value = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        return URL(string: value.hasPrefix("http") ? value : "http://\(value)")
    }

    static func connectionEnabled(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: enabledKey) == nil ? true : defaults.bool(forKey: enabledKey)
    }

    static func setConnectionEnabled(_ enabled: Bool, in defaults: UserDefaults) {
        defaults.set(enabled, forKey: enabledKey)
    }

    static func recordDevicePoll(ip: String) {
        guard isEnabled else { return }
        pairingLock.holding {
            lastDevicePoll = Date()
            lastSeenIP = ip
        }
    }

    /// 不认识的地址来读状态：可能是新设备，也可能是设备换了地址。这里只记下来，
    /// `healPairingIfNeeded` 确认它是 elink-agent 后才会配对。设备还在正常读取时不理会。
    static func recordUnknownPoll(ip: String) {
        guard isEnabled else { return }
        pairingLock.holding {
            guard Date().timeIntervalSince(lastDevicePoll) > 180 else { return }
            lastUnknownPoll = Date()
            lastSeenIP = ip
        }
    }

    /// 设备最近仍按原来的桥接地址读到了这台 Mac：即使它换了地址，也不能改设备上的桥接地址。
    static var deviceStillReachesBridge: Bool {
        pairingLock.holding { Date().timeIntervalSince(max(lastDevicePoll, lastUnknownPoll)) < 180 }
            && BridgeAccess.isDevice(lastSeenIP, host: host)
    }

    /// 自动配对先试最近读取状态的地址，端口沿用已配置的管理端口。
    static func pairingCandidates(lastSeenIP: String, host: String) -> [String] {
        let configured = normalizedHost(host)
        var result = [String]()
        if !lastSeenIP.isEmpty {
            let port = URLComponents(string: "http://" + configured)?.port ?? 8766
            result.append((lastSeenIP.contains(":") ? "[\(lastSeenIP)]" : lastSeenIP) + ":\(port)")
        }
        if !configured.isEmpty, !result.contains(configured) { result.append(configured) }
        return result
    }

    static func fetchInfo(completion: @escaping (Result<DeviceInfo, Error>) -> Void) {
        get(path: "v1/device") { result in
            completion(result.flatMap { data in
                guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    return .failure(BridgeError.message(tr("设备响应不是 JSON", "Device response is not JSON")))
                }
                do { return .success(try DeviceInfo(json: json)) }
                catch { return .failure(error) }
            })
        }
    }

    static func fetchPreview(completion: @escaping (Result<Data, Error>) -> Void) {
        get(path: "v1/preview.png", completion: completion)
    }

    @discardableResult
    static func setMode(_ mode: String, session: URLSession = .shared,
                        completion: @escaping (Error?) -> Void) -> CancellableOperation {
        send(path: "v1/display/mode", method: "POST", object: ["mode": mode], session: session, completion: completion)
    }

    @discardableResult
    static func refresh(_ kind: String, session: URLSession = .shared,
                        completion: @escaping (Error?) -> Void) -> CancellableOperation {
        send(path: "v1/display/refresh", method: "POST", object: ["kind": kind], session: session, completion: completion)
    }

    @discardableResult
    static func setBridge(_ url: String, session: URLSession = .shared,
                        completion: @escaping (Error?) -> Void) -> CancellableOperation {
        send(path: "v1/config/bridge", method: "PUT", object: ["bridge_url": url], session: session, completion: completion)
    }

    @discardableResult
    static func verify(_ candidate: String, session: URLSession = .shared,
                       completion: @escaping (Bool) -> Void) -> CancellableOperation {
        let op = CancellableOperation()
        verify(candidate, session: session, op: op, completion: completion)
        return op
    }

    private static func verify(_ candidate: String, session: URLSession, op: CancellableOperation,
                               completion: @escaping (Bool) -> Void) {
        guard !op.isCancelled else { return }
        guard let base = candidateURL(candidate) else {
            Log.device("verify failed: invalid address \(candidate)", level: .warning)
            completion(false)
            return
        }
        let url = base.appendingPathComponent("v1/device")
        var request = URLRequest(url: url); request.timeoutInterval = 1.5
        let startedAt = Date()
        Log.device("request -> GET \(url.absoluteString) purpose=verify")
        let task = session.dataTask(with: request) { data, response, error in
            guard !op.isCancelled else { return }
            let valid = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                .map { $0["device_type"] as? String == "elink-agent" } ?? false
            Log.device(responseLog(
                method: "GET", url: url, response: response, data: data,
                error: error, startedAt: startedAt, suffix: " valid=\(valid)"
            ), level: valid ? responseLevel(response: response, error: error) : .warning)
            DispatchQueue.main.async { if !op.isCancelled { completion(valid) } }
        }
        op.addCleanup { [weak task] in task?.cancel() }
        task.resume()
    }

    @discardableResult
    static func autoPair(session: URLSession = .shared, writeHostOnSuccess: Bool = false,
                         progress: @escaping (String) -> Void,
                         completion: @escaping (String?) -> Void) -> CancellableOperation {
        let op = CancellableOperation()
        let initialHost = host, initialPoll = pairingLock.holding { lastDevicePoll }
        func finish(_ found: String?) {
            guard !op.isCancelled else { return }
            guard isEnabled else { completion(nil); return }
            if writeHostOnSuccess, let found {
                // 探测期间设备恢复读取，说明原地址仍然有效。检查和写入同锁，避免中间又有新的读取
                let saved = pairingLock.holding { () -> Bool in
                    guard host == initialHost, lastDevicePoll == initialPoll else { return false }
                    host = found
                    return true
                }
                guard saved else { completion(nil); return }
            }
            completion(found)
        }
        var candidates = pairingCandidates(lastSeenIP: lastSeenIP, host: host)
        func next() {
            guard !op.isCancelled else { return }
            guard isEnabled else { completion(nil); return }
            guard !candidates.isEmpty else {
                Log.user("device auto-pair scanning local subnet")
                scanSubnet(local: localIPv4(), session: session, op: op, progress: progress, completion: finish)
                return
            }
            let candidate = candidates.removeFirst()
            progress(tr("验证 \(candidate)…", "Verifying \(candidate)…"))
            verify(candidate, session: session, op: op) { ok in
                guard isEnabled else { completion(nil); return }
                if ok { finish(candidate) } else { next() }
            }
        }
        next()
        return op
    }

    static func scanSubnet(local: String?, session: URLSession, op: CancellableOperation,
                           progress: @escaping (String) -> Void, completion: @escaping (String?) -> Void) {
        guard !op.isCancelled else { return }
        guard let local, let dot = local.lastIndex(of: ".") else {
            Log.warning("auto-pair failed: local IPv4 unavailable", category: "device")
            completion(nil)
            return
        }
        let prefix = local[..<dot]
        progress(tr("扫描 \(prefix).1–254…", "Scanning \(prefix).1–254…"))
        let group = DispatchGroup(), lock = NSLock(), limit = DispatchSemaphore(value: 32)
        var found: String?
        DispatchQueue.global(qos: .utility).async {
            for number in 1...254 {
                guard !op.isCancelled else { break }
                limit.wait()
                guard !op.isCancelled, lock.holding({ found == nil }) else { limit.signal(); break }
                group.enter()
                let candidate = "\(prefix).\(number):8766"
                if candidate == "\(local):8766" { limit.signal(); group.leave(); continue }
                guard let url = URL(string: "http://\(candidate)/v1/device") else {
                    limit.signal(); group.leave(); continue
                }
                var request = URLRequest(url: url); request.timeoutInterval = 0.8
                let task = session.dataTask(with: request) { data, _, _ in
                    let valid = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                        .map { $0["device_type"] as? String == "elink-agent" } ?? false
                    if valid { lock.holding { if found == nil { found = candidate } } }
                    limit.signal(); group.leave()
                }
                op.addCleanup { [weak task] in task?.cancel() }
                task.resume()
            }
            group.notify(queue: .main) {
                guard !op.isCancelled else { return }
                Log.device(
                    found.map { "auto-pair scan found \($0)" }
                        ?? "auto-pair scan completed: no device found",
                    level: found == nil ? .warning : .info
                )
                completion(found)
            }
        }
    }

    static func healPairingIfNeeded(port: UInt16) {
        guard isEnabled else { return }
        let shouldHeal = pairingLock.holding { () -> Bool in
            guard Date().timeIntervalSince(lastDevicePoll) > 180,
                  !healing,
                  Date().timeIntervalSince(lastHealAttempt) > 300 else { return false }
            healing = true
            lastHealAttempt = Date()
            return true
        }
        guard shouldHeal else { return }

        autoPair(writeHostOnSuccess: true, progress: { _ in }) { found in
            guard found != nil, !deviceStillReachesBridge else { finishHealing(); return }
            fetchInfo { result in
                guard case let .success(info) = result,
                      let local = localIPv4() else { finishHealing(); return }
                let desired = "http://\(local):\(port)"
                guard !deviceStillReachesBridge, info.bridgeURL != desired, info.stale || info.bridgeURL.isEmpty else {
                    finishHealing(); return
                }
                setBridge(desired) { error in
                    if let error {
                        Log.warning("bridge self-heal failed: \(error.localizedDescription)", category: "device")
                    } else {
                        Log.device("bridge self-heal updated bridge URL")
                    }
                    finishHealing()
                }
            }
        }
    }

    static func normalizedHost(_ value: String) -> String {
        var result = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.hasPrefix("http://") { result.removeFirst("http://".count) }
        if result.hasPrefix("https://") { result.removeFirst("https://".count) }
        while result.hasSuffix("/") { result.removeLast() }
        return result
    }

    private static func candidateURL(_ candidate: String) -> URL? {
        let value = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        return URL(string: value.hasPrefix("http") ? value : "http://\(value)")
    }

    private static func finishHealing() {
        pairingLock.holding { healing = false }
    }

    static func localIPv4() -> String? {
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0, let first = addresses else { return nil }
        defer { freeifaddrs(addresses) }
        var fallback: String?
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let item = pointer.pointee
            guard let address = item.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  item.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host,
                              socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let name = String(cString: item.ifa_name), value = String(cString: host)
            if name == "en0" { return value }
            fallback = fallback ?? value
        }
        return fallback
    }

    private static func get(path: String, completion: @escaping (Result<Data, Error>) -> Void) {
        guard let base = baseURL else {
            Log.warning("request GET \(path) failed: device address is not configured", category: "device")
            completion(.failure(BridgeError.message(tr("未设置设备地址", "Device address not set"))))
            return
        }
        let url = base.appendingPathComponent(path)
        var request = URLRequest(url: url); request.timeoutInterval = 5
        let startedAt = Date()
        Log.device("request -> GET \(url.absoluteString)")
        URLSession.shared.dataTask(with: request) { data, response, error in
            let result: Result<Data, Error>
            if let error { result = .failure(error) }
            else if let data, let response = response as? HTTPURLResponse,
                    (200...299).contains(response.statusCode) { result = .success(data) }
            else { result = .failure(BridgeError.message(tr("设备响应失败", "Device request failed"))) }
            Log.device(responseLog(
                method: "GET", url: url, response: response, data: data,
                error: error, startedAt: startedAt
            ), level: responseLevel(response: response, error: error))
            DispatchQueue.main.async { completion(result) }
        }.resume()
    }

    private static func send(path: String, method: String, object: [String: Any],
                             session: URLSession, completion: @escaping (Error?) -> Void) -> CancellableOperation {
        guard let base = baseURL else {
            Log.warning("request \(method) \(path) failed: device address is not configured", category: "device")
            completion(BridgeError.message(tr("未设置设备地址", "Device address not set")))
            return .noop
        }
        let url = base.appendingPathComponent(path)
        var request = URLRequest(url: url)
        request.httpMethod = method; request.timeoutInterval = 8
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: object)
        let startedAt = Date()
        Log.device("request -> \(method) \(url.absoluteString) body_bytes=\(request.httpBody?.count ?? 0)")
        let op = CancellableOperation()
        let task = session.dataTask(with: request) { data, response, error in
            guard !op.isCancelled else { return }
            var result = error
            if result == nil, let response = response as? HTTPURLResponse,
               !(200...299).contains(response.statusCode) {
                result = BridgeError.message(data.map { String(decoding: $0, as: UTF8.self) } ?? "HTTP \(response.statusCode)")
            }
            Log.device(responseLog(
                method: method, url: url, response: response, data: data,
                error: result, startedAt: startedAt
            ), level: responseLevel(response: response, error: result))
            DispatchQueue.main.async { if !op.isCancelled { completion(result) } }
        }
        op.addCleanup { [weak task] in task?.cancel() }
        task.resume()
        return op
    }

    private static func responseLog(method: String, url: URL, response: URLResponse?,
                                    data: Data?, error: Error?, startedAt: Date,
                                    suffix: String = "") -> String {
        let milliseconds = max(0, Int(Date().timeIntervalSince(startedAt) * 1_000))
        let status = (response as? HTTPURLResponse)?.statusCode
        if let error {
            return "response <- \(method) \(url.absoluteString) status=\(status.map(String.init) ?? "-") bytes=\(data?.count ?? 0) duration_ms=\(milliseconds) error=\(error.localizedDescription)\(suffix)"
        }
        return "response <- \(method) \(url.absoluteString) status=\(status.map(String.init) ?? "-") bytes=\(data?.count ?? 0) duration_ms=\(milliseconds)\(suffix)"
    }

    private static func responseLevel(response: URLResponse?, error: Error?) -> Log.Level {
        guard error == nil,
              let status = (response as? HTTPURLResponse)?.statusCode,
              (200...299).contains(status) else { return .warning }
        return .info
    }
}
