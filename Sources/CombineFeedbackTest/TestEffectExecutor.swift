import CombineFeedback
import IssueReporting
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
/// A queued task keeps its executor alive, and the executor keeps the task. When a test uses
/// this executor with a `Store` of its own, it calls `runCurrent()` once more after it releases
/// the store, so the cancelled effects run to their end. `TestStore` does this itself.
///
/// `runCurrent()` does not wait for work on other executors: a `@MainActor` call, an actor
/// with a custom executor, or a real queue. The task resumes on this executor when that work
/// ends, and a later `runCurrent()` runs it. A test cannot know when that work ends, so
/// `TestStore` does not support it: keep effects on this executor.
public final class TestEffectExecutor: TaskExecutor, Sendable {
  /// The order in which `runCurrent()` runs the ready jobs.
  ///
  /// `fifo` shows one order only. On a real executor, two jobs that are ready at the same time
  /// can run in either order. A test of a rule that must hold in every order, for example for
  /// a lane or for two effects that race, can run many seeds. A failure repeats with its seed.
  public enum Order: Sendable {
    /// The order in which the jobs became ready.
    case fifo
    /// A random order. The same seed gives the same order for the same test.
    case seeded(UInt64)
  }

  /// Which of the ready jobs runs next.
  private enum Picker {
    case fifo
    case seeded(SplitMix64)

    /// The index of the job to run, below `count`.
    mutating func index(below count: Int) -> Int {
      switch self {
      case .fifo:
        return 0
      case var .seeded(generator):
        defer { self = .seeded(generator) }
        return generator.next(below: count)
      }
    }
  }

  private struct Queue {
    var jobs: [UnownedJob] = []
    var picker: Picker

    mutating func next() -> UnownedJob? {
      guard !jobs.isEmpty else { return nil }
      return jobs.remove(at: picker.index(below: jobs.count))
    }
  }

  private let queue: Mutex<Queue>

  public init(order: Order = .fifo) {
    switch order {
    case .fifo: queue = Mutex(Queue(picker: .fifo))
    case let .seeded(seed): queue = Mutex(Queue(picker: .seeded(SplitMix64(state: seed))))
    }
  }

  /// The number of jobs that wait for `runCurrent()`.
  public var pendingJobCount: Int {
    queue.withLock { $0.jobs.count }
  }

  public func enqueue(_ job: consuming ExecutorJob) {
    let job = UnownedJob(job)
    queue.withLock { $0.jobs.append(job) }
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
    while let job = queue.withLock({ $0.next() }) {
      job.runSynchronously(on: asUnownedTaskExecutor())
      count += 1
    }
    return count
  }
}

extension TestEffectExecutor: ManualEffectExecutor {
  package func reportMainEffectOffTheMainThread() {
    reportIssue(
      """
      An `OnEventOnMain` effect had to run, but this test is not on the main thread. The effect \
      did not run. Mark the test or its suite `@MainActor`.
      """
    )
  }
}

/// A small generator with a fixed algorithm, so a seed gives the same order on every platform
/// and in every Swift version.
private struct SplitMix64 {
  var state: UInt64

  mutating func next(below count: Int) -> Int {
    state &+= 0x9E37_79B9_7F4A_7C15
    var value = state
    value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
    value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
    return Int((value ^ (value >> 31)) % UInt64(count))
  }
}
