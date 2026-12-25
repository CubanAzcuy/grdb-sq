import SwiftMultiplatformRuntime

/// AndroidX `Lifecycle.repeatOnLifecycle` for SwiftMultiplatformRuntime's `Lifecycle`.
///
/// Runs `block` in a child task every time the lifecycle moves to (or is already at) at least
/// `targetState`, cancelling and awaiting that child task whenever the lifecycle drops below
/// `targetState`. Completes cleanly when the lifecycle reaches `.destroyed` or when the calling
/// task is cancelled; the `LifecycleObservation` is removed on every exit path. Errors thrown by
/// `block` are rethrown (cancellation of the block by `repeatOnLifecycle` itself is not).
public extension Lifecycle {
    @MainActor
    func repeatOnLifecycle(
        state targetState: Lifecycle.State,
        _ block: @escaping @MainActor () async throws -> Void
    ) async rethrows {
        precondition(
            targetState != .initialized,
            "repeatOnLifecycle cannot be used with the INITIALIZED lifecycle state."
        )
        if currentStateUntracked == .destroyed { return }

        final class ChildBox: @unchecked Sendable {
            var task: Task<Void, Error>?
            var continuation: AsyncStream<Void>.Continuation?
        }
        let childBox = ChildBox()
        var observation: LifecycleObservation?
        let events = AsyncStream<Void>(bufferingPolicy: .unbounded) { continuation in
            childBox.continuation = continuation
            observation = addObserver { _ in continuation.yield(()) }
        }
        defer {
            observation?.cancel()
            childBox.continuation?.finish()
        }

        func launchChild() {
            childBox.task = Task { @MainActor in
                do { try await block() } catch {
                    // A failure ends the watching at once, so it is rethrown now and not only at the next stop.
                    if !(error is CancellationError) { childBox.continuation?.finish() }
                    throw error
                }
            }
        }
        func cancelChild() async throws {
            guard let running = childBox.task else { return }
            childBox.task = nil
            running.cancel()
            do {
                _ = try await running.value
            } catch is CancellationError {
                // Expected: repeatOnLifecycle cancelled the block itself.
            }
        }

        if currentStateUntracked >= targetState {
            launchChild()
        }

        let stop = childBox.continuation!
        try await withTaskCancellationHandler {
            for await _ in events {
                if Task.isCancelled || currentStateUntracked == .destroyed {
                    try await cancelChild()
                    break
                } else if currentStateUntracked >= targetState {
                    if childBox.task == nil { launchChild() }
                } else {
                    try await cancelChild()
                }
            }
            try await cancelChild()
        } onCancel: {
            stop.finish()          // only this, on whatever thread cancels: the loop ends and cancels the child on the main actor
        }
    }
}
