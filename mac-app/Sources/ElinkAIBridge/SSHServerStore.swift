import Foundation

/// SSH 服务器列表和登录信息的落点。
struct SSHServerStore {
    let store: UsageStore

    func load() -> [SSHServer] { [] }

    /// 新增或按 id 覆盖。返回规整后的内容。
    @discardableResult
    func save(_ server: SSHServer) throws -> SSHServer { server }

    func remove(id: String) throws {}

    /// 去空白、补默认名称并检查各字段；不合法时抛 `SSHFailure.invalid`。
    static func validated(_ server: SSHServer) throws -> SSHServer { server }
}
