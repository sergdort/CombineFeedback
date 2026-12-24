import CasePaths
import CombineFeedback
import CombineFeedbackTest
import Synchronization
import Testing

// MARK: - A search whose results can arrive in any order

private struct SearchState: Sendable {
  var query = ""
  var shown = ""
  /// The events in the order in which the loop reduced them.
  var log: [String] = []
}

@CasePathable
private enum SearchEvent: Sendable {
  case search(String)
  case found(String)
}

/// The planted race: without `ignoresOldResults`, the result that arrives last wins, also when
/// it is the result of an old query.
private func searchMachine(ignoresOldResults: Bool) -> Machine<SearchState, SearchEvent> {
  Machine {
    Reducer<SearchState, SearchEvent> { state, event in
      switch event {
      case let .search(query):
        state.query = query
        state.log.append("search \(query)")
      case let .found(query):
        state.log.append("found \(query)")
        if !ignoresOldResults || query == state.query { state.shown = query }
      }
    }
    OnEventMerged<SearchState, SearchEvent, String>(\.search) { query in .found(query) }
  }
}

private func searchStore(
  ignoresOldResults: Bool,
  effects: TestEffectExecutor = TestEffectExecutor()
) -> TestStore<SearchState, SearchEvent> {
  TestStore(
    initial: SearchState(),
    machine: searchMachine(ignoresOldResults: ignoresOldResults),
    effects: effects
  )
}

/// Searches for each query, then runs the effects. The rule: the last query wins.
private func lastQueryWins(
  _ queries: [String],
  ignoresOldResults: Bool,
  _ run: EffectOrderRun
) throws {
  let store = searchStore(ignoresOldResults: ignoresOldResults, effects: run.effects)
  for query in queries { store.send(.search(query)) }
  store.runCurrent()
  try run.check(store.state.shown == queries.last, "an old result is shown")
}

/// The description of the failure that `search` throws.
private func failure(
  _ search: () throws -> Void,
  sourceLocation: SourceLocation = #_sourceLocation
) -> String {
  do {
    try search()
    Issue.record("The search passed.", sourceLocation: sourceLocation)
    return ""
  } catch let failure as EffectOrderFailure {
    return failure.description
  } catch {
    Issue.record("Another error: \(error)", sourceLocation: sourceLocation)
    return ""
  }
}

private struct FakeError: Error {}

@Suite struct CheckEffectOrdersTests {
  // MARK: - The search

  @Test func theSearchFindsARaceThatTheOrderOfATestStoreDoesNotShow() {
    let store = searchStore(ignoresOldResults: false)
    store.send(.search("a"))
    store.send(.search("ab"))
    store.runCurrent()
    #expect(store.state.shown == "ab")

    let message = failure {
      try checkEffectOrders(.reorderings(upTo: 1)) { run in
        try lastQueryWins(["a", "ab"], ignoresOldResults: false, run)
      }
    }

    #expect(message.contains("an old result is shown"), "\(message)")
    #expect(message.contains("with 1 reordering(s)"), "\(message)")
    #expect(message.contains("send search(\"ab\")"), "\(message)")
    #expect(message.contains("[reordered: job #1 was ready first]"), "\(message)")
  }

  @Test func aCorrectMachinePassesEveryOrderOfItsEffects() throws {
    var arrivals: [[String]] = []

    try checkEffectOrders(.every) { run in
      let store = searchStore(ignoresOldResults: true, effects: run.effects)
      for query in ["a", "b", "c"] { store.send(.search(query)) }
      store.runCurrent()
      arrivals.append(store.state.log.filter { $0.hasPrefix("found") })
      try run.check(store.state.shown == "c", "an old result is shown")
    }

    // A send with ready jobs is a choice too, so some arrival orders occur in several runs.
    #expect(Set(arrivals).count == 6, "\(Set(arrivals))")
    // The first run is the order of an ordinary test store.
    #expect(arrivals.first == ["found a", "found b", "found c"])
  }

  /// Two orders break the rule: one has one reordering, the other one has two. A search that
  /// goes deep first finds the order with two reorderings first.
  @Test func theSearchStopsAtTheFailureWithTheFewestReorderings() {
    let message = failure {
      try checkEffectOrders(.every) { run in
        let store = TestStore(initial: 0, machine: batchMachine(), effects: run.effects)
        store.send(.start)
        store.runCurrent()
        try run.check(store.state != 213 && store.state != 321, "a bad order")
      }
    }

    #expect(message.contains("with 1 reordering(s)"), "\(message)")
  }

