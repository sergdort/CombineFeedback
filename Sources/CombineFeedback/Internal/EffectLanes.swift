import CasePaths
import Synchronization

enum LanePolicy {
  /// A new item cancels the running effect and starts at once. `nil` only cancels.
  case latest
  /// Every item starts its own effect.
  case merged
  /// One effect at a time. Only the newest waiting item runs. `nil` clears the waiting item.
  case conflated
}

/// One task of a lane, with the token of the events it sends.
///
/// The lane keeps the run to cancel it. `cancel()` closes the token first, so the loop drops the
/// events of the run from that moment, and then cancels the task before it returns.
private final class Run: Sendable {
  let token: Token
  private enum Handle {
    /// `start` did not store the task yet.
    case pending
    case running(Task<Void, Never>)
    /// The task ended. A run that ended holds no task, so a lane can keep the run.
    case ended
  }

  private let handle = Mutex(Handle.pending)

  init(token: Token) {
    self.token = token
  }

  /// The task is unstructured, so the run can be cancelled alone and nothing waits for it. It
  /// runs on `executor`, and so does every child task that `work` starts (SE-0417).
  ///
  /// The task is made outside the lock: an executor can run it inside `enqueue`, and the task
  /// takes the lock when it ends. A task that ends before `start` stores it leaves `.ended`, so
  /// `start` stores no stale handle.
  func start(on executor: (any TaskExecutor)?, _ work: @escaping @Sendable () async -> Void) {
    let task = Task(executorPreference: executor) {
      await work()
      self.handle.withLock { $0 = .ended }
    }
    handle.withLock { handle in
      if case .pending = handle { handle = .running(task) }
    }
    // Defensive: `start` and `cancel()` both run inside the drain today, so no cancel can fall
    // between making the task and storing it. If one ever does, it closed the token first.
    if token.isClosed { task.cancel() }
  }

  /// The task is cancelled outside the lock, because `cancel()` runs the cancellation handlers
  /// of the effect before it returns.
  func cancel() {
    token.close()
    let task = handle.withLock { handle -> Task<Void, Never>? in
      if case let .running(task) = handle { return task }
      return nil
    }
    task?.cancel()
  }
}

/// What the three lanes share: the effect, the output, and the parent of the tokens of the runs.
///
/// A lane holds its runs, and cancels them, in its own way. The core only makes the runs and
/// runs the effect inside one.
private struct LaneCore<Item: Sendable, Event: Sendable>: Sendable {
  typealias Effect = @Sendable (Item, _ emit: @Sendable (Event) -> Void) async -> Void

  let output: FeedbackOutput<Event>
  let effect: Effect
  /// The parent of every run's token. A run that ended can still have events in the queue.
  /// The lane no longer holds that run, so only this token can drop them when the lane ends.
  let token = Token()

  func makeRun() -> Run {
    Run(token: Token(parent: token))
  }

  /// A lane holds the run before it calls this, so a task that ends at once still finds its run
  /// to remove.
  func start(_ run: Run, _ work: @escaping @Sendable () async -> Void) {
    run.start(on: output.executor, work)
  }

  /// A closed token means the run was cancelled, maybe before its task ran.
  func perform(_ item: Item, in run: Run) async {
    if !run.token.isClosed {
      await effect(item) { [output] in output.send($0, run.token) }
    }
  }

  /// A lane calls this first in its `cancel()`: events of runs that already ended are dropped
  /// from here on.
  func close() {
    token.close()
  }
}

/// Runs an effect for the items of one feedback.
///
/// The loop calls `receive` and `cancel` inside the drain. `receive` decides there which run to
/// start and which to cancel, so the order of the decisions is the order of the events. A run
/// that is cancelled before its task runs never calls its effect. A lane never waits for a
/// task to end, so an effect that ignores cancellation delays neither a newer run nor the end
/// of the store.
private protocol EffectLane<Item>: Sendable {
  associatedtype Item: Sendable
  func receive(_ item: Item?)
  func cancel()
}

/// A new item cancels the run and starts a new one. `nil` only cancels.
///
/// The lane keeps its ended run. The events of that run can still wait in the queue, and the
/// next item must close its token to drop them.
private final class LatestLane<Item: Sendable, Event: Sendable>: EffectLane {
  private let core: LaneCore<Item, Event>
  private let current = Mutex<Run?>(nil)

