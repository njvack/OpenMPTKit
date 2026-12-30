import Synchronization

/// Lets other threads cut short whatever a task is waiting for.
final class Interrupter: Sendable {
    private struct State {
        var isInterrupted = false
        var isFinished = false
        var cancel: (@Sendable () -> Void)?
    }

    private let state = Mutex(State())

    /// Ends the current wait, and any later one until `reset()`.
    func interrupt() {
        let cancel = state.withLock { state in
            state.isInterrupted = true
            return state.cancel
        }
        cancel?()
    }

    /// Like `interrupt()`, but `reset()` doesn't undo it.
    func finish() {
        state.withLock { $0.isFinished = true }
        interrupt()
    }

    /// Call before looking for whatever interruptions are about.
    func reset() {
        state.withLock { $0.isInterrupted = $0.isFinished }
    }

    /// Runs `operation`, whose task is cancelled when interrupted.
    func run<Result: Sendable>(_ operation: @escaping @Sendable () async -> Result) async -> Result {
        let task = Task(operation: operation)
        let isInterrupted = state.withLock { state in
            state.cancel = { task.cancel() }
            return state.isInterrupted
        }
        if isInterrupted {
            task.cancel()
        }
        let result = await task.value
        state.withLock { $0.cancel = nil }
        return result
    }

    /// Returns false if it was interrupted.
    func wait(for duration: Duration) async -> Bool {
        await run {
            do {
                try await Task.sleep(for: duration)
                return true
            } catch {
                return false
            }
        }
    }
}
