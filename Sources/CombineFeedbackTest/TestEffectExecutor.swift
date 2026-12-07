import Foundation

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
/// ends. The test then calls `runCurrent()` again, or waits with `TestStore.wait(until:)`.
public final class TestEffectExecutor: TaskExecutor, @unchecked Sendable {
  private let lock = NSLock()
  private var jobs: [UnownedJob] = []

  public init() {}

  /// The number of jobs that wait for `runCurrent()`.
  public var pendingJobCount: Int {
    lock.lock()
    defer { lock.unlock() }
    return jobs.count
  }

  public func enqueue(_ job: consuming ExecutorJob) {
    let job = UnownedJob(job)
    lock.lock()
    jobs.append(job)
    lock.unlock()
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
    lock.lock()
    defer { lock.unlock() }
    return jobs.isEmpty ? nil : jobs.removeFirst()
  }
}
