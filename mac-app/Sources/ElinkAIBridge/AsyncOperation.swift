import Combine
import Foundation

enum AsyncOperationScope: Hashable, CaseIterable {
    case usageRefresh
    case deviceAction
    case deviceAutoPair
    case claudeTokenValidation
    case vpsValidation
    case cloudSync
    case appUpdate
}

enum AsyncOperationPhase: Equatable {
    case idle
    case running(message: String, progress: Double? = nil, cancellable: Bool = false)
    case succeeded(message: String)
    case failed(message: String, retryable: Bool = false)

    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }
}

final class AsyncOperationStore: ObservableObject {
    @Published private(set) var phases: [AsyncOperationScope: AsyncOperationPhase] = [:]

    func phase(for scope: AsyncOperationScope) -> AsyncOperationPhase {
        phases[scope] ?? .idle
    }

    func set(_ phase: AsyncOperationPhase, for scope: AsyncOperationScope) {
        if phase == .idle {
            reset(scope)
        } else {
            phases[scope] = phase
        }
    }

    func reset(_ scope: AsyncOperationScope) {
        phases.removeValue(forKey: scope)
    }
}
