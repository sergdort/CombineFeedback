import CasePaths
import Synchronization

/// What an update does to the input of a lane that follows a projection of the state.
enum Change<Value: Sendable>: Sendable {
  /// The projection has a new value.
  case value(Value)
  /// An optional projection went to `nil`.
  case cleared

  /// The new value, or `nil` for `cleared`.
  var optional: Value? {
    if case let .value(value) = self { return value }
    return nil
  }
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
private struct LaneCore<Input: Sendable, Event: Sendable>: Sendable {
  typealias Effect = @Sendable (Input, _ emit: @escaping @Sendable (Event) -> Void) async -> Void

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
  func perform(_ input: Input, in run: Run) async {
    if !run.token.isClosed {
      // An effect can keep `emit` for as long as it wants, so `emit` holds only what it needs: not
      // the executor, and not the run.
      await effect(input) { [send = output.send, token = run.token] in send($0, token) }
    }
  }

  /// A lane calls this first in its `cancel()`: events of runs that already ended are dropped
  /// from here on.
  func close() {
    token.close()
  }
}

/// Runs an effect for the inputs of one feedback.
///
/// The loop calls `receive` and `cancel` inside the drain. `receive` decides there which run to
/// start and which to cancel, so the order of the decisions is the order of the events. A run
/// that is cancelled before its task runs never calls its effect. A lane never waits for a
/// task to end, so an effect that ignores cancellation delays neither a newer run nor the end
/// of the store.
private protocol EffectLane<Update>: Sendable {
  /// What the lane takes from one update: a ``Change`` for a lane that follows a projection, or
  /// the input itself for a lane that every input starts a run in.
  associatedtype Update: Sendable
  func receive(_ update: Update)
  func cancel()
}

/// A new value cancels the run and starts a new one. `cleared` only cancels.
///
/// The lane keeps its ended run. The events of that run can still wait in the queue, and the
/// next input must close its token to drop them.
private final class LatestLane<Input: Sendable, Event: Sendable>: EffectLane {
  private let core: LaneCore<Input, Event>
  private let current = Mutex<Run?>(nil)

  init(output: FeedbackOutput<Event>, effect: @escaping LaneCore<Input, Event>.Effect) {
    core = LaneCore(output: output, effect: effect)
  }

  func receive(_ change: Change<Input>) {
    current.withLock { $0.take() }?.cancel()
    guard case let .value(input) = change else { return }
    let run = core.makeRun()
    current.withLock { $0 = run }
    core.start(run) { [core] in await core.perform(input, in: run) }
  }

  func cancel() {
    core.close()
    current.withLock { $0.take() }?.cancel()
  }
}

/// Every input starts its own run. A run leaves the lane when it ends.
private final class MergedLane<Input: Sendable, Event: Sendable>: EffectLane {
  private let core: LaneCore<Input, Event>
  /// The runs in the order they started.
  private let runs = Mutex<[Run]>([])

  init(output: FeedbackOutput<Event>, effect: @escaping LaneCore<Input, Event>.Effect) {
    core = LaneCore(output: output, effect: effect)
  }

