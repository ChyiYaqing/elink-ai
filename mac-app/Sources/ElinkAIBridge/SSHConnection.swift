import Foundation

/// 用系统自带的 /usr/bin/ssh 连接。
struct SSHConnection: SSHTransport {
    func run(_ script: String, on server: SSHServer, timeout: TimeInterval,
             operation: CancellableOperation?) -> Result<Data, SSHFailure> {
        .failure(.unreachable)
    }
}
