import Synchronization

/// A clock that moves only when the test calls `advance(by:)`.
///
/// `advance(by:)` only makes the sleeping tasks ready. With a `TestEffectExecutor`, the test
/// runs them with `runCurrent()`.
final class ManualClock: Clock, Sendable {
  struct Instant: InstantProtocol {
    var offset: Duration = .zero

    func advanced(by duration: Duration) -> Instant {
      Instant(offset: offset + duration)
    }

    func duration(to other: Instant) -> Duration {
      other.offset - offset
    }

    static func < (lhs: Instant, rhs: Instant) -> Bool {
      lhs.offset < rhs.offset
    }
  }

  private struct Timeline {
    var now = Instant()
    var nextSleep = 0
    var sleeps: [Int: (deadline: Instant, continuation: CheckedContinuation<Void, any Error>)] = [:]
    /// Sleeps whose task was cancelled before the sleep registered its continuation.
    var cancelledEarly: Set<Int> = []
  }

  private let timeline = Mutex(Timeline())

  var now: Instant {
    timeline.withLock { $0.now }
  }

  var minimumResolution: Duration {
    .zero
  }

  func sleep(until deadline: Instant, tolerance _: Duration?) async throws {
    let sleep = timeline.withLock { timeline in
      defer { timeline.nextSleep += 1 }
      return timeline.nextSleep
    }
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        let result: Result<Void, any Error>? = timeline.withLock { timeline in
          if timeline.cancelledEarly.remove(sleep) != nil { return .failure(CancellationError()) }
          if deadline <= timeline.now { return .success(()) }
          timeline.sleeps[sleep] = (deadline, continuation)
          return nil
        }
        if let result { continuation.resume(with: result) }
      }
    } onCancel: {
      let continuation = timeline.withLock { timeline in
        let continuation = timeline.sleeps.removeValue(forKey: sleep)?.continuation
        if continuation == nil { timeline.cancelledEarly.insert(sleep) }
        return continuation
      }
      continuation?.resume(throwing: CancellationError())
    }
  }

  /// Moves the time forward and ends every sleep whose deadline is not in the future.
  func advance(by duration: Duration) {
    let due = timeline.withLock { timeline in
      timeline.now = timeline.now.advanced(by: duration)
      let due = timeline.sleeps.filter { $0.value.deadline <= timeline.now }
      for sleep in due.keys { timeline.sleeps[sleep] = nil }
      return due.sorted { $0.key < $1.key }.map(\.value.continuation)
    }
    for continuation in due { continuation.resume() }
  }
}