  func receive(_ input: Input) {
    let run = core.makeRun()
    runs.withLock { $0.append(run) }
    core.start(run) { [self] in
      await core.perform(input, in: run)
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

/// One run at a time. An input that arrives while a run goes waits, and the newest waiting input
/// runs next. While a run goes, `cleared` clears the waiting input. An idle lane ignores `cleared`.
///
/// The lane reads the waiting input after the loop reduced the events of the run that ended. When
/// the effect returns, its task queues "the run finished" in the queue of the loop, behind those
/// events. The loop handles it inside the drain, so the waiting input is the one that the state
/// after those events gives. The task takes no lock for it and waits for nothing. An event that
/// another feedback sends in reaction to those events comes after "finished", so it is not covered.
private final class ConflatedLane<Input: Sendable, Event: Sendable>: EffectLane {
  private enum State {
    case idle
    /// `waiting` is the newest input that waits for the running effect to end.
    case running(Run, waiting: Input?)
  }

  private let core: LaneCore<Input, Event>
  private let state = Mutex(State.idle)

  init(output: FeedbackOutput<Event>, effect: @escaping LaneCore<Input, Event>.Effect) {
    core = LaneCore(output: output, effect: effect)
  }

  func receive(_ change: Change<Input>) {
    // An idle lane stays idle until it holds the run, because only the run leaves the lane.
    let started = state.withLock { state -> (run: Run, input: Input)? in
      switch state {
      case let .running(run, _):
        state = .running(run, waiting: change.optional)
        return nil
      case .idle:
        guard case let .value(input) = change else { return nil }
        let run = core.makeRun()
        state = .running(run, waiting: nil)
        return (run, input)
      }
    }
    if let started { start(started.run, started.input) }
  }

  func cancel() {
    core.close()
    // A cancelled lane drops its waiting input, so a run that ignores cancellation does not
    // keep it until the run ends.
    let run = state.withLock { state -> Run? in
      defer { state = .idle }
      if case let .running(run, _) = state { return run }
      return nil
    }
    run?.cancel()
  }

  /// A run executes one input. When the effect returns, the task queues `finish(_:)` behind the
  /// events that the effect sent, and ends.
  private func start(_ run: Run, _ input: Input) {
    core.start(run) { [self] in
      await core.perform(input, in: run)
      core.output.afterQueued { [self] in finish(run) }
    }
  }

  /// Runs inside the drain, after the loop reduced the events of `run`. It starts the waiting
  /// input in a new run. When none waits, the lane goes idle. Both happen under one lock, so
  /// `receive` sees either a running lane and stores its input, or an idle lane and starts a
  /// run: no input is lost between the two. A run that the lane cancelled is no longer the
  /// running one: it starts nothing and leaves nothing to clear.
  private func finish(_ run: Run) {
    let next = state.withLock { state -> (run: Run, input: Input)? in
      guard case let .running(current, waiting) = state, current === run else { return nil }
      guard let waiting else {
        state = .idle
        return nil
      }
      let next = core.makeRun()
      state = .running(next, waiting: nil)
      return (next, waiting)
    }
    if let next { start(next.run, next.input) }
  }
}

// MARK: - Building feedbacks from lanes

/// Adapters from the effect forms to the `(Input, emit)` run that a lane executes.
enum EffectRun {
  static func async<Input, Event>(
    _ effect: @escaping @Sendable (Input) async -> Event
  ) -> @Sendable (Input, @Sendable (Event) -> Void) async -> Void {
    { input, emit in emit(await effect(input)) }
  }

  /// `effect` builds the sequence inside the run, so a run cancelled before it starts builds none.
  /// After a cancel the loop keeps calling `next()` and drops the values: a cancelled `next()` is
  /// how a sequence such as `AsyncStream` learns that its observer is gone.
  static func sequence<Input, S: AsyncSequence & Sendable>(
    _ effect: @escaping @Sendable (Input) -> S
  ) -> @Sendable (Input, @Sendable (S.Element) -> Void) async -> Void where S.Failure == Never {
    { input, emit in await forward(effect(input), to: emit) }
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

/// Makes the function that takes the input of a feedback from each update. It returns `nil` when the
/// update gives nothing. Each start of a feedback makes its own function, so a feedback that starts
/// again sees its first value as new.
typealias InputSource<State, Event, Input> = @Sendable () -> @Sendable (State, Event?) -> Input?

/// An `InputSource` of a projection of the state. It returns `nil` when the projection is the same
/// as before, and `cleared` when an optional projection went to `nil`.
typealias ChangeSource<State, Event, Value: Sendable> = InputSource<State, Event, Change<Value>>

extension Feedback {
  static func changes<Value: Equatable & Sendable>(
    of projection: @escaping @Sendable (State) -> Value
  ) -> ChangeSource<State, Event, Value> {
    {
      let next = distinct(projection)
      return { state, _ in next(state).map(Change.value) }
    }
  }

  static func changes<Value: Equatable & Sendable>(
    ofOptional projection: @escaping @Sendable (State) -> Value?
  ) -> ChangeSource<State, Event, Value> {
    {
      let next = distinct(projection)
      return { state, _ in next(state).map { $0.map(Change.value) ?? .cleared } }
    }
  }

  /// The payload of each matching event. It returns `nil` for the start state and for other events.
  static func events<Payload: Sendable>(
    on casePath: CaseKeyPath<Event, Payload>
  ) -> InputSource<State, Event, Payload> where Event: CasePathable {
    let casePath = AnyCasePath(casePath)
    return { { _, event in event.flatMap(casePath.extract) } }
  }

  /// The payload of each matching event that `isAccepted` approves. `isAccepted` gets the state
  /// after the reduction of that event.
  static func events<Payload: Sendable>(
    on casePath: CaseKeyPath<Event, Payload>,
    where isAccepted: @escaping @Sendable (State, Payload) -> Bool
  ) -> InputSource<State, Event, Payload> where Event: CasePathable {
    let casePath = AnyCasePath(casePath)
    return {
      { state, event in
        guard let payload = event.flatMap(casePath.extract), isAccepted(state, payload) else { return nil }
        return payload
      }
    }
  }

  /// The payload of each matching event, with the state after the reduction of that event.
  static func eventsWithState<Payload: Sendable>(
    on casePath: CaseKeyPath<Event, Payload>
  ) -> InputSource<State, Event, (state: State, payload: Payload)> where Event: CasePathable {
    let casePath = AnyCasePath(casePath)
    return { { state, event in event.flatMap(casePath.extract).map { (state, $0) } } }
  }

  /// A new value cancels the running effect and starts at once. `cleared` only cancels.
  static func latest<Value: Sendable>(
    changes: @escaping ChangeSource<State, Event, Value>,
    effect: @escaping @Sendable (Value, @Sendable (Event) -> Void) async -> Void
  ) -> Feedback {
    running(changes) { LatestLane(output: $0, effect: effect) }
  }

  /// Each event cancels the running effect and starts at once.
  static func latest<Payload: Sendable>(
    events: @escaping InputSource<State, Event, Payload>,
    effect: @escaping @Sendable (Payload, @Sendable (Event) -> Void) async -> Void
  ) -> Feedback {
    latest(changes: asChanges(events), effect: effect)
  }

  /// One effect at a time. Only the newest waiting value runs. `cleared` clears the waiting value.
  static func conflated<Value: Sendable>(
    changes: @escaping ChangeSource<State, Event, Value>,
    effect: @escaping @Sendable (Value, @Sendable (Event) -> Void) async -> Void
  ) -> Feedback {
    running(changes) { ConflatedLane(output: $0, effect: effect) }
  }

  /// Every event starts its own effect.
  static func merged<Input: Sendable>(
    events: @escaping InputSource<State, Event, Input>,
    effect: @escaping @Sendable (Input, @escaping @Sendable (Event) -> Void) async -> Void
  ) -> Feedback {
    running(events) { MergedLane(output: $0, effect: effect) }
  }

  /// Makes a lane for each start of the feedback and gives it what each update gives.
  private static func running<Update: Sendable, Lane: EffectLane<Update>>(
    _ source: @escaping InputSource<State, Event, Update>,
    makeLane: @escaping @Sendable (FeedbackOutput<Event>) -> Lane
  ) -> Feedback {
    Feedback { output in
      let lane = makeLane(output)
      let next = source()
      return RunningFeedback(
        receive: { state, event in
          if let update = next(state, event) { lane.receive(update) }
        },
        cancel: lane.cancel
      )
    }
  }

  private static func asChanges<Payload: Sendable>(
    _ events: @escaping InputSource<State, Event, Payload>
  ) -> ChangeSource<State, Event, Payload> {
    {
      let next = events()
      return { state, event in next(state, event).map(Change.value) }
    }
  }

  /// Runs `effect` inline in the drain and sends its event at once. It starts no task.
  static func inline<Input: Sendable>(
    inputs: @escaping InputSource<State, Event, Input>,
    effect: @escaping @Sendable (Input) -> Event
  ) -> Feedback {
    Feedback { output in
      let token = Token()
      let next = inputs()
      return RunningFeedback(
        receive: { state, event in
          if let input = next(state, event) { output.send(effect(input), token) }
        },
        cancel: token.close
      )
    }
  }

  /// The same as `inline(inputs:)` for a projection. `cleared` runs no effect.
  static func inline<Value: Sendable>(
    changes: @escaping ChangeSource<State, Event, Value>,
    effect: @escaping @Sendable (Value) -> Event
  ) -> Feedback {
    inline(
      inputs: {
        let next = changes()
        return { state, event in next(state, event)?.optional }
      },
      effect: effect
    )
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
