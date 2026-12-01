import Foundation

/// Runs the async effects of one `OnChange` or `OnEvent` lane one after the other.
///
/// `flatMapLatest` cancels the previous effect and subscribes the next one in the same
/// call. Cancelling a Swift `Task` is cooperative, so the old task can still run when the
/// new one starts. A lane closes that gap: each task awaits the end of the task that was
/// launched before it, and only then runs its own work.
///
/// The wait happens inside the new task. `launch` and `Task.cancel()` never block a
/// thread. A task that is cancelled while it waits does not run its work. It still ends
/// after its predecessor, so the task after it waits for the whole chain.
///
/// A lane belongs to one run of one feedback. Do not share a lane between feedbacks or
/// between stores.
final class EffectLane: @unchecked Sendable {
  private let last = Atomic<Task<Void, Never>?>(nil)

  /// Starts `body` after the previously launched task has ended.
  ///
  /// - Returns: The new task. The caller owns its cancellation.
  func launch(_ body: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
    last.modify { last in
      let previous = last
      let task = Task {
        await previous?.value
        await body()
      }
      last = task
      return task
    }
  }
}
