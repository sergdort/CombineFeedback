import CasePaths
import Synchronization

typealias Job = @Sendable () async -> Void

/// Runs every job of `jobs` as a child task, and cancels them all when `jobs` ends.
///
/// Every task below is a child, so it keeps the executor preference of the root (SE-0417).
private func runChildren(of jobs: AsyncStream<Job>) async {
  await withDiscardingTaskGroup { group in
    for await job in jobs { group.addTask(operation: job) }
    group.cancelAll()
  }
}

/// The root of a store's effects: the one task the library starts. It has one child per lane,
/// and each lane has one child per run. Nothing awaits the task. `cancel()` ends it and every run.
final class EffectRoot: Sendable {
  private let lanes: AsyncStream<Job>.Continuation
  private let task: Task<Void, Never>

  init(executor: (any TaskExecutor)?) {
    let (stream, continuation) = AsyncStream.makeStream(of: Job.self)
    lanes = continuation
    task = Task(executorPreference: executor) { await runChildren(of: stream) }
  }

  func start(_ lane: @escaping Job) {
    lanes.yield(lane)
  }

  func cancel() {
    lanes.finish()
    task.cancel()
  }
}

enum LanePolicy {
  /// A new item cancels the running effect and starts at once. `nil` only cancels.
  case latest
  /// Every item starts its own effect.
  case merged
  /// One effect at a time. Only the newest waiting item runs. `nil` clears the waiting item.
  case conflated
}

/// Runs an effect for the items of one feedback under a policy.
///
/// `receive` runs in the drain. It decides there which run to start and which to drop, so a
/// replaced run loses its events at once and never calls its effect. The lane never waits for a
/// cancelled run to end, so an effect that ignores cancellation does not delay a newer run.
private final class Lane<Item: Sendable, Event: Sendable>: Sendable {
  typealias Effect = @Sendable (Item, _ emit: @Sendable (Event) -> Void) async -> Void

  private let policy: LanePolicy
  private let output: FeedbackOutput<Event>
  private let effect: Effect
  /// The parent of every run's token: closing it drops the events of every run.
  private let token = Token()
  private let jobs: AsyncStream<Job>.Continuation
  private let latest = Mutex<ReplaceableRun?>(nil)
  private let waiting = ConflationSlot<Item>()

  init(_ policy: LanePolicy, output: FeedbackOutput<Event>, effect: @escaping Effect) {
    self.policy = policy
    self.output = output
    self.effect = effect
    // The stream buffers every job, so none is lost before the lane task starts.
    let (stream, continuation) = AsyncStream.makeStream(of: Job.self)
    jobs = continuation
    output.root.start { await runChildren(of: stream) }
  }

  func receive(_ item: Item?) {
    switch policy {
    case .latest:
      let run = item.map { _ in ReplaceableRun(token: Token(parent: token)) }
      latest.withLock { current in
        defer { current = run }
        return current
      }?.cancel()
      guard let item, let run else { return }
      jobs.yield { await run { await self.execute(item, for: run.token) } }
    case .merged:
      guard let item else { return }
      jobs.yield { await self.execute(item, for: Token(parent: self.token)) }
    case .conflated:
      guard waiting.offer(item) else { return }
      jobs.yield {
        while let item = self.waiting.take(), !Task.isCancelled {
          await self.execute(item, for: Token(parent: self.token))
        }
      }
    }
  }

  func cancel() {
    token.close()
    jobs.finish()
  }

  private func execute(_ item: Item, for token: Token) async {
    await withTaskCancellationHandler {
      guard !Task.isCancelled, !token.isClosed else { return }
      await effect(item) { [output] in output.send($0, token) }
    } onCancel: {
      token.close()
    }
  }
}

/// One run of a latest-wins lane. `cancel()` ends this run only: cancelling the group of the lane
/// would not work, because a task added to a cancelled group starts cancelled.
private final class ReplaceableRun: Sendable {
  let token: Token
  private let cancelled: AsyncStream<Never>
  private let continuation: AsyncStream<Never>.Continuation

  init(token: Token) {
    self.token = token
    (cancelled, continuation) = AsyncStream.makeStream(of: Never.self)
  }

  func cancel() {
    token.close()
    continuation.finish()
  }

  /// Runs `work` as a child and cancels it when `cancel()` runs. It returns when `work` ends.
  func callAsFunction(_ work: @escaping Job) async {
    await withTaskGroup(of: Void.self) { group in
      group.addTask(operation: work)
      group.addTask { [cancelled] in for await _ in cancelled {} }
      await group.next()
      group.cancelAll()
    }
  }
}

/// The state of a conflated lane: whether a job runs, and the one item that waits.
private final class ConflationSlot<Item: Sendable>: Sendable {
  private struct State {
    var isRunning = false
    var item: Item?
  }

  private let state = Mutex(State())

  /// Stores `item` as the waiting item. Returns `true` when the caller must start a job.
  func offer(_ item: Item?) -> Bool {
    state.withLock { slot in
      slot.item = item
      guard item != nil, !slot.isRunning else { return false }
      slot.isRunning = true
      return true
    }
  }

  /// Takes the waiting item. Ends the job when none waits.
  func take() -> Item? {
    state.withLock { slot in
      defer { slot.item = nil }
      if slot.item == nil { slot.isRunning = false }
      return slot.item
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

  /// Runs `effect` for the items of each update under `policy`, on the store's effect root.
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

  /// Runs `effect` inline in the drain and sends its event at once. Nothing runs on the effect root.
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
