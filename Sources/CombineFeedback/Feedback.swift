import CasePaths
import Combine
import Foundation

public struct FeedbackInput<State, Event> {
  public struct Update {
    public let state: State
    public let event: Event?
  }

  public let updates: AnyPublisher<Update, Never>
  public let states: AnyPublisher<State, Never>
  public let events: AnyPublisher<Event, Never>

  init(updates: AnyPublisher<Update, Never>) {
    self.updates = updates
    self.states = updates.map(\.state).eraseToAnyPublisher()
    self.events = updates.compactMap(\.event).eraseToAnyPublisher()
  }

  init(updates: AnyPublisher<(State, Event?), Never>) {
    self.init(
      updates: updates
        .map { Update(state: $0.0, event: $0.1) }
        .eraseToAnyPublisher()
    )
  }

  public func changes<Value: Equatable>(of projection: @escaping (State) -> Value) -> AnyPublisher<Value, Never> {
    states
      .map(projection)
      .removeDuplicates()
      .eraseToAnyPublisher()
  }

  public func changes<Value: Equatable>(of projection: @escaping (State) -> Value?) -> AnyPublisher<Value?, Never> {
    states
      .map(projection)
      .removeDuplicates { lhs, rhs in lhs == rhs }
      .eraseToAnyPublisher()
  }
}

public struct FeedbackOutput<Event> {
  let consumer: FeedbackEventConsumer<Event>
  /// Where async effects start. `nil` means the global concurrent executor.
  let effectExecutor: (any TaskExecutor)?

  init(consumer: FeedbackEventConsumer<Event>, effectExecutor: (any TaskExecutor)?) {
    self.consumer = consumer
    self.effectExecutor = effectExecutor
  }

  func mapInput<LocalEvent>(_ transform: @escaping (LocalEvent) -> Event) -> FeedbackOutput<LocalEvent> {
    FeedbackOutput<LocalEvent>(consumer: consumer.mapInput(transform), effectExecutor: effectExecutor)
  }
}

public struct Feedback<State, Event>: StateMachine {
  public typealias Body = Never

  let run: (FeedbackInput<State, Event>, FeedbackOutput<Event>) -> Cancellable

  init(run: @escaping (FeedbackInput<State, Event>, FeedbackOutput<Event>) -> Cancellable) {
    self.run = run
  }

  public static func custom<P: Publisher>(
    _ setup: @escaping (FeedbackInput<State, Event>, FeedbackOutput<Event>) -> P
  ) -> Feedback where P.Output == Never, P.Failure == Never {
    Feedback { input, output in
      setup(input, output).start()
    }
  }

  public func _resolve() -> ResolvedMachine<State, Event> {
    ResolvedMachine(reducer: Reducer { _, _ in }, feedbacks: [self])
  }

  static func combine(_ feedbacks: Feedback...) -> Feedback {
    Feedback { input, output in
      feedbacks.map { $0.run(input, output) }
    }
  }

  static var input: (feedback: Feedback, observer: (Event) -> Void) {
    let subject = PassthroughSubject<Event, Never>()
    let feedback = Feedback.custom { _, output in
      subject.enqueue(to: output)
    }
    return (feedback, subject.send)
  }
}

func scopedFeedback<ParentState, ParentEvent, ChildState, ChildEvent>(
  _ feedback: Feedback<ChildState, ChildEvent>,
  state stateKeyPath: KeyPath<ParentState, ChildState>,
  event eventKeyPath: CaseKeyPath<ParentEvent, ChildEvent>
) -> Feedback<ParentState, ParentEvent> where ParentEvent: CasePathable {
  Feedback<ParentState, ParentEvent> { input, output in
    let childInput = FeedbackInput<ChildState, ChildEvent>(
      updates: input.updates
        .map { update in
          FeedbackInput<ChildState, ChildEvent>.Update(
            state: update.state[keyPath: stateKeyPath],
            event: update.event.flatMap { $0[case: eventKeyPath] }
          )
        }
        .eraseToAnyPublisher()
    )
    return feedback.run(childInput, output.mapInput { eventKeyPath($0) })
  }
}

