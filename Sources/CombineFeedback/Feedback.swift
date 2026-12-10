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
  /// Where async effects run: one task per store, on the store's effect executor.
  let root: EffectRoot

  init(consumer: FeedbackEventConsumer<Event>, root: EffectRoot) {
    self.consumer = consumer
    self.root = root
  }

  func mapInput<LocalEvent>(_ transform: @escaping (LocalEvent) -> Event) -> FeedbackOutput<LocalEvent> {
    FeedbackOutput<LocalEvent>(consumer: consumer.mapInput(transform), root: root)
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
    feedback = .publisherLane(.latest, items: Feedback.changeItems(of: projection), effect: effect)
  }

  public init<Effect: Publisher>(
    of projection: @escaping (State) -> Value?,
    _ effect: @escaping (Value) -> Effect
  ) where Value: Equatable, Effect.Output == Event, Effect.Failure == Never {
    feedback = .publisherLane(.latest, items: Feedback.changeItems(ofOptional: projection), effect: effect)
  }

  public init(
    of projection: @escaping (State) -> Value,
    _ effect: @escaping (Value) -> Event
  ) where Value: Equatable {
    feedback = .inline(items: { $0.changes(of: projection).map(Optional.some).eraseToAnyPublisher() }, effect: effect)
  }

  public init(
    of projection: @escaping (State) -> Value?,
    _ effect: @escaping (Value) -> Event
  ) where Value: Equatable {
    feedback = .inline(items: { $0.changes(of: projection) }, effect: effect)
  }

  /// Latest-wins: a new value cancels the running task, drops its result, and starts the new task
  /// at once, with no wait. A value replaced before its job runs never calls `effect`.
  /// See ``OnChange``.
  @available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
  public init(
    of projection: @escaping (State) -> Value,
    _ effect: @escaping (Value) async -> Event
  ) where Value: Equatable {
    feedback = .lane(.latest, of: projection, effect: EffectRun.async(effect))
  }

  /// Latest-wins: a new value cancels the running task, drops its result, and starts the new task
  /// at once, with no wait. A value replaced before its job runs never calls `effect`.
  /// See ``OnChange``.
  @available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
  public init(
    of projection: @escaping (State) -> Value?,
    _ effect: @escaping (Value) async -> Event
  ) where Value: Equatable {
    feedback = .lane(.latest, ofOptional: projection, effect: EffectRun.async(effect))
  }

  /// Latest-wins: a new value cancels the running sequence, drops its elements, and starts the new
  /// sequence at once, with no wait. `effect` builds the sequence inside the effect's job, so a
  /// value replaced before its job runs builds no sequence. See ``OnChange``.
  @available(iOS 18.0, macOS 15.0, tvOS 18.0, watchOS 11.0, *)
  public init<S: AsyncSequence & Sendable>(
    of projection: @escaping (State) -> Value,
    _ effect: @escaping (Value) -> S
  ) where Value: Equatable, S.Element == Event, S.Failure == Never {
    feedback = .lane(.latest, of: projection, effect: EffectRun.sequence(effect))
  }

  /// Latest-wins: a new value cancels the running sequence, drops its elements, and starts the new
  /// sequence at once, with no wait. `effect` builds the sequence inside the effect's job, so a
  /// value replaced before its job runs builds no sequence. See ``OnChange``.
  @available(iOS 18.0, macOS 15.0, tvOS 18.0, watchOS 11.0, *)
  public init<S: AsyncSequence & Sendable>(
    of projection: @escaping (State) -> Value?,
    _ effect: @escaping (Value) -> S
  ) where Value: Equatable, S.Element == Event, S.Failure == Never {
    feedback = .lane(.latest, ofOptional: projection, effect: EffectRun.sequence(effect))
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
    feedback = .publisherLane(.latest, items: Feedback.eventItems(on: eventCasePath), effect: effect)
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
    feedback = .inline(
      items: { $0.events.compactMap { $0[case: eventCasePath] }.map(Optional.some).eraseToAnyPublisher() },
      effect: effect
    )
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
    feedback = .lane(.latest, on: eventCasePath, effect: EffectRun.async(effect))
  }

  /// Latest-wins: a new matching event cancels the running task, drops its result, and starts the
  /// new task at once, with no wait. See ``OnEvent``.
  @available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
  public init(
    _ eventCasePath: CaseKeyPath<Event, Void>,
    _ effect: @escaping () async -> Event
  ) where Event: CasePathable, Payload == Void {
    self.init(eventCasePath) { _ in await effect() }
  }

  /// Latest-wins: a new matching event cancels the running sequence, drops its elements, and starts
  /// the new sequence at once, with no wait. `effect` builds the sequence inside the effect's job,
  /// so an event replaced before its job runs builds no sequence. See ``OnEvent``.
  @available(iOS 18.0, macOS 15.0, tvOS 18.0, watchOS 11.0, *)
  public init<S: AsyncSequence & Sendable>(
    _ eventCasePath: CaseKeyPath<Event, Payload>,
    _ effect: @escaping (Payload) -> S
  ) where Event: CasePathable, S.Element == Event, S.Failure == Never {
    feedback = .lane(.latest, on: eventCasePath, effect: EffectRun.sequence(effect))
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
    self.feedback = Feedback { input, _ in
      input.updates.sink { update in
        if let event = update.event { effect(update.state, event) }
      }
    }
  }

  /// Runs an async effect for each event, with the post-reduction state.
  ///
  /// Each event starts one child task of the store's effect root when the event is drained. Invocations run concurrently, in
  /// no guaranteed order. Store teardown cancels running invocations cooperatively. Do not use
  /// this initializer for work that must finish after the Store goes away: start that work from
  /// the synchronous initializer instead.
  public init(
    _ effect: @escaping (State, Event) async -> Void
  ) {
    self.feedback = .lane(
      .merged,
      items: { input in
        input.updates
          .map { update in update.event.map { Unchecked((update.state, $0)) } }
          .eraseToAnyPublisher()
      },
      effect: { item, _ in await effect(item.value.0, item.value.1) }
    )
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
