import Foundation
import HarnessKit
import WorkflowProtocol

/// 每次调用独占一个 stdio 会话。宿主已给整个进程组施加角色沙箱，不能再嵌套 Seatbelt。
final class CodexTurn {
    static let policy = ["type": "externalSandbox", "networkAccess": "restricted"]
    private typealias Object = [String: Any]
    private let pipe = Pipe()
    var input: FileHandle { pipe.fileHandleForReading }
    private let role: HarnessRole
    private let prompt: String
    private let cwd: String
    private let requestedModel: String?
    private let progress: () -> Void
    private var awaiting = 1
    private var thread: String?
    private var turn: String?
    private var model: String?
    private var answer = Answer()
    private var ended = false
    private var failure: Error?

    // 部分模型没有 phase。增量完成事件和结束快照必须采用相同的取值规则。
    private struct Answer {
        private struct Message: Equatable {
            let text: String
            let interim: Bool
        }
        private var messages: [String: Message] = [:]
        private var lastID: String?
        private var explicit = false
        var text: String? { lastID.flatMap { messages[$0]?.text } }

        mutating func record(_ item: Object) throws {
            guard item["type"] as? String == "agentMessage" else { return }
            guard let id = item["id"] as? String, !id.isEmpty, messages[id] == nil,
                  let value = item["text"] as? String else { throw HarnessFailure.malformed }
            let phase = item["phase"] as? String
            let interim = phase == "commentary" || phase == "partial_answer"
            messages[id] = Message(text: value.trimmingCharacters(in: .whitespacesAndNewlines), interim: interim)
            if interim { return }
            guard !explicit, item["phase"] == nil || item["phase"] is NSNull || phase == "final_answer" else {
                throw HarnessFailure.malformed
            }
            explicit = phase == "final_answer"
            lastID = id
        }

        func confirm(_ turn: Object) throws {
            // 旧版只发完成状态。新版只有 notLoaded 表示未提供内容，空摘要不能替代最终答复。
            guard turn["items"] != nil || turn["itemsView"] != nil else { return }
            guard let items = turn["items"] as? [Object] else { throw HarnessFailure.malformed }
            if let view = turn["itemsView"] {
                switch view as? String {
                case "notLoaded" where items.isEmpty: return
                case "full", "summary": break
                default: throw HarnessFailure.malformed
                }
            }
            var summary = Answer()
            for item in items { try summary.record(item) }
            guard let lastID, summary.lastID == lastID,
                  summary.messages.allSatisfy({ messages[$0.key] == $0.value }) else {
                throw HarnessFailure.rejected
            }
        }
    }

    init(seat: Seat, role: HarnessRole, prompt: String, tree: URL, progress: @escaping () -> Void) throws {
        self.role = role
        self.prompt = prompt
        self.cwd = tree.physicalPath
        self.requestedModel = seat.model
        self.progress = progress
        // 只影响本条管道。CLI 在读取下一条请求前退出时，写入报错而不会终止后台服务。
        guard fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw WorkflowError("无法准备 Codex 输入管道")
        }
        try send("initialize", id: 1, ["clientInfo": ["name": "elink_workflow", "version": "1"]])
    }

    private func send(_ method: String, id: Int? = nil, _ params: Object) throws {
        var request: Object = ["method": method, "params": params]
        request["id"] = id
        var data = try JSONSerialization.data(withJSONObject: request, options: .withoutEscapingSlashes)
        data.append(10)
        try pipe.fileHandleForWriting.write(contentsOf: data)
    }

    func consume(_ data: Data) {
        guard failure == nil else { return }
        do {
            guard let row = try JSONSerialization.jsonObject(with: data) as? Object else { throw HarnessFailure.malformed }
            if let id = row["id"] {
                // 不应答服务端发起的权限、工具或交互请求。
                guard let id = id as? NSNumber, CFGetTypeID(id) != CFBooleanGetTypeID(), id == NSNumber(value: awaiting),
                      row["method"] == nil, row["error"] == nil,
                      let result = row["result"] as? Object else { throw HarnessFailure.rejected }
                try receive(result)
                awaiting += 1
            } else {
                guard let method = row["method"] as? String, let params = row["params"] as? Object else {
                    throw HarnessFailure.malformed
                }
                try notify(method, params)
            }
        } catch {
            failure = error
            try? pipe.fileHandleForWriting.close()
        }
    }

    private func isTrue(_ value: Any?) -> Bool {
        guard let flag = value as? NSNumber else { return false }
        return CFGetTypeID(flag) == CFBooleanGetTypeID() && flag.boolValue
    }

    private func receive(_ result: Object) throws {
        switch awaiting {
        case 1:
            try send("initialized", [:])
            var params: Object = ["cwd": cwd, "ephemeral": true, "approvalPolicy": "never",
                                  "sandbox": role == .implement ? "workspace-write" : "read-only"]
            params["model"] = requestedModel
            try send("thread/start", id: 2, params)
        case 2:
            guard let value = result["thread"] as? Object, let id = value["id"] as? String,
                  HarnessID.validID(id), isTrue(value["ephemeral"]), result["approvalPolicy"] as? String == "never",
                  let model = result["model"] as? String, !model.isEmpty,
                  requestedModel == nil || requestedModel == model else { throw HarnessFailure.rejected }
            thread = id
            self.model = model
            try send("turn/start", id: 3, ["threadId": id, "cwd": cwd, "approvalPolicy": "never",
                "sandboxPolicy": Self.policy, "input": [["type": "text", "text": prompt]]])
        case 3:
            try identify(result, status: "inProgress")
        default:
            throw HarnessFailure.malformed
        }
    }

    private func identify(_ params: Object, status: String) throws {
        guard let value = params["turn"] as? Object, let id = value["id"] as? String, HarnessID.validID(id),
              turn == nil || turn == id, value["status"] as? String == status,
              value["error"] == nil || value["error"] is NSNull else { throw HarnessFailure.rejected }
        turn = id
    }

    private func notify(_ method: String, _ params: Object) throws {
        if method == "error" {
            guard !ended, isTrue(params["willRetry"]) else { throw HarnessFailure.rejected }
            return
        }
        // 启动通知、文本增量和用量信息不能作为完成凭据。
        if method == "turn/failed" || method == "turn/interrupted" { throw HarnessFailure.rejected }
        guard ["turn/started", "item/completed", "turn/completed"].contains(method) else { return }
        guard !ended, let thread, params["threadId"] as? String == thread else { throw HarnessFailure.malformed }
        switch method {
        case "turn/started":
            try identify(params, status: "inProgress")
        case "item/completed":
            guard let turn, params["turnId"] as? String == turn, let item = params["item"] as? Object,
                  let type = item["type"] as? String else { throw HarnessFailure.malformed }
            if type == "commandExecution" || type == "fileChange" { progress() }
            try answer.record(item)
        default:
            guard awaiting == 4, turn != nil else { throw HarnessFailure.missingEnd }
            try identify(params, status: "completed")
            guard let snapshot = params["turn"] as? Object else { throw HarnessFailure.malformed }
            try answer.confirm(snapshot)
            ended = true
            try pipe.fileHandleForWriting.close()
        }
    }

    func finish(exit: Int32) throws -> AgentResponse {
        guard exit == 0 else { throw HarnessFailure.failed }
        if let failure { throw failure }
        guard ended else { throw HarnessFailure.missingEnd }
        guard let text = answer.text, !text.isEmpty else { throw HarnessFailure.empty }
        return AgentResponse(text: text, model: model)
    }
}