func scopedFeedback<ParentState, ParentEvent, ChildState, ChildEvent>(
  _ feedback: Feedback<ChildState, ChildEvent>,
  state stateKeyPath: CaseKeyPath<ParentState, ChildState>,
  event eventKeyPath: CaseKeyPath<ParentEvent, ChildEvent>
) -> Feedback<ParentState, ParentEvent> where ParentState: CasePathable, ParentEvent: CasePathable {
  optionalScopedFeedback(
    feedback,
    state: { $0[case: stateKeyPath] },
    event: eventKeyPath
  )
}

func scopedFeedback<ParentState, ParentEvent, ChildState, ChildEvent>(
  _ feedback: Feedback<ChildState, ChildEvent>,
  state stateKeyPath: KeyPath<ParentState, ChildState?>,
  event eventKeyPath: CaseKeyPath<ParentEvent, ChildEvent>
) -> Feedback<ParentState, ParentEvent> where ParentEvent: CasePathable {
  optionalScopedFeedback(
    feedback,
    state: { $0[keyPath: stateKeyPath] },
    event: eventKeyPath
  )
}

private func optionalScopedFeedback<ParentState, ParentEvent, ChildState, ChildEvent>(
  _ feedback: Feedback<ChildState, ChildEvent>,
  state: @escaping (ParentState) -> ChildState?,
  event eventKeyPath: CaseKeyPath<ParentEvent, ChildEvent>
) -> Feedback<ParentState, ParentEvent> where ParentEvent: CasePathable {
  Feedback<ParentState, ParentEvent> { input, output in
    OptionalFeedbackSubscription(
      updates: input.updates,
      output: output.mapInput { eventKeyPath($0) },
      state: state,
      event: eventKeyPath,
      run: feedback.run
    )
  }
}

/// Runs an effect for each new value of a projection of the state.
///
/// The lane is latest-wins. A new value cancels the effect of the previous value, drops any output
/// that effect still makes, and starts the new effect at once. This holds for every form: a
/// publisher, an `async` closure, and an `AsyncSequence`.
///
/// The lane never waits for the cancelled effect to end. An effect that ignores cancellation (for
/// example a blocking call) keeps running beside the new one, but its output never reaches the
/// reducer. When two such calls must not overlap, serialize them at the owner of the resource (a
/// lease, an actor, a serial queue), where a cancelled waiter can leave the queue. For another
/// policy, write the feedback with `Feedback.custom`.
public struct OnChange<State, Event, Value>: StateMachine {
  public typealias Body = Never

  private let feedback: Feedback<State, Event>

  public init<Effect: Publisher>(
    of projection: @escaping (State) -> Value,
    _ effect: @escaping (Value) -> Effect
  ) where Value: Equatable, Effect.Output == Event, Effect.Failure == Never {
    self.init(of: projection, output: { value, _ in effect(value) })
  }

  public init<Effect: Publisher>(
    of projection: @escaping (State) -> Value?,
    _ effect: @escaping (Value) -> Effect
  ) where Value: Equatable, Effect.Output == Event, Effect.Failure == Never {
    self.init(of: projection, output: { value, _ in effect(value) })
  }

  /// Builds the effect with the loop's output, so an async effect can start on the store's
  /// effect executor.
  init<Effect: Publisher>(
    of projection: @escaping (State) -> Value,
    output makeEffect: @escaping (Value, FeedbackOutput<Event>) -> Effect
  ) where Value: Equatable, Effect.Output == Event, Effect.Failure == Never {
    self.feedback = Feedback.custom { input, output in
      input.changes(of: projection)
        .flatMapLatest { makeEffect($0, output).enqueue(to: output) }
    }
  }

  init<Effect: Publisher>(
    of projection: @escaping (State) -> Value?,
    output makeEffect: @escaping (Value, FeedbackOutput<Event>) -> Effect
  ) where Value: Equatable, Effect.Output == Event, Effect.Failure == Never {
    self.feedback = Feedback.custom { input, output in
      input.changes(of: projection)
        .flatMapLatest { value -> AnyPublisher<Never, Never> in
          guard let value else { return Empty().eraseToAnyPublisher() }
          return makeEffect(value, output).enqueue(to: output).eraseToAnyPublisher()
        }
    }
  }

  public init(
    of projection: @escaping (State) -> Value,
    _ effect: @escaping (Value) -> Event
  ) where Value: Equatable {
    self.init(of: projection) { value in
      Just(effect(value))
    }
  }

  public init(
    of projection: @escaping (State) -> Value?,
    _ effect: @escaping (Value) -> Event
  ) where Value: Equatable {
    self.init(of: projection) { value in
      Just(effect(value))
    }
  }

