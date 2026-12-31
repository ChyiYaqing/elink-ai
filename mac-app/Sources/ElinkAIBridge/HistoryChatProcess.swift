import Foundation
import HarnessKit

final class HistoryChatProcess {
    private let process = ManagedProcess()
    typealias Outcome = ManagedProcess.Outcome

    func run(cli: HistoryChatCLI, binary: String, resume: String?, directory: URL, prompt: String, model: String? = nil,
             rawLine: ((Data) -> Void)? = nil,
             event: @escaping (HistoryChatEvent) -> Void) throws -> Outcome {
        let lines = OutputLines { line in
            rawLine?(line)
            cli.parse(line).forEach(event)
        }
        let result = try process.run(binary: binary, directory: directory, environment: HistoryChatEnvironment.current(),
                                     inputData: cli == .grok ? Data(prompt.utf8) : try cli.stdin(prompt),
                                     promptFileRequired: cli == .grok, arguments: {
            cli.arguments(resume: resume, promptFile: $0, model: model)
        }, outputChunk: lines.append)
        lines.finish()
        return result
    }

    func cancel() { process.cancel() }
    func stopImmediately() { process.stopImmediately() }
}