  init(output: FeedbackOutput<Event>, effect: @escaping LaneCore<Item, Event>.Effect) {
    core = LaneCore(output: output, effect: effect)
  }

  func receive(_ item: Item?) {
    current.withLock { $0.take() }?.cancel()
    guard let item else { return }
    let run = core.makeRun()
    current.withLock { $0 = run }
    core.start(run) { [core] in await core.perform(item, in: run) }
  }

  func cancel() {
    core.close()
    current.withLock { $0.take() }?.cancel()
  }
}

/// Every item starts its own run. A run leaves the lane when it ends. `nil` does nothing.
private final class MergedLane<Item: Sendable, Event: Sendable>: EffectLane {
  private let core: LaneCore<Item, Event>
  /// The runs in the order they started.
  private let runs = Mutex<[Run]>([])

  init(output: FeedbackOutput<Event>, effect: @escaping LaneCore<Item, Event>.Effect) {
    core = LaneCore(output: output, effect: effect)
  }

  func receive(_ item: Item?) {
    guard let item else { return }
    let run = core.makeRun()
    runs.withLock { $0.append(run) }
    core.start(run) { [self] in
      await core.perform(item, in: run)
      runs.withLock { $0.removeAll { $0 === run } }
    }
  }

  func cancel() {
    core.close()
    let runs = runs.withLock { runs in
      defer { runs = [] }
      return runs
    }
    for run in runs { run.cancel() }
  }
}

/// One run at a time. An item that arrives while a run goes waits, and the newest waiting item
/// runs next. While a run goes, `nil` clears the waiting item. An idle lane ignores `nil`.
private final class ConflatedLane<Item: Sendable, Event: Sendable>: EffectLane {
  private struct State {
    var running: Run?
    /// The newest item that waits for the running effect to end.
    var waiting: Item?
  }

  private let core: LaneCore<Item, Event>
  private let state = Mutex(State())

  init(output: FeedbackOutput<Event>, effect: @escaping LaneCore<Item, Event>.Effect) {
    core = LaneCore(output: output, effect: effect)
  }

  func receive(_ item: Item?) {
    // An idle lane stays idle until it holds the run, because only the run leaves the lane.
    let run = state.withLock { state -> Run? in
      if state.running != nil {
        state.waiting = item
        return nil
      }
      guard item != nil else { return nil }
      let run = core.makeRun()
      state.running = run
      return run
    }
    if let run, let item { start(run, item) }
  }

  func cancel() {
    core.close()
    // A cancelled lane drops its waiting item, so a run that ignores cancellation does not
    // keep it until the run ends.
    let run = state.withLock { state in
      defer { state.waiting = nil }
      return state.running.take()
    }
    run?.cancel()
  }

  private func start(_ run: Run, _ first: Item) {
    core.start(run) { [self] in
      var next: Item? = first
      while let item = next {
        await core.perform(item, in: run)
        next = finish(run)
      }
    }
  }

  /// Returns the waiting item for `run` to execute next. When none waits, the run leaves the
  /// lane. Both happen under one lock, so `receive` sees either a running lane and stores its
  /// item, or an idle lane and starts a run: no item is lost between the two. A run that the lane
  /// cancelled is no longer `running`, and leaves nothing to clear.
  private func finish(_ run: Run) -> Item? {
    state.withLock { state in
      if let item = state.waiting.take() { return item }
      if state.running === run { state.running = nil }
      return nil
    }
  }
}

// MARK: - Building feedbacks from lanes

/// Adapters from the effect forms to the `(Item, emit)` run that a lane executes.
enum EffectRun {
  static func async<Item, Event>(
    _ effect: @escaping @Sendable (Item) async -> Event
  ) -> @Sendable (Item, @Sendable (Event) -> Void) async -> Void {
    { item, emit in emit(await effect(item)) }
  }

  /// `effect` builds the sequence inside the run, so a run cancelled before it starts builds none.
  /// After a cancel the loop keeps calling `next()` and drops the values: a cancelled `next()` is
  /// how a sequence such as `AsyncStream` learns that its observer is gone.
  static func sequence<Item, S: AsyncSequence & Sendable>(
    _ effect: @escaping @Sendable (Item) -> S
  ) -> @Sendable (Item, @Sendable (S.Element) -> Void) async -> Void where S.Failure == Never {
    { item, emit in await forward(effect(item), to: emit) }
  }