  /// Three effects that start together end in the reverse order only after two reorderings.
  @Test func theCoverageBoundsTheNumberOfReorderings() throws {
    func reversed(_ run: EffectOrderRun) throws {
      let store = TestStore(
        initial: 0,
        machine: batchMachine(),
        effects: run.effects
      )
      store.send(.start)
      store.runCurrent()
      try run.check(store.state != 321, "the items arrived in the reverse order")
    }

    try checkEffectOrders(.reorderings(upTo: 1), reversed)
    let message = failure { try checkEffectOrders(.reorderings(upTo: 2), reversed) }
    #expect(message.contains("with 2 reordering(s)"), "\(message)")
  }

  // MARK: - A job that waits

  /// The slow effect needs several jobs before it arrives. To run one of them before the quick
  /// job costs one reordering, and the quick job is the default again at the next choice. So
  /// single steps need one reordering for each of those jobs. To make the quick job wait costs one.
  @Test func oneReorderingLetsASlowEffectPassAQuickOne() {
    let message = failure { try checkEffectOrders(.reorderings(upTo: 1), slowPassesQuick) }

    #expect(message.contains("the slow effect came first"), "\(message)")
    #expect(message.contains("with 1 reordering(s)"), "\(message)")
  }

  @Test func theStepsShowTheJobThatWaited() {
    let message = failure { try checkEffectOrders(.reorderings(upTo: 1), slowPassesQuick) }

    let line = "run effect job #1, ready in step 1 -> events: item(1)"
    #expect(
      message.contains("\(line)  [reordered: held back until nothing else was ready]"),
      "\(message)"
    )
  }

  /// A long trace leaves out steps in its middle, but not the reordered ones. Here a long effect
  /// runs before and after the two that race.
  @Test func aLongTraceKeepsAReorderedStepInItsMiddle() {
    let message = failure {
      try checkEffectOrders(.reorderings(upTo: 1)) { run in
        let store = TestStore(
          initial: 0,
          machine: Machine<Int, BatchEvent> {
            Reducer<Int, BatchEvent> { state, event in
              if case let .item(item) = event { state = state * 10 + item }
            }
            OnEventMerged<Int, BatchEvent, Void>(\.warmUp) {
              for _ in 0..<50 { await Task.yield() }
              return .item(0)
            }
            OnEventMerged<Int, BatchEvent, Void>(\.start) { .item(1) }
            OnEventMerged<Int, BatchEvent, Void>(\.start) { .item(2) }
          },
          effects: run.effects
        )
        for event in [BatchEvent.warmUp, .start, .warmUp] {
          store.send(event)
          store.runCurrent()
        }
        try run.check(store.state != 210, "the second item came first")
      }
    }

    #expect(message.contains("more steps"), "\(message)")
    #expect(message.contains("was ready first]"), "\(message)")
  }

  @Test func noJobWaitsAfterRunCurrent() throws {
    try checkEffectOrders(.reorderings(upTo: 2)) { run in
      let store = TestStore(initial: 0, machine: batchMachine(), effects: run.effects)
      store.send(.start)
      store.runCurrent()
      try run.check(run.effects.pendingJobCount == 0, "a job is left")
      try run.check(store.state > 100, "an item did not arrive")
    }
  }

  /// Three effects of one job each have six orders. Single steps reach all of them, so `every`
  /// makes no job wait: that would only add runs.
  @Test func everyRunsEachOrderOfThreeJobsOnce() throws {
    var arrivals: [Int] = []

    try checkEffectOrders(.every) { run in
      let store = TestStore(initial: 0, machine: batchMachine(), effects: run.effects)
      store.send(.start)
      store.runCurrent()
      arrivals.append(store.state)
    }

    #expect(arrivals.sorted() == [123, 132, 213, 231, 312, 321])
  }

  /// One effect polls for a flag that another effect sets. The order of a test store ends. A run
  /// that makes the second effect wait does not, and its cleanup still ends both tasks.
  @Test func anEffectThatPollsForAnotherEffectDoesNotGoIdle() {
    var probes: [() -> Bool] = []

    let message = failure {
      try checkEffectOrders(.reorderings(upTo: 1)) { run in
        let probe = Probe()
        probes.append { [weak probe] in probe == nil }
        let isSet = LockedCounter()
        let store = TestStore(
          initial: 0,
          machine: Machine<Int, BatchEvent> {
            OnEventMerged<Int, BatchEvent, Void>(\.start) {
              // Without the check of the cancellation, the released task would never end.
              while isSet.value == 0, !Task.isCancelled { await Task.yield() }
              return .item(1)
            }
            OnEventMerged<Int, BatchEvent, Void>(\.start) {
              _ = probe
              _ = isSet.increment()
              return .item(2)
            }
          },
          effects: run.effects
        )
        store.send(.start)
        store.runCurrent()
      }
    }

    #expect(message.contains("did not go idle"), "\(message)")
    #expect(message.contains("did not run: effect job #"), "\(message)")
    #expect(message.contains("held back until nothing else was ready"), "\(message)")
    #expect(probes.allSatisfy { $0() })
  }

  // MARK: - `send` as a choice point

  @Test func aSendCanRunAReadyJobFirst() {
    let message = failure {
      try checkEffectOrders(.reorderings(upTo: 1)) { run in
        let store = searchStore(ignoresOldResults: true, effects: run.effects)
        store.send(.search("a"))
        store.send(.search("b"))
        // The sent event reduces before `send` returns, in every order.
        try run.check(store.state.query == "b", "the sent event did not reduce")
        try run.check(!store.state.log.starts(with: ["search a", "found a"]), "a came first")
      }
    }

    #expect(message.contains("a came first"), "\(message)")
    #expect(message.contains("[reordered: runs before the send of search(\"b\")]"), "\(message)")
  }

  @Test(arguments: [TestEffectExecutor.Order.fifo, .seeded(3)])
  func aSendOutsideASearchRunsNoEffect(order: TestEffectExecutor.Order) {
    let store = searchStore(ignoresOldResults: true, effects: TestEffectExecutor(order: order))

    store.send(.search("a"))
    store.send(.search("b"))

    #expect(store.state.log == ["search a", "search b"])
    #expect(store.effects.pendingJobCount == 2)
  }

  // MARK: - Shared executor and `async` bodies

  /// The effects of the two stores write to one fake, and the rule is about that fake.
  @Test func twoTestStoresCanShareTheExecutorOfARun() {
    let message = failure {
      try checkEffectOrders(.reorderings(upTo: 1)) { run in
        let books = BooksFake(suspends: false)
        let stores = [1, 2].map { number in
          TestStore(
            initial: 0,
            machine: Machine<Int, BatchEvent> {
              OnEventMerged<Int, BatchEvent, Void>(\.start) {
                await books.setCount(number)
                return .item(number)
              }
            },
            effects: run.effects
          )
        }
        for store in stores { store.send(.start) }
        stores[0].runCurrent()
        try run.check(books.value == 2, "the first store wrote last")
      }
    }

    #expect(message.contains("the first store wrote last"), "\(message)")
    #expect(message.contains("send start to store 2"), "\(message)")
  }

  @Test func anAsyncBodyCanAdvanceAClock() async {
    var message = ""
    do {
      try await checkEffectOrders(.reorderings(upTo: 1)) { run in
        let clock = ManualClock()
        let store = TestStore(
          initial: SearchState(),
          machine: Machine<SearchState, SearchEvent> {
            searchMachine(ignoresOldResults: false)
            OnEventMerged<SearchState, SearchEvent, String>(\.search) { query in
              try? await clock.sleep(for: .seconds(1))
              return .found(query + "!")
            }
          },
          effects: run.effects
        )
        store.send(.search("a"))
        store.send(.search("b"))
        store.runCurrent()
        await Task.yield()
        clock.advance(by: .seconds(1))
        store.runCurrent()
        try run.check(store.state.shown == "b!", "an old result is shown")
      }
    } catch {
      message = "\(error)"
    }

    #expect(message.contains("an old result is shown"), "\(message)")
    #expect(!message.contains("not deterministic"), "\(message)")
  }

  /// The body uses state of the main actor. That this compiles is a part of the test.
  @MainActor @Test func aMainActorTestCanUseBothForms() async throws {
    var runs = 0
    try checkEffectOrders(.every) { run in
      MainActor.assertIsolated()
      runs += 1
      try lastQueryWins(["a", "b"], ignoresOldResults: true, run)
    }
    let syncRuns = runs

    try await checkEffectOrders(.every) { run in
      MainActor.assertIsolated()
      await Task.yield()
      runs += 1
      try lastQueryWins(["a", "b"], ignoresOldResults: true, run)
    }

    #expect(syncRuns > 1)
    #expect(runs == 2 * syncRuns)
  }

  // MARK: - Failures that are not a broken rule

  @Test func theSearchSaysWhenItDidNotCheckEveryOrder() throws {
    var runs = 0
    func body(_ run: EffectOrderRun) throws {
      runs += 1
      try lastQueryWins(["a", "b", "c"], ignoresOldResults: true, run)
    }
    try checkEffectOrders(.every, body)
    let all = runs

    // A limit that fits the last run passes.
    try checkEffectOrders(.every, limit: all, body)

    runs = 0
    let message = failure { try checkEffectOrders(.every, limit: all - 1, body) }
    #expect(runs == all - 1)
    #expect(message.contains("did not check every order"), "\(message)")
    #expect(message.contains("limit of \(all - 1) runs"), "\(message)")
  }

  @Test func aBodyWithSharedStateBetweenRunsIsNotDeterministic() {
    var runs = 0

    let message = failure {
      try checkEffectOrders(.every) { run in
        runs += 1
        try lastQueryWins(runs == 1 ? ["a", "b", "c"] : ["c"], ignoresOldResults: true, run)
      }
    }

    #expect(message.contains("The body is not deterministic"), "\(message)")
  }

  @Test func aFailedCheckFailsTheSearchAlsoWhenTheBodyCatchesIt() {
    let message = failure {
      try checkEffectOrders(.reorderings(upTo: 1)) { run in
        let store = searchStore(ignoresOldResults: false, effects: run.effects)
        store.send(.search("a"))
        store.send(.search("b"))
        store.runCurrent()
        try? run.check(store.state.shown == "b", "an old result is shown")
      }
    }

    #expect(message.contains("an old result is shown"), "\(message)")
  }

  @Test func anErrorOfTheBodyStopsTheSearchAndHasTheSteps() {
    var runs = 0

    let message = failure {
      try checkEffectOrders(.every) { run in
        runs += 1
        let store = searchStore(ignoresOldResults: false, effects: run.effects)
        store.send(.search("a"))
        store.send(.search("b"))
        store.runCurrent()
        if store.state.shown != "b" { throw FakeError() }
      }
    }

    #expect(message.contains("The body threw an error: FakeError()"), "\(message)")
    #expect(message.contains("send search(\"a\")"), "\(message)")
    // The search stopped at this run.
    #expect(message.contains("Run \(runs),"), "runs: \(runs), \(message)")
  }

  @Test func theCancellationOfTheTestPassesThrough() async {
    let task = Task {
      try checkEffectOrders(.every) { run in
        try lastQueryWins(["a", "b"], ignoresOldResults: true, run)
        withUnsafeCurrentTask { $0?.cancel() }
        try Task.checkCancellation()
      }
    }

    await #expect(throws: CancellationError.self) { try await task.value }
  }

  @Test func aBodyWithOneOrderOnlyFails() {
    let message = failure {
      try checkEffectOrders(.every) { run in
        try lastQueryWins(["a"], ignoresOldResults: true, run)
      }
    }

    #expect(message.contains("found no competing effects"), "\(message)")
    #expect(message.contains("@Suspending"), "\(message)")
  }

  @Test func aMachineThatDoesNotGoIdleFails() {
    let message = failure {
      try checkEffectOrders(.every) { run in
        let store = TestStore(
          initial: 0,
          machine: Machine<Int, BatchEvent> {
            OnEventMerged<Int, BatchEvent, Void>(\.start) { .start }
          },
          effects: run.effects
        )
        store.send(.start)
        store.runCurrent()
      }
    }

    #expect(message.contains("did not go idle"), "\(message)")
    #expect(message.contains("more steps"), "\(message)")
  }

  // MARK: - Fakes

  /// Each effect reads the shared count and writes it back. A fake that answers at once runs
  /// that as one step, so no order shows the lost write. `suspending` shows it.
  @Test(arguments: [false, true])
  func aFakeThatSuspendsShowsTheRaceBetweenTwoEffects(suspends: Bool) {
    func body(_ run: EffectOrderRun) throws {
      let books = BooksFake(suspends: suspends)
      let store = TestStore(
        initial: 0,
        machine: Machine<Int, BatchEvent> {
          OnEventMerged<Int, BatchEvent, Void>(\.start) {
            let count = await books.count()
            await books.setCount(count + 1)
            return .item(0)
          }
        },
        effects: run.effects
      )
      store.send(.start)
      store.send(.start)
      store.runCurrent()
      try run.check(books.value == 2, "a write is lost")
    }

    if suspends {
      let message = failure { try checkEffectOrders(.every, body) }
      #expect(message.contains("a write is lost"), "\(message)")
    } else {
      #expect(throws: Never.self) { try checkEffectOrders(.every, body) }
    }
  }

  @Test func aSuspendingCallThatThrowsYieldsAsOftenAsOneThatReturns() async {
    func jobs(of call: @escaping @Sendable () async -> Void) async -> Int {
      let executor = TestEffectExecutor()
      let task = Task(executorPreference: executor) { await call() }
      let jobs = executor.runCurrent()
      await task.value
      return jobs
    }

    let plain = await jobs {}
    let returning = await jobs { await suspending {} }
    let throwing = await jobs { try? await suspending { throw FakeError() } }

    #expect(returning > plain, "plain: \(plain), returning: \(returning)")
    #expect(throwing == returning, "returning: \(returning), throwing: \(throwing)")
  }

  @Test func suspendingKeepsATypedError() async {
    func load() async throws(FakeError) -> Int {
      try await suspending { () async throws(FakeError) -> Int in throw FakeError() }
    }

    await #expect(throws: FakeError.self) { try await load() }
  }

  // MARK: - Release

  /// Each run has an effect that sleeps for ever. It ends, and releases what it holds, also when
  /// the search fails.
  @Test(arguments: [false, true])
  func everyRunReleasesItsStoreAndEndsItsCancelledEffects(fails: Bool) {
    let started = LockedCounter()
    let ended = LockedCounter()
    var probes: [() -> Bool] = []

    func body(_ run: EffectOrderRun) throws {
      let probe = Probe()
      probes.append { [weak probe] in probe == nil }
      let clock = ManualClock()
      let store = TestStore(
        initial: 0,
        machine: Machine<Int, BatchEvent> {
          Reducer<Int, BatchEvent> { count, _ in count += 1 }
          OnEventMerged<Int, BatchEvent, Void>(\.start) {
            _ = started.increment()
            try? await clock.sleep(for: .seconds(1))
            _ = ended.increment()
            _ = probe
            return .item(0)
          }
        },
        effects: run.effects
      )
      store.send(.start)
      store.send(.start)
      store.runCurrent()
      try run.check(!fails, "planted failure")
    }

    if fails {
      let message = failure { try checkEffectOrders(.every, body) }
      // The cleanup is not a part of the trace.
      #expect(!message.contains("item(0)"), "\(message)")
    } else {
      #expect(throws: Never.self) { try checkEffectOrders(.every, body) }
    }

    #expect(started.value > 0)
    #expect(ended.value == started.value)
    #expect(probes.allSatisfy { $0() })
  }
}

