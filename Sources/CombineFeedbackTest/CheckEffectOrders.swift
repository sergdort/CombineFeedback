/// Runs a test body again and again, each time with another order of its effects, and stops at
/// the first order that breaks a rule.
///
/// ```swift
/// try checkEffectOrders(.reorderings(upTo: 2)) { run in
///   let store = TestStore(initial: State(), machine: machine, effects: run.effects)
///   store.send(.search("a"))
///   store.send(.search("ab"))
///   store.runCurrent()
///   try run.check(store.state.results == ["ab"], "The results are for an old query.")
/// }
/// ```
///
/// The first run is the order of an ordinary ``TestStore``. Later runs change that order: an effect
/// job or a send runs earlier or later than its turn. ``TestStore/runCurrent()`` runs another ready
/// effect job first, or makes a job wait until no other job is ready. ``TestStore/send(_:)`` runs
/// ready effect jobs before it sends the event. Each such change is one reordering: a job that the
/// search makes wait can stay behind any number of steps for one reordering. The search does the
/// runs with fewer reorderings first.
///
/// `runCurrent()` leaves nothing ready to run. To test a call that is still in flight after it,
/// make the fake wait on a test clock or a gate. An effect that polls without one of them can
/// fail as "did not go idle", because the job that it waits for can be the one that waits.
///
/// A pass is evidence, not proof, and only for the events and the data of `body`.
///
/// `body` must make its store and its test doubles new in each run, and it must be
/// deterministic. Its effects only take turns when they suspend: see ``suspending(isolation:_:)``.
///
/// - Parameters:
///   - coverage: Which orders to run.
///   - limit: The largest number of runs, at least 1.
///   - body: The test. It passes `run.effects` to each ``TestStore`` and states its rule with
///     `run.check`.
/// - Throws: ``EffectOrderFailure`` at the first order that fails, and also when the search
///   cannot say that the body passes: it reached `limit`, the body is not deterministic, the
///   machine does not go idle, or the body has one order only. `CancellationError` when the task
///   of the test is cancelled.
public func checkEffectOrders(
  _ coverage: EffectOrderCoverage,
  limit: Int = 10_000,
  _ body: (EffectOrderRun) throws -> Void
) throws {
  var search = EffectOrderSearch(coverage, limit: limit)
  while let run = search.next() {
    try Task.checkCancellation()
    var thrown: (any Error)?
    do { try body(run) } catch { thrown = error }
    try search.finish(run, thrown: thrown)
  }
  try search.end()
}

/// The `async` form of ``checkEffectOrders(_:limit:_:)``, for a body that awaits, for example
/// to advance a test clock. `body` runs on the actor of the caller.
public func checkEffectOrders(
  _ coverage: EffectOrderCoverage,
  limit: Int = 10_000,
  isolation: isolated (any Actor)? = #isolation,
  _ body: (EffectOrderRun) async throws -> Void
) async throws {
  var search = EffectOrderSearch(coverage, limit: limit)
  while let run = search.next() {
    try Task.checkCancellation()
    var thrown: (any Error)?
    do { try await body(run) } catch { thrown = error }
    try search.finish(run, thrown: thrown)
  }
  try search.end()
}

/// Which orders ``checkEffectOrders(_:limit:_:)`` runs.
///
/// Each run is an order that the real loop can produce. The same body gives the same runs.
public struct EffectOrderCoverage: Sendable {
  let maxReorderings: Int

  /// A search budget: the runs with at most `count` reorderings. `count` is at least 1.
  ///
  /// A reordering runs an effect job or a send earlier or later than its turn. A job that the
  /// search makes wait can stay behind any number of steps for one reordering.
  ///
  /// The budget is not a list of orders. A larger count includes the orders of a smaller count.
  /// A later version can find more orders for the same count, and the number of runs can change.
  public static func reorderings(upTo count: Int) -> Self {
    precondition(count >= 1, "`reorderings(upTo:)` needs a count of at least 1.")
    return Self(maxReorderings: count)
  }

  /// Every order of the effect jobs and the sends. The number of runs grows very fast with the
  /// number of effects.
  public static var every: Self {
    Self(maxReorderings: .max)
  }
}

/// One run of ``checkEffectOrders(_:limit:_:)``.
public final class EffectOrderRun {
  /// The executor of this run. Pass it to each ``TestStore`` of the body.
  public let effects: TestEffectExecutor

  let recorder: EffectOrderRecorder

  init(recorder: EffectOrderRecorder) {
    self.recorder = recorder
    self.effects = TestEffectExecutor(recorder: recorder)
  }

  /// States a rule of the test. When `condition` is `false`, the search fails with `message`,
  /// also when the body catches the error that this method throws.
  public func check(_ condition: Bool, _ message: String) throws {
    guard !condition else { return }
    recorder.failCheck(message)
    throw FailedCheck(description: message)
  }

  private struct FailedCheck: Error, CustomStringConvertible {
    let description: String
  }
}