  /// Latest-wins: a new value cancels the running task, drops its result, and starts the new task
  /// at once, with no wait. A value replaced before its job runs never calls `effect`.
  /// See ``OnChange``.
  @available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
  public init(
    of projection: @escaping (State) -> Value,
    _ effect: @escaping (Value) async -> Event
  ) where Value: Equatable {
    self.init(of: projection, output: { value, output in
      TaskPublisher(executor: output.effectExecutor) { await effect(value) }
    })
  }

  /// Latest-wins: a new value cancels the running task, drops its result, and starts the new task
  /// at once, with no wait. A value replaced before its job runs never calls `effect`.
  /// See ``OnChange``.
  @available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
  public init(
    of projection: @escaping (State) -> Value?,
    _ effect: @escaping (Value) async -> Event
  ) where Value: Equatable {
    self.init(of: projection, output: { value, output in
      TaskPublisher(executor: output.effectExecutor) { await effect(value) }
    })
  }

  /// Latest-wins: a new value cancels the running sequence, drops its elements, and starts the new
  /// sequence at once, with no wait. `effect` builds the sequence inside the effect's job, so a
  /// value replaced before its job runs builds no sequence. See ``OnChange``.
  @available(iOS 18.0, macOS 15.0, tvOS 18.0, watchOS 11.0, *)
  public init<S: AsyncSequence & Sendable>(
    of projection: @escaping (State) -> Value,
    _ effect: @escaping (Value) -> S
  ) where Value: Equatable, S.Element == Event, S.Failure == Never {
    self.init(of: projection, output: { value, output in
      AsyncSequencePublisher(executor: output.effectExecutor) { effect(value) }
    })
  }

  /// Latest-wins: a new value cancels the running sequence, drops its elements, and starts the new
  /// sequence at once, with no wait. `effect` builds the sequence inside the effect's job, so a
  /// value replaced before its job runs builds no sequence. See ``OnChange``.
  @available(iOS 18.0, macOS 15.0, tvOS 18.0, watchOS 11.0, *)
  public init<S: AsyncSequence & Sendable>(
    of projection: @escaping (State) -> Value?,
    _ effect: @escaping (Value) -> S
  ) where Value: Equatable, S.Element == Event, S.Failure == Never {
    self.init(of: projection, output: { value, output in
      AsyncSequencePublisher(executor: output.effectExecutor) { effect(value) }
    })
  }

  public func _resolve() -> ResolvedMachine<State, Event> {
    feedback._resolve()
  }
}

/// Runs an effect for each event of one case.
///
/// The lane is latest-wins. A new matching event cancels the effect of the previous one, drops any
/// output that effect still makes, and starts the new effect at once. Events of other cases leave
/// the running effect alone. This holds for every form: a publisher, an `async` closure, and an
/// `AsyncSequence`.
///
/// The lane never waits for the cancelled effect to end. An effect that ignores cancellation keeps
/// running beside the new one, but its output never reaches the reducer. Serialize such work at the
/// owner of the resource, where a cancelled waiter can leave the queue. For another policy, write
/// the feedback with `Feedback.custom`.
public struct OnEvent<State, Event, Payload>: StateMachine {
  public typealias Body = Never

  private let feedback: Feedback<State, Event>

  public init<Effect: Publisher>(
    _ eventCasePath: CaseKeyPath<Event, Payload>,
    _ effect: @escaping (Payload) -> Effect
  ) where Event: CasePathable, Effect.Output == Event, Effect.Failure == Never {
    self.init(eventCasePath, output: { payload, _ in effect(payload) })
  }

  /// Builds the effect with the loop's output, so an async effect can start on the store's
  /// effect executor.
  init<Effect: Publisher>(
    _ eventCasePath: CaseKeyPath<Event, Payload>,
    output makeEffect: @escaping (Payload, FeedbackOutput<Event>) -> Effect
  ) where Event: CasePathable, Effect.Output == Event, Effect.Failure == Never {
    self.feedback = Feedback.custom { input, output in
      input.events
        .compactMap { $0[case: eventCasePath] }
        .flatMapLatest { makeEffect($0, output).enqueue(to: output) }
    }
  }

