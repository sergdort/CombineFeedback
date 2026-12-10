import Synchronization

/// A serial task executor that runs nothing until the test calls `runCurrent()`.
///
/// A `Store` started with this executor, or a `TestStore`, starts every async effect on it.
/// An effect task then makes progress only inside `runCurrent()`, on the thread that calls it.
/// This takes the race out of the test: the test, not the global executor, decides when
/// effects run.
///
/// A task resumes on this executor too, because it keeps the executor as its preference
/// (SE-0417). So a gate release, a `TestClock.advance`, and an `AsyncStream` yield only queue
/// the resumed task. The test runs it with `runCurrent()`.
///
/// `runCurrent()` does not wait for work on other executors: a `@MainActor` call, an actor
/// with a custom executor, or a real queue. The task resumes on this executor when that work
/// ends, and a later `runCurrent()` runs it. A test cannot know when that work ends, so
/// `TestStore` does not support it: keep effects on this executor.
public final class TestEffectExecutor: TaskExecutor, Sendable {
  private let jobs = Mutex<[UnownedJob]>([])

  public init() {}

  /// The number of jobs that wait for `runCurrent()`.
  public var pendingJobCount: Int {
    jobs.withLock { $0.count }
  }

  public func enqueue(_ job: consuming ExecutorJob) {
    let job = UnownedJob(job)
    jobs.withLock { $0.append(job) }
  }

  /// Runs every ready job, including jobs that those jobs queue, until no job is ready.
  ///
  /// Each job runs until its task suspends again: on a gate, a clock sleep, an `AsyncStream`,
  /// or work on another executor.
  ///
  /// Returns the number of jobs that ran.
  @discardableResult
  public func runCurrent() -> Int {
    var count = 0
    while let job = dequeue() {
      job.runSynchronously(on: asUnownedTaskExecutor())
      count += 1
    }
    return count
  }

  private func dequeue() -> UnownedJob? {
    jobs.withLock { $0.isEmpty ? nil : $0.removeFirst() }
  }
}
