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

/// Runs an effect for the items of one feedback under a policy.
///
/// The loop calls `receive` and `cancel` inside the drain. `receive` decides there which run to
/// start and which to cancel, so the order of the decisions is the order of the events. A run
/// that is cancelled before its task runs never calls its effect. The lane never waits for a
/// task to end, so an effect that ignores cancellation delays neither a newer run nor the end
/// of the store.
private final class Lane<Item: Sendable, Event: Sendable>: Sendable {
  typealias Effect = @Sendable (Item, _ emit: @Sendable (Event) -> Void) async -> Void

  private struct State {
    /// The runs that the lane can cancel, in the order they started. A run leaves when the lane
    /// cancels it. A run of a merged or conflated lane also leaves when it ends.
    var runs: [Run] = []
    /// The newest item of a conflated lane that waits for the running effect to end.
    var waiting: Item?
  }

  private let policy: LanePolicy
  private let output: FeedbackOutput<Event>
  private let effect: Effect
  /// The parent of every run's token. A run that ended can still have events in the queue.
  /// The lane no longer holds that run, so only this token can drop them when the lane ends.
  private let token = Token()
  private let state = Mutex(State())

  init(_ policy: LanePolicy, output: FeedbackOutput<Event>, effect: @escaping Effect) {
    self.policy = policy
    self.output = output
    self.effect = effect
  }

  func receive(_ item: Item?) {
    switch policy {
    case .latest:
      cancelRuns()
      if let item { start(item) }
    case .merged:
      if let item { start(item) }
    case .conflated:
      // An idle lane stays idle until `start`, because only a running task removes a run.
      let isIdle = state.withLock { state in
        if state.runs.isEmpty { return true }
        state.waiting = item
        return false
      }
      if isIdle, let item { start(item) }
    }
  }

  func cancel() {
    token.close()
    cancelRuns()
  }

  private func cancelRuns() {
    // A cancelled lane drops its waiting item, so a run that ignores cancellation does not
    // keep it until the run ends.
    let runs = state.withLock { state in
      defer {
        state.runs = []
        state.waiting = nil
      }
      return state.runs
    }
    for run in runs { run.cancel() }
  }

  /// The lane holds the run before the task exists, so a task that ends at once still finds its
  /// run to remove.
  private func start(_ item: Item) {
    let run = Run(token: Token(parent: token))
    state.withLock { $0.runs.append(run) }
    run.start(on: output.executor) { [self] in
      var next: Item? = item
      while let item = next {
        // A closed token means the run was cancelled, maybe before this task ran.
        if !run.token.isClosed {
          await effect(item) { [output] in output.send($0, run.token) }
        }
        next = finish(run)
      }
    }
  }

  /// Returns the waiting item for `run` to execute next. When none waits, the run leaves the
  /// lane. Both happen under one lock, so `receive` sees either a running lane and stores its
  /// item, or an idle lane and starts a run: no item is lost between the two.
  ///
  /// A latest lane keeps its ended run. The events of that run can still wait in the queue, and
  /// the next item must close its token to drop them.
  private func finish(_ run: Run) -> Item? {
    state.withLock { state in
      if let item = state.waiting.take() { return item }
      if policy != .latest { state.runs.removeAll { $0 === run } }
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
    Feedback { output in
      let lane = Lane(policy, output: output, effect: effect)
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