  public init<Effect: Publisher>(
    _ eventCasePath: CaseKeyPath<Event, Void>,
    _ effect: @escaping () -> Effect
  ) where Event: CasePathable, Payload == Void, Effect.Output == Event, Effect.Failure == Never {
    self.init(eventCasePath) { _ in effect() }
  }

  public init(
    _ eventCasePath: CaseKeyPath<Event, Payload>,
    _ effect: @escaping (Payload) -> Event
  ) where Event: CasePathable {
    self.init(eventCasePath) { payload in
      Just(effect(payload))
    }
  }

  public init(
    _ eventCasePath: CaseKeyPath<Event, Void>,
    _ effect: @escaping () -> Event
  ) where Event: CasePathable, Payload == Void {
    self.init(eventCasePath) { _ in effect() }
  }

  /// Latest-wins: a new matching event cancels the running task, drops its result, and starts the
  /// new task at once, with no wait. An event replaced before its job runs never calls `effect`.
  /// See ``OnEvent``.
  @available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
  public init(
    _ eventCasePath: CaseKeyPath<Event, Payload>,
    _ effect: @escaping (Payload) async -> Event
  ) where Event: CasePathable {
    self.init(eventCasePath, output: { payload, output in
      TaskPublisher(executor: output.effectExecutor) { await effect(payload) }
    })
  }

  /// Latest-wins: a new matching event cancels the running task, drops its result, and starts the
  /// new task at once, with no wait. See ``OnEvent``.
  @available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
  public init(
    _ eventCasePath: CaseKeyPath<Event, Void>,
    _ effect: @escaping () async -> Event
  ) where Event: CasePathable, Payload == Void {
    self.init(eventCasePath, output: { _, output in
      TaskPublisher(executor: output.effectExecutor) { await effect() }
    })
  }

  /// Latest-wins: a new matching event cancels the running sequence, drops its elements, and starts
  /// the new sequence at once, with no wait. `effect` builds the sequence inside the effect's job,
  /// so an event replaced before its job runs builds no sequence. See ``OnEvent``.
  @available(iOS 18.0, macOS 15.0, tvOS 18.0, watchOS 11.0, *)
  public init<S: AsyncSequence & Sendable>(
    _ eventCasePath: CaseKeyPath<Event, Payload>,
    _ effect: @escaping (Payload) -> S
  ) where Event: CasePathable, S.Element == Event, S.Failure == Never {
    self.init(eventCasePath, output: { payload, output in
      AsyncSequencePublisher(executor: output.effectExecutor) { effect(payload) }
    })
  }

  public func _resolve() -> ResolvedMachine<State, Event> {
    feedback._resolve()
  }
}

@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
public struct SideEffect<State, Event>: StateMachine {
  public typealias Body = Never

  private let feedback: Feedback<State, Event>

  /// Runs a bounded, nonblocking effect inline with each event's post-reduction state.
  ///
  /// The effect runs in event-drain order on the draining thread, not necessarily
  /// the main thread. It does not run for the initial state or emit events.
  /// For sequential sends to an idle Store, it finishes before `send` returns.
  /// Reentrant or concurrently queued sends can return before their effects run;
  /// reentrant events are drained after the current event, without recursive reduction.
  /// Cancellation prevents future invocations, but cannot interrupt an effect
  /// already running. Use the async initializer for work that may suspend or block.
  ///
  /// The Store does not own work that the effect starts itself, such as an unstructured `Task`.
  /// Store teardown does not cancel that work. Use this for work that must finish after the
  /// Store goes away, for example a stop command that must reach the main actor.
  public init(
    synchronous effect: @escaping (State, Event) -> Void
  ) {
    self.feedback = Feedback.custom { input, _ in
      input.updates
        .compactMap { update -> (State, Event)? in
          update.event.map { (update.state, $0) }
        }
        .handleEvents(receiveOutput: effect)
        .ignoreOutput()
    }
  }

  /// Runs an async effect for each event, with the post-reduction state.
  ///
  /// Each event starts one `Task` when the event is drained. Invocations run concurrently, in
  /// no guaranteed order. Store teardown cancels running invocations cooperatively. Do not use
  /// this initializer for work that must finish after the Store goes away: start that work from
  /// the synchronous initializer instead.
  public init(
    _ effect: @escaping (State, Event) async -> Void
  ) {
    self.feedback = Feedback.custom { input, output in
      input.updates
        .compactMap { update -> (State, Event)? in
          update.event.map { (update.state, $0) }
        }
        .flatMap { state, event in
          VoidTaskPublisher(executor: output.effectExecutor) { await effect(state, event) }
        }
    }
  }

