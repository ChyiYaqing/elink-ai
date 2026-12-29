import Foundation

/// 远端采集脚本和它的输出解析。纯函数，不做网络。
enum SSHProbe {
    static let script = ""

    /// `previous` 用来算速率；没有或计数器回退（重启过）时速率为 nil。
    static func parse(_ data: Data, previous: SSHReading?, now: Date) -> Result<SSHReading, SSHFailure> {
        .failure(.malformed)
    }
}
