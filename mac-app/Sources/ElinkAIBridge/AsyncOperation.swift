import Combine
import Foundation

enum AsyncOperationScope: Hashable, CaseIterable {
    case usageRefresh
    case bridgeAddress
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

final class CancellableOperation {
    private let lock = NSLock()
    private var cancelled = false
    private var onCancel: [() -> Void] = []

    var isCancelled: Bool { lock.withLock { cancelled } }

    func addCleanup(_ block: @escaping () -> Void) {
        let runNow = lock.withLock {
            if cancelled { return true }
            onCancel.append(block)
            return false
        }
        if runNow { block() }
    }

    func cancel() {
        let blocks = lock.withLock { () -> [() -> Void] in
            guard !cancelled else { return [] }
            cancelled = true
            defer { onCancel.removeAll() }
            return onCancel
        }
        blocks.forEach { $0() }
    }

    static func task(_ task: URLSessionTask) -> CancellableOperation {
        let op = CancellableOperation()
        op.addCleanup { [weak task] in task?.cancel() }
        return op
    }

    static var noop: CancellableOperation { CancellableOperation() }
}

final class AsyncOperationStore: ObservableObject {
    @Published private(set) var phases: [AsyncOperationScope: AsyncOperationPhase] = [:]
    private var handles: [AsyncOperationScope: CancellableOperation] = [:]
    private var retries: [AsyncOperationScope: () -> Void] = [:]
    private var dismissTimers: [AsyncOperationScope: DispatchWorkItem] = [:]
    var successAutoDismissDelay: TimeInterval? = 4
    var scheduleDismiss: (TimeInterval, DispatchWorkItem) -> Void = { delay, item in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    func phase(for scope: AsyncOperationScope) -> AsyncOperationPhase {
        phases[scope] ?? .idle
    }

    func isRunning(_ scope: AsyncOperationScope) -> Bool { phase(for: scope).isRunning }

    var isDeviceBusy: Bool { isRunning(.deviceAction) || isRunning(.deviceAutoPair) }

    func isCurrent(_ handle: CancellableOperation, for scope: AsyncOperationScope) -> Bool {
        handles[scope] === handle && !handle.isCancelled
    }

    func start(_ scope: AsyncOperationScope, message: String, progress: Double? = nil,
               handle: CancellableOperation? = nil, retry: (() -> Void)? = nil) {
        clear(scope)
        handles[scope] = handle
        retries[scope] = retry
        phases[scope] = .running(message: message, progress: progress, cancellable: handle != nil)
    }

    func updateProgress(_ scope: AsyncOperationScope, message: String, progress: Double? = nil) {
        guard case let .running(_, _, cancellable) = phases[scope] else { return }
        phases[scope] = .running(message: message, progress: progress, cancellable: cancellable)
    }

    func attachHandle(_ handle: CancellableOperation, for scope: AsyncOperationScope) {
        guard case let .running(message, progress, _) = phases[scope] else { return }
        if handles[scope] !== handle { handles.updateValue(handle, forKey: scope)?.cancel() }
        phases[scope] = .running(message: message, progress: progress, cancellable: true)
    }

    func succeed(_ scope: AsyncOperationScope, message: String) {
        handles[scope] = nil
        retries[scope] = nil
        dismissTimers.removeValue(forKey: scope)?.cancel()
        phases[scope] = .succeeded(message: message)
        guard let delay = successAutoDismissDelay else { return }
        let item = DispatchWorkItem { [weak self] in self?.dismiss(scope) }
        dismissTimers[scope] = item
        scheduleDismiss(delay, item)
    }

    func fail(_ scope: AsyncOperationScope, message: String, retry: (() -> Void)? = nil) {
        handles[scope] = nil
        dismissTimers.removeValue(forKey: scope)?.cancel()
        if let retry { retries[scope] = retry }
        phases[scope] = .failed(message: message, retryable: retries[scope] != nil)
    }

    func retry(_ scope: AsyncOperationScope) { retries[scope]?() }

    func cancel(_ scope: AsyncOperationScope) { reset(scope) }

    func dismiss(_ scope: AsyncOperationScope) {
        dismissTimers.removeValue(forKey: scope)?.cancel()
        if !isRunning(scope) { retries[scope] = nil }
        phases[scope] = nil
    }

    func set(_ phase: AsyncOperationPhase, for scope: AsyncOperationScope) {
        clear(scope)
        phases[scope] = phase == .idle ? nil : phase
    }

    func reset(_ scope: AsyncOperationScope) {
        set(.idle, for: scope)
    }

    private func clear(_ scope: AsyncOperationScope) {
        dismissTimers.removeValue(forKey: scope)?.cancel()
        retries[scope] = nil
        handles.removeValue(forKey: scope)?.cancel()
    }
}
