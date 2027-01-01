import Foundation
import ServiceManagement
import WorkflowProtocol

enum WorkflowUpgrade {
    struct RollbackFailed: Error {}

    /// 没启用过工作流时保持原来的安装路径。已启用时绝不在旧服务仍接单的情况下换包。
    static func replace(_ bundle: URL, with staged: URL) throws {
        guard WorkflowClient.packaged, bundle.standardizedFileURL == Bundle.main.bundleURL.standardizedFileURL,
              WorkflowClient.agent.status == .enabled else {
            return try UpdateInstaller.replace(bundle, with: staged)
        }
        let plist = staged.appendingPathComponent("Contents/Library/LaunchAgents/" + WorkflowWire.plist)
        guard let data = try? Data(contentsOf: plist),
              let config = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              config["Label"] as? String == WorkflowWire.label,
              config["BundleProgram"] as? String == "Contents/MacOS/ElinkWorkflowService",
              (config["MachServices"] as? [String: Bool])?[WorkflowWire.label] == true else {
            throw UpdateInstallError.packageInvalid(tr("缺少配套的工作流服务", "Missing workflow service"))
        }
        _ = try WorkflowWire.requirement(for: staged)
        _ = try WorkflowWire.requirement(for: WorkflowWire.service(in: staged))
        try probe(WorkflowWire.service(in: staged), "--verify-package")
        try probe(staged.appendingPathComponent("Contents/MacOS/ElinkAIBridge"), "--workflow-protocol")
        try coordinate(stop: {
            try WorkflowLink().stop(upgrade: true)
            try WorkflowClient.agent.unregister()
        }, swap: {
            try UpdateInstaller.replace(bundle, with: staged)
        }, start: {
            let agent = SMAppService.agent(plistName: WorkflowWire.plist)
            try agent.register()
            guard agent.status == .enabled else { throw WorkflowLink.invalid }
            // 换包前进程的签名已不匹配。由刚安装的主程序与新服务握手。
            try probe(bundle.appendingPathComponent("Contents/MacOS/ElinkAIBridge"), "--workflow-probe")
        }, undoStart: {
            let agent = SMAppService.agent(plistName: WorkflowWire.plist)
            if agent.status != .notRegistered { try agent.unregister() }
        })
    }

    private static func probe(_ executable: URL, _ mode: String) throws {
        let check = try UpdateChecker.runCLI(executable, arguments: [mode], timeout: 25)
        guard !check.timedOut, check.status == 0,
              String(decoding: check.stdout, as: UTF8.self).trimmingCharacters(in: .newlines) == WorkflowWire.compatibility
        else { throw WorkflowLink.invalid }
    }

    static func coordinate(stop: () throws -> Void, swap: () throws -> Void, start: () throws -> Void,
                           undoStart: () throws -> Void = {}) throws {
        try stop()
        do { try swap() }
        catch {
            try start()
            throw error
        }
        do { try start() }
        catch {
            // RENAME_SWAP 让暂存路径仍指向上一版本。
            do {
                try undoStart()
                try swap()
            } catch { throw RollbackFailed() }
            try start()
            throw error
        }
    }
}
