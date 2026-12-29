import Combine
import Foundation

/// SSH 服务器的只读监控。公开接口都在主线程调用。
///
/// 只在服务器页可见时轮询：可以同时开多个窗口，所以 `start`/`stop` 成对计数，
/// 最后一个页面消失才停。
final class SSHServerMonitor: ObservableObject {
    @Published private(set) var servers: [SSHServer] = []
    /// 按服务器 id。失败时保留上一次读数，另在 `failures` 里标明原因。
    @Published private(set) var readings: [String: SSHReading] = [:]
    @Published private(set) var failures: [String: SSHFailure] = [:]

    private let store: SSHServerStore?
    private let transport: SSHTransport

    /// `store` 为 nil 时只存在内存里（测试和预览用），不碰用户的数据库。
    init(store: SSHServerStore? = nil, transport: SSHTransport = SSHConnection()) {
        self.store = store
        self.transport = transport
        servers = store?.load() ?? []
    }

    func start() {}
    func stop() {}
    /// 立即读一轮
    func refresh() {}

    /// 用表单里的内容连一次，不保存。completion 在主线程。
    @discardableResult
    func test(_ server: SSHServer,
              completion: @escaping (Result<SSHReading, SSHFailure>) -> Void) -> CancellableOperation {
        CancellableOperation()
    }

    /// 保存（新增或覆盖）并马上读一次；登录信息变了就丢掉旧读数。
    func save(_ server: SSHServer) throws {}
    func remove(id: String) throws {}
}