// MARK: - Fixtures

private final class Probe: Sendable {}

@CasePathable
private enum BatchEvent: Sendable {
  case warmUp
  case start
  case item(Int)
}

/// `.start` begins three effects, one for each item. The state has the items in the order of
/// their arrival.
private func batchMachine() -> Machine<Int, BatchEvent> {
  Machine {
    Reducer<Int, BatchEvent> { state, event in
      if case let .item(item) = event { state = state * 10 + item }
    }
    OnEventMerged<Int, BatchEvent, Void>(\.start) { .item(1) }
    OnEventMerged<Int, BatchEvent, Void>(\.start) { .item(2) }
    OnEventMerged<Int, BatchEvent, Void>(\.start) { .item(3) }
  }
}

private final class BooksFake: Sendable {
  private let count_ = Mutex(0)
  private let suspends: Bool

  init(suspends: Bool) {
    self.suspends = suspends
  }

  var value: Int { count_.withLock { $0 } }

  func count() async -> Int {
    await answer { count_.withLock { $0 } }
  }

  func setCount(_ new: Int) async {
    await answer { count_.withLock { $0 = new } }
  }

  private func answer<T: Sendable>(_ work: @Sendable () -> T) async -> T {
    suspends ? await suspending { work() } : work()
  }
}

/// `.start` begins a quick effect of one job, then a slow effect that suspends five times. The
/// rule: the slow effect does not arrive first.
private func slowPassesQuick(_ run: EffectOrderRun) throws {
  let store = TestStore(
    initial: 0,
    machine: Machine<Int, BatchEvent> {
      Reducer<Int, BatchEvent> { state, event in
        if case let .item(item) = event { state = state * 10 + item }
      }
      OnEventMerged<Int, BatchEvent, Void>(\.start) { .item(1) }
      OnEventMerged<Int, BatchEvent, Void>(\.start) {
        for _ in 0..<5 { await Task.yield() }
        return .item(2)
      }
    },
    effects: run.effects
  )
  store.send(.start)
  store.runCurrent()
  try run.check(store.state != 21, "the slow effect came first")
}
