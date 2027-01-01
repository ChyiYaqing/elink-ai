import Foundation
import Security
import WorkflowProtocol

final class WorkflowEndpoint: NSObject, NSXPCListenerDelegate, WorkflowTransport {
    let engine: WorkflowEngine
    private let session: SecuritySessionId

    init(_ engine: WorkflowEngine) throws {
        self.engine = engine
        var sid: SecuritySessionId = 0
        guard SessionGetInfo(callerSecuritySession, &sid, nil) == errSecSuccess else {
            throw WorkflowError("无法确认登录会话")
        }
        session = sid
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == geteuid(),
              UInt32(bitPattern: connection.auditSessionIdentifier) == session else { return false }
        connection.exportedInterface = NSXPCInterface(with: WorkflowTransport.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func request(_ data: Data, reply: @escaping (Data) -> Void) {
        Task {
            do {
                let request = try WorkflowWire.decode(WorkflowRequest.self, data)
                reply(try WorkflowWire.encode(await engine.handle(request)))
            } catch {
                reply((try? WorkflowWire.encode(WorkflowReply.failed(error.localizedDescription))) ?? Data())
            }
        }
    }
}

func runService() throws {
    guard let executable = Bundle.main.executableURL else { throw WorkflowError("找不到服务可执行文件") }
    let app = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    guard app.pathExtension == "app", Bundle(url: app)?.bundleIdentifier == "local.elink-ai.bridge" else {
        throw WorkflowError("请使用打包后的 Elink AI")
    }
    let requirement = try WorkflowWire.requirement(for: app)
    _ = try WorkflowWire.requirement(for: WorkflowWire.service(in: app))
    if CommandLine.arguments.dropFirst().elementsEqual(["--verify-package"]) {
        print(WorkflowWire.compatibility)
        return
    }

    let directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                appropriateFor: nil, create: true)
    let engine = try WorkflowEngine(root: directory.appendingPathComponent("ElinkAI/Workflow"))
    signal(SIGTERM, SIG_IGN)
    let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    termination.setEventHandler {
        Task {
            await engine.terminate()
            exit(EXIT_SUCCESS)
        }
    }
    termination.resume()
    let endpoint = try WorkflowEndpoint(engine)
    let listener = NSXPCListener(machServiceName: WorkflowWire.label)
    listener.setConnectionCodeSigningRequirement(requirement)
    listener.delegate = endpoint
    listener.resume()
    let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
    timer.schedule(deadline: .now(), repeating: 2)
    timer.setEventHandler { Task { await engine.tick() } }
    timer.resume()
    withExtendedLifetime((endpoint, listener, timer, termination)) { dispatchMain() }
}

do {
    try runService()
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(EXIT_FAILURE)
}