/// Why ``checkEffectOrders(_:limit:_:)`` failed. Its `description` is for a person: it has the
/// reason and, for a failed run, the steps of that run.
public struct EffectOrderFailure: Error, CustomStringConvertible {
  public let description: String

  init(description: String) {
    self.description = description
  }
}

/// The runs of one search, in the order of their number of reorderings.
private struct EffectOrderSearch {
  /// The choices of a run. The runs that branch from it share them.
  private final class Path {
    let taken: [Int]
    let choices: [EffectOrderRecorder.Choice]

    init(taken: [Int], choices: [EffectOrderRecorder.Choice]) {
      self.taken = taken
      self.choices = choices
    }
  }

  /// A run that waits: it takes the choices of `path` up to `position`, and there `option`.
  private struct Branch {
    var path: Path?
    var position = 0
    var option = 0
    var reorderings = 0
  }

  private let maxReorderings: Int
  private let limit: Int
  /// Every run of the search, at most `limit`. A branch with fewer reorderings comes first.
  private var branches = [Branch()]
  private var started = 0
  /// The number of reorderings of the first order that did not fit below `limit`.
  private var firstSkipped: Int?

  init(_ coverage: EffectOrderCoverage, limit: Int) {
    precondition(limit >= 1, "`checkEffectOrders` needs a limit of at least 1.")
    self.maxReorderings = coverage.maxReorderings
    self.limit = limit
  }

  mutating func next() -> EffectOrderRun? {
    guard started < branches.count else { return nil }
    let branch = branches[started]
    started += 1
    var script: [Int] = []
    var expected: [EffectOrderRecorder.Choice] = []
    if let path = branch.path {
      script = Array(path.taken[..<branch.position]) + [branch.option]
      expected = Array(path.choices[...branch.position])
    }
    let recorder = EffectOrderRecorder(
      script: script,
      expected: expected,
      // Without a bound, single steps reach every order, so a hold only adds runs.
      allowsHolds: maxReorderings < .max
    )
    return EffectOrderRun(recorder: recorder)
  }

  /// Fails the search for a bad run, and adds the branches of a good one.
  mutating func finish(_ run: EffectOrderRun, thrown: (any Error)?) throws {
    // A store that the body released has done this already. This is for other jobs.
    run.effects.drain()

    let summary = run.recorder.summary
    if summary.failedCheck == nil, let thrown, thrown is CancellationError, Task.isCancelled {
      throw thrown
    }

    var reasons: [String] = []
    if summary.isStuck {
      reasons.append(
        """
        The machine did not go idle: one run reached \(EffectOrderRecorder.stepLimit) effect jobs. \
        An effect can start itself again, or poll without a wait on a gate or a clock. A search \
        can make the job that a poll waits for wait without a bound.
        """
      )
    } else if let message = summary.failedCheck {
      reasons.append(message)
    } else if let thrown {
      reasons.append("The body threw an error: \(thrown)")
    }
    if summary.hasMismatch {
      reasons.append(
        """
        The body is not deterministic: this run did not offer the choices of the run that it \
        repeats. Make the store and the test doubles new in each run. Do not use real time, \
        random values, or work that leaves the effect executor.
        """
      )
    }

    let reorderings = branches[started - 1].reorderings
    guard reasons.isEmpty else {
      throw EffectOrderFailure(
        description: """
        checkEffectOrders failed: \(reasons.joined(separator: "\n"))
        Run \(started), with \(reorderings) reordering(s) of the first-in, first-out order.
        Steps:
        \(run.recorder.trace)
        """
      )
    }

    guard reorderings < maxReorderings else { return }
    let path = Path(taken: summary.taken, choices: summary.choices)
    // The choices before this position belong to the branches of an earlier run.
    let first = branches[started - 1].path == nil ? 0 : branches[started - 1].position + 1
    for position in first..<summary.choices.count {
      for option in 1..<summary.choices[position].count {
        guard branches.count < limit else {
          if firstSkipped == nil { firstSkipped = reorderings + 1 }
          return
        }
        branches.append(
          Branch(path: path, position: position, option: option, reorderings: reorderings + 1)
        )
      }
    }
  }

  /// Fails the search when its runs do not show that the body passes.
  func end() throws {
    if let firstSkipped {
      throw EffectOrderFailure(
        description: """
        checkEffectOrders did not check every order: it reached the limit of \(limit) runs. \
        No run failed, and the search did all runs with fewer than \(firstSkipped) \
        reordering(s). Use a smaller scenario, a smaller coverage, or a larger limit.
        """
      )
    }
    if branches.count == 1 {
      throw EffectOrderFailure(
        description: """
        checkEffectOrders found no competing effects: the body has one order only, so this check \
        tests nothing. Pass `run.effects` to each TestStore, and make the test doubles suspend: \
        use `suspending` in a handwritten fake, or `@Suspending` on a protocol.
        """
      )
    }
  }
}
