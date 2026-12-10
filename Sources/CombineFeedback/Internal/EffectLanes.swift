import CasePaths
import Combine
import Foundation
import Synchronization

/// Wraps a value that the library hands to another task, when the caller promises it is safe.
/// Effect closures and states are not `Sendable`; the loop already runs them on any thread.
struct Unchecked<Value>: @unchecked Sendable {
  let value: Value
  init(_ value: Value) { self.value = value }
}

/// The root of a store's async effects: one task that owns a discarding task group, with one
/// child per lane. Nothing awaits the task. `cancel()` ends it, and every run with it.
///
/// Every task below the root is a child, so it keeps the executor preference (SE-0417).
final class EffectRoot: Sendable {
  typealias Lane = @Sendable () async -> Void

  private let lanes: AsyncStream<Lane>.Continuation
  private let task: Task<Void, Never>

  init(executor: (any TaskExecutor)?) {
    let (stream, continuation) = AsyncStream.makeStream(of: Lane.self)
    lanes = continuation
    task = Task(executorPreference: executor) {
      await withDiscardingTaskGroup { group in
        for await lane in stream { group.addTask(operation: lane) }
      }
    }
  }

  func start(_ lane: @escaping Lane) {
    lanes.yield(lane)
  }

  func cancel() {
    lanes.finish()
    task.cancel()
  }
}

/// A event sink for one run. It drops what a cancelled run still sends.
struct Emit<Event> {
  fileprivate let consumer: FeedbackEventConsumer<Event>
  fileprivate let token: Token

