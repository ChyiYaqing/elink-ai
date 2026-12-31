import Foundation
import Security

@objc(ElinkWorkflowTransport)
package protocol WorkflowTransport {
    func request(_ data: Data, reply: @escaping (Data) -> Void)
}

package enum WorkflowWire {
    package static let label = "local.elink-ai.workflow"
    package static let plist = label + ".plist"
    package static let version = 1
    package static let storageVersion = 1
    package static var compatibility: String { "\(label) protocol \(version) storage \(storageVersion)" }
    private static let maxSize = 4 * 1024 * 1024

    private struct Envelope<T: Codable>: Codable {
        let version: Int
        let body: T
    }

    package static func encode<T: Codable>(_ body: T) throws -> Data {
        let data = try JSONEncoder().encode(Envelope(version: version, body: body))
        guard data.count <= maxSize else { throw WorkflowError("工作流消息过大") }
        return data
    }

    package static func decode<T: Codable>(_ type: T.Type, _ data: Data) throws -> T {
        guard !data.isEmpty, data.count <= maxSize else { throw WorkflowError("工作流消息长度无效") }
        let payload = try JSONDecoder().decode(Envelope<T>.self, from: data)
        guard payload.version == version else { throw WorkflowError("工作流协议不兼容，请使用匹配的 App 版本停服并更新") }
        return payload.body
    }

    package static func service(in app: URL) -> URL {
        app.appendingPathComponent("Contents/MacOS/ElinkWorkflowService")
    }

    // 当前发布包使用临时签名。只接受同一个已校验包中精确的程序签名，不能按标识符或 PID 放行。
    package static func requirement(for url: URL) throws -> String {
        var code: SecStaticCode?
        var info: CFDictionary?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), nil) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let hash = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data, hash.count == 20 else {
            throw WorkflowError("无法验证配套工作流组件的代码签名")
        }
        let spec = "cdhash H\"" + hash.map { String(format: "%02x", $0) }.joined() + "\""
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(spec as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess else {
            throw WorkflowError("工作流组件签名不匹配")
        }
        return spec
    }
}
