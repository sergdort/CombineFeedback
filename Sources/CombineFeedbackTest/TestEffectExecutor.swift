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
///
/// The executor of an ``EffectOrderRun`` is different in one way: ``checkEffectOrders(_:limit:_:)``
/// decides which ready job runs next. It can also hold a ready job back until no other job is
/// ready, and a ``TestStore/send(_:)`` can run ready jobs first. `runCurrent()` still returns only
/// when no job is ready, the held ones included.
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

  private struct Job {
    let job: UnownedJob
    /// The number of the job in the order in which jobs became ready, from 1.
    let id: Int
    /// Only an executor of a search records it.
    let origin: EffectOrderRecorder.Origin?
  }

  private struct Queue {
    var jobs: [Job] = []
    /// The jobs that a run of `checkEffectOrders` holds back, oldest first. `runCurrent()` empties
    /// it before it returns, unless the run does not go idle.
    var held: [Job] = []
    var picker: Picker
    var jobCount = 0

    mutating func next() -> UnownedJob? {
      guard !jobs.isEmpty else { return nil }
      return jobs.remove(at: picker.index(below: jobs.count)).job
    }
  }

  private let queue: Mutex<Queue>

  /// Not `nil` for the executor of a run of `checkEffectOrders`.
  let recorder: EffectOrderRecorder?

  public init(order: Order = .fifo) {
    recorder = nil
    switch order {
    case .fifo: queue = Mutex(Queue(picker: .fifo))
    case let .seeded(seed): queue = Mutex(Queue(picker: .seeded(SplitMix64(state: seed))))
    }
  }

  init(recorder: EffectOrderRecorder) {
    self.recorder = recorder
    self.queue = Mutex(Queue(picker: .fifo))
  }

  /// The number of jobs that wait for `runCurrent()`.
  public var pendingJobCount: Int {
    queue.withLock { $0.jobs.count + $0.held.count }
  }

  public func enqueue(_ job: consuming ExecutorJob) {
    let job = UnownedJob(job)
    let origin = recorder?.origin()
    queue.withLock { queue in
      queue.jobCount += 1
      queue.jobs.append(Job(job: job, id: queue.jobCount, origin: origin))
    }
  }

  /// Runs every ready job, including jobs that those jobs queue, until no job is ready.
  ///
  /// Each job runs until its task suspends again: on a gate, a clock sleep, an `AsyncStream`,
  /// or work on another executor.
  ///
  /// Returns the number of jobs that ran.
  @discardableResult
  public func runCurrent() -> Int {
    if let recorder { return runChoosing(recorder) }
    var count = 0
    while let job = queue.withLock({ $0.next() }) {
      job.runSynchronously(on: asUnownedTaskExecutor())
      count += 1
    }
    return count
  }

  // MARK: - A run of `checkEffectOrders`

  // Only the thread of the run removes jobs, so an index into the queue stays right after the
  // lock is released. Other threads only append.

  private var readyIDs: [Int] {
    queue.withLock { $0.jobs.map(\.id) }
  }

  private func runChoosing(_ recorder: EffectOrderRecorder) -> Int {
    var count = 0
    while true {
      let (ready, held) = queue.withLock { ($0.jobs.map(\.id), $0.held.map(\.id)) }
      if ready.isEmpty {
        // Nothing else is ready, so the oldest held job runs now. This is not a choice.
        guard !held.isEmpty, recorder.takeStep() else { return count }
        run(queue.withLock { $0.held.removeFirst() }, recorder, reordering: .heldBack)
      } else {
        // With one job that waits, to hold it back changes nothing.
        let choice = EffectOrderRecorder.Choice(
          kind: .run,
          jobs: ready,
          held: held,
          canHold: recorder.allowsHolds && ready.count + held.count >= 2
        )
        let option = choice.count == 1 ? 0 : recorder.choose(choice)
        if option == ready.count {
          hold(recorder)
          continue
        }
        guard recorder.takeStep() else { return count }
        let job = queue.withLock { $0.jobs.remove(at: option) }
        run(job, recorder, reordering: option == 0 ? nil : .overtook(job: ready[0]))
      }
      count += 1
    }
  }

  /// Holds back the oldest ready job.
  private func hold(_ recorder: EffectOrderRecorder) {
    let job = queue.withLock { queue in
      let job = queue.jobs.removeFirst()
      queue.held.append(job)
      return job
    }
    recorder.hold(job.id, origin: job.origin!)
  }

  private func run(
    _ next: Job,
    _ recorder: EffectOrderRecorder,
    reordering: EffectOrderRecorder.Reordering?
  ) {
    recorder.beginJob(next.id, origin: next.origin!, reordering: reordering)
    next.job.runSynchronously(on: asUnownedTaskExecutor())
    recorder.endStep()
  }

  /// The choice point before a test store sends `event`: send now, or run a ready job first and
  /// choose again. Returns `true` when the caller must call `didSend()` after the send.
  func willSend(_ event: any Sendable, store: Int) -> Bool {
    guard let recorder, !recorder.isInStep else { return false }
    while true {
      let ids = readyIDs
      guard !ids.isEmpty, !recorder.isStuck else { break }
      let option = recorder.choose(.init(kind: .send, jobs: ids))
      guard option > 0, recorder.takeStep() else { break }
      let job = queue.withLock { $0.jobs.remove(at: option - 1) }
      run(job, recorder, reordering: .ranBeforeSend(event))
    }
    return recorder.beginSend(event, store: store)
  }

  func didSend() {
    recorder?.endStep()
  }

  /// Runs the tasks that a released store cancelled. A search makes no choice here and records
  /// nothing. It gives up on a task that does not end.
  func drain() {
    guard let recorder else {
      runCurrent()
      return
    }
    recorder.beginCleanup()
    defer { recorder.endCleanup() }
    // A run that did not go idle can leave held jobs. They go first: a job that polls can wait
    // for one of them.
    queue.withLock { queue in
      queue.jobs.insert(contentsOf: queue.held, at: 0)
      queue.held = []
    }
    var count = 0
    while count < EffectOrderRecorder.stepLimit, let job = queue.withLock({ $0.next() }) {
      job.runSynchronously(on: asUnownedTaskExecutor())
      count += 1
    }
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