  public func _resolve() -> ResolvedMachine<State, Event> {
    feedback._resolve()
  }
}

extension Array: @retroactive Cancellable where Element == Cancellable {
  public func cancel() {
    for element in self {
      element.cancel()
    }
  }
}

private final class OptionalFeedbackSubscription<ParentState, ParentEvent, State, Event>: Cancellable
where ParentEvent: CasePathable {
  private let lock = NSRecursiveLock()
  private let output: FeedbackOutput<Event>
  private let state: (ParentState) -> State?
  private let eventKeyPath: CaseKeyPath<ParentEvent, Event>
  private let run: (FeedbackInput<State, Event>, FeedbackOutput<Event>) -> Cancellable
  private var upstream: Cancellable?
  private var childInput: PassthroughSubject<FeedbackInput<State, Event>.Update, Never>?
  private var childCancellable: Cancellable?
  private var isCancelled = false

  init(
    updates: AnyPublisher<FeedbackInput<ParentState, ParentEvent>.Update, Never>,
    output: FeedbackOutput<Event>,
    state: @escaping (ParentState) -> State?,
    event eventKeyPath: CaseKeyPath<ParentEvent, Event>,
    run: @escaping (FeedbackInput<State, Event>, FeedbackOutput<Event>) -> Cancellable
  ) {
    self.output = output
    self.state = state
    self.eventKeyPath = eventKeyPath
    self.run = run
    self.upstream = updates.sink { [weak self] update in
      self?.receive(update)
    }
  }

  func cancel() {
    lock.lock()
    defer { lock.unlock() }

    guard !isCancelled else { return }
    isCancelled = true
    upstream?.cancel()
    upstream = nil
    cancelChild()
  }

  private func receive(_ update: FeedbackInput<ParentState, ParentEvent>.Update) {
    lock.lock()
    defer { lock.unlock() }

    guard !isCancelled else { return }

    guard let localState = state(update.state) else {
      cancelChild()
      return
    }

    let localUpdate = FeedbackInput<State, Event>.Update(
      state: localState,
      event: update.event.flatMap { $0[case: eventKeyPath] }
    )

    if let childInput {
      childInput.send(localUpdate)
    } else {
      let childInput = PassthroughSubject<FeedbackInput<State, Event>.Update, Never>()
      self.childInput = childInput
      childCancellable = run(
        FeedbackInput<State, Event>(updates: childInput.eraseToAnyPublisher()),
        output
      )
      childInput.send(localUpdate)
    }
  }

  private func cancelChild() {
    childCancellable?.cancel()
    childCancellable = nil
    childInput = nil
  }
}

@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
struct TaskPublisher<Output>: Publisher {
  typealias Failure = Never

  let executor: (any TaskExecutor)?
  let work: () async -> Output

  init(executor: (any TaskExecutor)? = nil, work: @escaping () async -> Output) {
    self.executor = executor
    self.work = work
  }

  func receive<S>(subscriber: S) where S: Subscriber, Failure == S.Failure, Output == S.Input {
    let subscription = TaskSubscription(executor: executor, work: work, subscriber: AnySubscriber(subscriber))
    subscriber.receive(subscription: subscription)
    subscription.start()
  }

  final class TaskSubscription: Combine.Subscription, @unchecked Sendable {
    private let lock = NSLock()
    private var isCancelled = false
    private var handle: Task<Void, Never>?
    private let executor: (any TaskExecutor)?
    private let work: () async -> Output
    private let subscriber: AnySubscriber<Output, Never>

    init(executor: (any TaskExecutor)?, work: @escaping () async -> Output, subscriber: AnySubscriber<Output, Never>) {
      self.executor = executor
      self.work = work
      self.subscriber = subscriber
    }