  func callAsFunction(_ event: Event) {
    guard !Task.isCancelled else { return }
    consumer.process(event, for: token)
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

extension FeedbackOutput {
  /// Runs `effect` for the items of a lane under `policy`, on the store's effect root.
  ///
  /// A run replaced before it starts never calls `effect`. The lane never waits for a cancelled
  /// run to end, so an effect that ignores cancellation does not delay a newer run.
  func startLane<Item>(
    _ policy: LanePolicy,
    items: AsyncStream<Unchecked<Item?>>,
    effect: @escaping (Item, Emit<Event>) async -> Void
  ) {
    let consumer = Unchecked(consumer)
    let effect = Unchecked(effect)

    @Sendable func execute(_ item: Item) async {
      let token = Token()
      await withTaskCancellationHandler {
        guard !Task.isCancelled else { return }
        await effect.value(item, Emit(consumer: consumer.value, token: token))
      } onCancel: {
        consumer.value.dequeueAllEvents(for: token)
      }
    }
    let execute = Unchecked(execute)

    root.start {
      await withDiscardingTaskGroup { group in
        switch policy {
        case .latest:
          var current: RunSignal?
          for await next in items {
            current?.cancel()
            current = nil
            guard let item = next.value.map(Unchecked.init) else { continue }
            let signal = RunSignal()
            current = signal
            group.addTask { await signal.run { await execute.value(item.value) } }
          }
        case .merged:
          for await next in items {
            guard let item = next.value.map(Unchecked.init) else { continue }
            group.addTask { await execute.value(item.value) }
          }
        case .conflated:
          let slot = ConflationSlot<Item>()
          for await next in items {
            guard slot.offer(next.value.map(Unchecked.init)) else { continue }
            group.addTask {
              while let item = slot.take(), !Task.isCancelled {
                await execute.value(item.value)
              }
            }
          }
        }
        group.cancelAll()
      }
    }
  }
}

/// Cancels one run, not the whole group: a task added to a cancelled group starts cancelled.
private final class RunSignal: Sendable {
  private let isCancelled = Mutex(false)
  private let stream: AsyncStream<Void>
  private let continuation: AsyncStream<Void>.Continuation

  init() {
    (stream, continuation) = AsyncStream.makeStream(of: Void.self)
  }

  func cancel() {
    isCancelled.withLock { $0 = true }
    continuation.finish()
  }

  /// Runs `work` as a child, and cancels it when `cancel()` runs. Returns when `work` ends.
  func run(_ work: @escaping @Sendable () async -> Void) async {
    await withTaskGroup(of: Void.self) { group in
      group.addTask { [self] in
        guard !isCancelled.withLock({ $0 }) else { return }
        await work()
      }
      group.addTask { [stream] in for await _ in stream {} }
      await group.next()
      group.cancelAll()
    }
  }
}

/// The state of a conflated lane: whether a job runs, and the one value that waits.
private final class ConflationSlot<Item>: @unchecked Sendable {
  private struct State {
    var isRunning = false
    var item: Unchecked<Item>?
  }

  private let state = Mutex(State())

  /// Stores `item` as the waiting item. Returns `true` when the caller must start a job.
  func offer(_ item: Unchecked<Item>?) -> Bool {
    state.withLock { slot in
      slot.item = item
      guard item != nil, !slot.isRunning else { return false }
      slot.isRunning = true
      return true
    }
  }

  /// Takes the waiting item. Ends the job when none waits.
  func take() -> Unchecked<Item>? {
    state.withLock { slot in
      let item = slot.item
      slot.item = nil
      if item == nil { slot.isRunning = false }
      return item
    }
  }
}

// MARK: - Building feedbacks from lanes

/// Adapters from the effect forms to the `(Item, Emit)` run that a lane executes.
enum EffectRun {
  static func async<Item, Event>(_ effect: @escaping (Item) async -> Event) -> (Item, Emit<Event>) async -> Void {
    { item, emit in emit(await effect(item)) }
  }

  /// `effect` builds the sequence inside the run, so a run cancelled before it starts builds none.
  /// After a cancel the loop keeps calling `next()` and drops the values: a cancelled `next()` is
  /// how a sequence such as `AsyncStream` learns that its observer is gone.
  static func sequence<Item, S: AsyncSequence>(
    _ effect: @escaping (Item) -> S
  ) -> (Item, Emit<S.Element>) async -> Void where S.Failure == Never {
    { item, emit in for await event in effect(item) { emit(event) } }
  }
}

extension Feedback {
  /// A lane over the values of `items`. A `nil` item is an optional projection that went to `nil`.
  static func lane<Item>(
    _ policy: LanePolicy,
    items: @escaping (FeedbackInput<State, Event>) -> AnyPublisher<Item?, Never>,
    effect: @escaping (Item, Emit<Event>) async -> Void
  ) -> Feedback {
    Feedback { input, output in
      // The stream buffers every update, so none is lost before the lane task starts.
      let (stream, continuation) = AsyncStream.makeStream(of: Unchecked<Item?>.self)
      output.startLane(policy, items: stream, effect: effect)
      let subscription = items(input).sink { continuation.yield(Unchecked($0)) }
      return AnyCancellable {
        subscription.cancel()
        continuation.finish()
      }
    }
  }

  static func lane<Value: Equatable>(
    _ policy: LanePolicy,
    of projection: @escaping (State) -> Value,
    effect: @escaping (Value, Emit<Event>) async -> Void
  ) -> Feedback {
    lane(policy, items: { $0.changes(of: projection).map(Optional.some).eraseToAnyPublisher() }, effect: effect)
  }

  static func lane<Value: Equatable>(
    _ policy: LanePolicy,
    ofOptional projection: @escaping (State) -> Value?,
    effect: @escaping (Value, Emit<Event>) async -> Void
  ) -> Feedback {
    lane(policy, items: { $0.changes(of: projection) }, effect: effect)
  }

  static func lane<Payload>(
    _ policy: LanePolicy,
    on casePath: CaseKeyPath<Event, Payload>,
    effect: @escaping (Payload, Emit<Event>) async -> Void
  ) -> Feedback where Event: CasePathable {
    lane(
      policy,
      items: { $0.events.compactMap { $0[case: casePath] }.map(Optional.some).eraseToAnyPublisher() },
      effect: effect
    )
  }

  /// Runs `effect` inline in the drain and sends its event at once. Nothing runs on the effect root.
  static func inline<Item>(
    items: @escaping (FeedbackInput<State, Event>) -> AnyPublisher<Item?, Never>,
    effect: @escaping (Item) -> Event
  ) -> Feedback {
    Feedback { input, output in
      items(input).sink { item in
        guard let item else { return }
        output.consumer.process(effect(item), for: Token())
      }
    }
  }
}

extension Feedback {
  static func changeItems<Value: Equatable>(
    of projection: @escaping (State) -> Value
  ) -> (FeedbackInput<State, Event>) -> AnyPublisher<Value?, Never> {
    { $0.changes(of: projection).map(Optional.some).eraseToAnyPublisher() }
  }

  static func changeItems<Value: Equatable>(
    ofOptional projection: @escaping (State) -> Value?
  ) -> (FeedbackInput<State, Event>) -> AnyPublisher<Value?, Never> {
    { $0.changes(of: projection) }
  }

  static func eventItems<Payload>(
    on casePath: CaseKeyPath<Event, Payload>
  ) -> (FeedbackInput<State, Event>) -> AnyPublisher<Payload?, Never> where Event: CasePathable {
    { $0.events.compactMap { $0[case: casePath] }.map(Optional.some).eraseToAnyPublisher() }
  }

  /// A lane for a Combine effect. A publisher may send inside the drain, so it cannot wait for the
  /// effect root: it stays on Combine and delivers at once.
  static func publisherLane<Item, Effect: Publisher>(
    _ policy: LanePolicy,
    items: @escaping (FeedbackInput<State, Event>) -> AnyPublisher<Item?, Never>,
    effect: @escaping (Item) -> Effect
  ) -> Feedback where Effect.Output == Event, Effect.Failure == Never {
    Feedback { input, output in
      let items = items(input)
      switch policy {
      case .latest:
        return items.flatMapLatest { item -> AnyPublisher<Never, Never> in
          guard let item else { return Empty().eraseToAnyPublisher() }
          return effect(item).enqueue(to: output).eraseToAnyPublisher()
        }.start()
      case .merged:
        return items.compactMap { $0 }
          .flatMap { effect($0).enqueue(to: output) }
          .start()
      case .conflated:
        return ConflatedLane(values: items) { effect($0).enqueue(to: output).eraseToAnyPublisher() }
      }
    }
  }
}