  /// A function, not a loop in the closure above: a `@Sendable` closure cannot capture the type
  /// of the iterator, which need not be `Sendable`.
  private static func forward<S: AsyncSequence>(
    _ sequence: S,
    to emit: (S.Element) -> Void
  ) async where S.Failure == Never {
    for await event in sequence { emit(event) }
  }
}

/// Makes the function that takes the item of a lane from each update. It returns `nil` when the
/// update has no item, and `.some(nil)` when an optional projection went to `nil`. Each start of
/// a feedback makes its own function, so a feedback that starts again sees its first value as new.
typealias LaneItems<State, Event, Item> = @Sendable () -> @Sendable (State, Event?) -> Item??

extension Feedback {
  static func changes<Value: Equatable & Sendable>(
    of projection: @escaping @Sendable (State) -> Value
  ) -> LaneItems<State, Event, Value> {
    {
      let next = distinct(projection)
      return { state, _ in next(state).map(Optional.some) }
    }
  }

  static func changes<Value: Equatable & Sendable>(
    ofOptional projection: @escaping @Sendable (State) -> Value?
  ) -> LaneItems<State, Event, Value> {
    {
      let next = distinct(projection)
      return { state, _ in next(state) }
    }
  }

  static func events<Payload: Sendable>(
    on casePath: CaseKeyPath<Event, Payload>
  ) -> LaneItems<State, Event, Payload> where Event: CasePathable {
    let casePath = AnyCasePath(casePath)
    return { { _, event in event.flatMap(casePath.extract).map(Optional.some) } }
  }

  /// The payload of each matching event that `isAccepted` approves. `isAccepted` gets the state
  /// after the reduction of that event.
  static func events<Payload: Sendable>(
    on casePath: CaseKeyPath<Event, Payload>,
    where isAccepted: @escaping @Sendable (State, Payload) -> Bool
  ) -> LaneItems<State, Event, Payload> where Event: CasePathable {
    let casePath = AnyCasePath(casePath)
    return {
      { state, event in
        guard let payload = event.flatMap(casePath.extract), isAccepted(state, payload) else { return nil }
        return .some(payload)
      }
    }
  }

  /// Runs `effect` for the items of each update under `policy`, on the store's effect executor.
  static func lane<Item: Sendable>(
    _ policy: LanePolicy,
    items: @escaping LaneItems<State, Event, Item>,
    effect: @escaping @Sendable (Item, @Sendable (Event) -> Void) async -> Void
  ) -> Feedback {
    switch policy {
    case .latest:
      running(items) { LatestLane(output: $0, effect: effect) }
    case .merged:
      running(items) { MergedLane(output: $0, effect: effect) }
    case .conflated:
      running(items) { ConflatedLane(output: $0, effect: effect) }
    }
  }

  /// Makes a lane for each start of the feedback and gives it the items of each update.
  private static func running<Item: Sendable, Lane: EffectLane<Item>>(
    _ items: @escaping LaneItems<State, Event, Item>,
    makeLane: @escaping @Sendable (FeedbackOutput<Event>) -> Lane
  ) -> Feedback {
    Feedback { output in
      let lane = makeLane(output)
      let next = items()
      return RunningFeedback(
        receive: { state, event in
          if let item = next(state, event) { lane.receive(item) }
        },
        cancel: lane.cancel
      )
    }
  }

  /// Runs `effect` inline in the drain and sends its event at once. It starts no task.
  static func inline<Item: Sendable>(
    items: @escaping LaneItems<State, Event, Item>,
    effect: @escaping @Sendable (Item) -> Event
  ) -> Feedback {
    Feedback { output in
      let token = Token()
      let next = items()
      return RunningFeedback(
        receive: { state, event in
          if case let item?? = next(state, event) { output.send(effect(item), token) }
        },
        cancel: token.close
      )
    }
  }
}

/// Makes a function that returns the value of `projection` when it differs from the previous one.
private func distinct<State, Value: Equatable & Sendable>(
  _ projection: @escaping @Sendable (State) -> Value
) -> @Sendable (State) -> Value? {
  let previous = Protected<Value?>(nil)
  return { state in
    let value = projection(state)
    return previous.withLock { previous in
      if let previous, previous == value { return nil }
      previous = value
      return value
    }
  }
}