    func start() {
      lock.lock()
      // `start()` runs after `receive(subscription:)`, so a synchronous cancel
      // from the subscriber (or a concurrent cancel from a re-subscribing
      // operator) can land first. Without this guard the task would launch and
      // deliver to an already-cancelled subscriber, re-entering the loop as a
      // stale, already-flushed effect output.
      guard !isCancelled else {
        lock.unlock()
        return
      }
      self.handle = Task(executorPreference: executor) { [self] in
        // A job cancelled before it runs never calls its closure: a newer value replaced it,
        // or the store went away.
        guard !Task.isCancelled else {
          subscriber.receive(completion: .finished)
          return
        }
        let result = await work()
        // `cancel()` cancels this task, so `Task.isCancelled` covers a cancel
        // that arrives while `work()` is suspended. The lock above only closes
        // the cancel-before-`start()` window, which is not reachable here.
        guard !Task.isCancelled else {
          subscriber.receive(completion: .finished)
          return
        }
        _ = subscriber.receive(result)
        subscriber.receive(completion: .finished)
      }
      lock.unlock()
    }

    func request(_ demand: Subscribers.Demand) {}

    func cancel() {
      lock.lock()
      isCancelled = true
      let handle = self.handle
      self.handle = nil
      lock.unlock()
      handle?.cancel()
    }
  }
}

@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
private struct VoidTaskPublisher: Publisher {
  typealias Output = Never
  typealias Failure = Never

  let executor: (any TaskExecutor)?
  let work: () async -> Void

  func receive<S>(subscriber: S) where S: Subscriber, Never == S.Input, Never == S.Failure {
    TaskPublisher(executor: executor, work: work)
      .flatMap { _ in Empty<Never, Never>() }
      .receive(subscriber: subscriber)
  }
}

@available(iOS 18.0, macOS 15.0, tvOS 18.0, watchOS 11.0, *)
private struct AsyncSequencePublisher<Sequence: AsyncSequence & Sendable>: Publisher
where Sequence.Failure == Never {
  typealias Output = Sequence.Element
  typealias Failure = Never

  let executor: (any TaskExecutor)?
  /// Builds the sequence inside the effect's job, like `Deferred`. A sequence such as
  /// `AsyncStream` starts its work when it is built, so a job cancelled before it runs
  /// must never build it.
  let makeSequence: () -> Sequence

  init(executor: (any TaskExecutor)?, makeSequence: @escaping () -> Sequence) {
    self.executor = executor
    self.makeSequence = makeSequence
  }

  func receive<S>(subscriber: S) where S: Subscriber, Never == S.Failure, Sequence.Element == S.Input {
    let subscription = Subscription(executor: executor, makeSequence: makeSequence, subscriber: AnySubscriber(subscriber))
    subscriber.receive(subscription: subscription)
    subscription.start()
  }

  final class Subscription: Combine.Subscription, @unchecked Sendable {
    private let lock = NSLock()
    private var isCancelled = false
    private var handle: Task<Void, Never>?
    private let executor: (any TaskExecutor)?
    private let makeSequence: () -> Sequence
    private let subscriber: AnySubscriber<Sequence.Element, Never>

    init(
      executor: (any TaskExecutor)?,
      makeSequence: @escaping () -> Sequence,
      subscriber: AnySubscriber<Sequence.Element, Never>
    ) {
      self.executor = executor
      self.makeSequence = makeSequence
      self.subscriber = subscriber
    }

    func start() {
      lock.lock()
      // A cancel arriving between `receive(subscription:)` and `start()` must
      // stop the iteration from ever launching. See `TaskPublisher` for the
      // detailed rationale.
      guard !isCancelled else {
        lock.unlock()
        return
      }
      // The iterator is created and consumed entirely inside this task. It
      // never crosses a task boundary, so the sequence need not expose a
      // Sendable iterator to callers.
      self.handle = Task(executorPreference: executor) { [self] in
        // A job cancelled before it runs builds no sequence: a newer value replaced it.
        guard !Task.isCancelled else {
          subscriber.receive(completion: .finished)
          return
        }
        let sequence = makeSequence()
        // After `cancel()`, values are dropped, but the loop keeps calling
        // `next()`. A cancelled `next()` is how the sequence learns that its
        // observer is gone (for example, `AsyncStream` runs `onTermination`),
        // so returning early here would leak the producer's subscription.
        for await value in sequence where !Task.isCancelled {
          _ = subscriber.receive(value)
        }
        subscriber.receive(completion: .finished)
      }
      lock.unlock()
    }

    func request(_ demand: Subscribers.Demand) {}

    func cancel() {
      lock.lock()
      isCancelled = true
      let handle = self.handle
      self.handle = nil
      lock.unlock()
      handle?.cancel()
    }
  }
}
