import CasePaths

/// Where a feedback sends its events and starts its effects.
struct FeedbackOutput<Event: Sendable>: Sendable {
  /// Where the tasks of async effects run. `nil` is the global concurrent executor.
  let executor: (any TaskExecutor)?
  /// Sends an event to the loop. The loop drops the event when `token` is closed.
  let send: @Sendable (Event, Token) -> Void
  /// Queues `work` behind the events that were sent before the call. The loop runs it inside the
  /// drain, after it reduced those events. The loop drops `work` when it has ended.
  let afterQueued: @Sendable (_ work: @escaping @Sendable () -> Void) -> Void

  init(
    executor: (any TaskExecutor)?,
    send: @escaping @Sendable (Event, Token) -> Void,
    afterQueued: @escaping @Sendable (_ work: @escaping @Sendable () -> Void) -> Void
  ) {
    self.executor = executor
    self.send = send
    self.afterQueued = afterQueued
  }

  func map<LocalEvent: Sendable>(
    _ transform: @escaping @Sendable (LocalEvent) -> Event
  ) -> FeedbackOutput<LocalEvent> {
    FeedbackOutput<LocalEvent>(
      executor: executor,
      send: { [send] event, token in send(transform(event), token) },
      afterQueued: afterQueued
    )
  }
}

/// A feedback that a loop has started.
struct RunningFeedback<State: Sendable, Event: Sendable>: Sendable {
  /// The loop calls this inside the drain, in order, with each state and the event that made it.
  /// The event is `nil` when the update has no event of this machine: the start state, or a parent
  /// event of another case.
  let receive: @Sendable (State, Event?) -> Void
  let cancel: @Sendable () -> Void
}

/// One effect of a machine. Make one with ``OnChange``, ``OnEvent``, ``OnEventMerged``,
/// ``OnChangeConflated``, ``OnStoreStart``, or ``SideEffect``.
public struct Feedback<State: Sendable, Event: Sendable>: StateMachine, Sendable {
  public typealias Body = Never

  /// The loop calls this once, inside the drain, before it hands over the first state.
  let start: @Sendable (FeedbackOutput<Event>) -> RunningFeedback<State, Event>

  init(start: @escaping @Sendable (FeedbackOutput<Event>) -> RunningFeedback<State, Event>) {
    self.start = start
  }

  public func _resolve() -> ResolvedMachine<State, Event> {
    ResolvedMachine(reducer: Reducer { _, _ in }, feedbacks: [self])
  }
}

extension Feedback {
  /// Runs the feedback on a part of a parent machine.
  func scoped<ParentState: Sendable, ParentEvent: Sendable>(
    state: @escaping @Sendable (ParentState) -> State,
    event: AnyCasePath<ParentEvent, Event>
  ) -> Feedback<ParentState, ParentEvent> {
    Feedback<ParentState, ParentEvent> { output in
      let child = start(output.map(event.embed))
      return RunningFeedback(
        receive: { parentState, parentEvent in
          child.receive(state(parentState), parentEvent.flatMap(event.extract))
        },
        cancel: child.cancel
      )
    }
  }

  /// Runs the feedback while a part of a parent machine exists. The feedback starts when the
  /// part appears, is cancelled when the part goes away, and starts again when it comes back.
  func scoped<ParentState: Sendable, ParentEvent: Sendable>(
    optionalState state: @escaping @Sendable (ParentState) -> State?,
    event: AnyCasePath<ParentEvent, Event>
  ) -> Feedback<ParentState, ParentEvent> {
    Feedback<ParentState, ParentEvent> { output in
      let output = output.map(event.embed)
      let child = Protected<RunningFeedback<State, Event>?>(nil)
      let cancel: @Sendable () -> Void = {
        child.withLock { child in
          defer { child = nil }
          return child
        }?.cancel()
      }
      return RunningFeedback(
        receive: { parentState, parentEvent in
          guard let state = state(parentState) else { return cancel() }
          let running = child.withLock { child in
            let running = child ?? start(output)
            child = running
            return running
          }
          running.receive(state, parentEvent.flatMap(event.extract))
        },
        cancel: cancel
      )
    }
  }
}

/// Runs an effect for each new value of a projection of the state.
///
/// The lane is latest-wins. A new value cancels the effect of the previous value, drops any output
/// that effect still makes, and starts the new effect. A value replaced before its effect starts
/// never calls `effect`. This holds for the `async` closure and for the `AsyncSequence`.
///
/// The cancel is synchronous. The loop cancels the task of the previous effect when it reduces
/// the event that changes the value, so the cancellation handlers of that effect have run when
/// that `send` returns. The same holds when an optional `IfLet` or `Scope` child goes away, and
/// when the store goes away.
///
/// The lane never waits for the cancelled effect to end. An effect that ignores cancellation (for
/// example a blocking call) keeps running beside the new one, but its output never reaches the
/// reducer. When two such calls must not overlap, serialize them at the owner of the resource (a
/// lease, an actor, a serial queue), where a cancelled waiter can leave the queue.
///
/// With an optional projection, a `nil` value only cancels the running effect.
public struct OnChange<State: Sendable, Event: Sendable, Value: Equatable & Sendable>: StateMachine {
  public typealias Body = Never

  private let feedback: Feedback<State, Event>

  /// Makes the event inside the drain, with no effect task.
  public init(
    of projection: @escaping @Sendable (State) -> Value,
    _ effect: @escaping @Sendable (Value) -> Event
  ) {
    feedback = .inline(changes: Feedback.changes(of: projection), effect: effect)
  }

  /// Makes the event inside the drain, with no effect task.
  public init(
    of projection: @escaping @Sendable (State) -> Value?,
    _ effect: @escaping @Sendable (Value) -> Event
  ) {
    feedback = .inline(changes: Feedback.changes(ofOptional: projection), effect: effect)
  }

  public init(
    of projection: @escaping @Sendable (State) -> Value,
    _ effect: @escaping @Sendable (Value) async -> Event
  ) {
    feedback = .latest(changes: Feedback.changes(of: projection), effect: EffectRun.async(effect))
  }

  public init(
    of projection: @escaping @Sendable (State) -> Value?,
    _ effect: @escaping @Sendable (Value) async -> Event
  ) {
    feedback = .latest(changes: Feedback.changes(ofOptional: projection), effect: EffectRun.async(effect))
  }

  /// `effect` builds the sequence inside the effect's task, so a value replaced before its task
  /// runs builds no sequence.
  public init<S: AsyncSequence & Sendable>(
    of projection: @escaping @Sendable (State) -> Value,
    _ effect: @escaping @Sendable (Value) -> S
  ) where S.Element == Event, S.Failure == Never {
    feedback = .latest(changes: Feedback.changes(of: projection), effect: EffectRun.sequence(effect))
  }

  /// `effect` builds the sequence inside the effect's task, so a value replaced before its task
  /// runs builds no sequence.
  public init<S: AsyncSequence & Sendable>(
    of projection: @escaping @Sendable (State) -> Value?,
    _ effect: @escaping @Sendable (Value) -> S
  ) where S.Element == Event, S.Failure == Never {
    feedback = .latest(changes: Feedback.changes(ofOptional: projection), effect: EffectRun.sequence(effect))
  }

  public func _resolve() -> ResolvedMachine<State, Event> {
    feedback._resolve()
  }
}

/// Runs an effect for each event of one case.
///
/// The lane is latest-wins. A new matching event cancels the effect of the previous one, drops any
/// output that effect still makes, and starts the new effect. Events of other cases leave the
/// running effect alone. An event replaced before its effect starts never calls `effect`.
///
/// The cancel is synchronous, as for ``OnChange``: the loop cancels the task of the previous
/// effect when it reduces the new event, before that `send` returns.
///
/// The lane never waits for the cancelled effect to end. An effect that ignores cancellation keeps
/// running beside the new one, but its output never reaches the reducer. Serialize such work at the
/// owner of the resource, where a cancelled waiter can leave the queue. Use ``OnEventMerged`` when
/// every event must run its effect to the end.
public struct OnEvent<State: Sendable, Event: CasePathable & Sendable, Payload: Sendable>: StateMachine {
  public typealias Body = Never

  private let feedback: Feedback<State, Event>

  /// Makes the event inside the drain, with no effect task.
  public init(
    _ eventCasePath: CaseKeyPath<Event, Payload>,
    _ effect: @escaping @Sendable (Payload) -> Event
  ) {
    feedback = .inline(inputs: Feedback.events(on: eventCasePath), effect: effect)
  }

  /// Makes the event inside the drain, with no effect task.
  public init(
    _ eventCasePath: CaseKeyPath<Event, Void>,
    _ effect: @escaping @Sendable () -> Event
  ) where Payload == Void {
    self.init(eventCasePath) { _ in effect() }
  }

  public init(
    _ eventCasePath: CaseKeyPath<Event, Payload>,
    _ effect: @escaping @Sendable (Payload) async -> Event
  ) {
    feedback = .latest(events: Feedback.events(on: eventCasePath), effect: EffectRun.async(effect))
  }

  public init(
    _ eventCasePath: CaseKeyPath<Event, Void>,
    _ effect: @escaping @Sendable () async -> Event
  ) where Payload == Void {
    self.init(eventCasePath) { _ in await effect() }
  }

  /// `effect` builds the sequence inside the effect's task, so an event replaced before its task
  /// runs builds no sequence.
  public init<S: AsyncSequence & Sendable>(
    _ eventCasePath: CaseKeyPath<Event, Payload>,
    _ effect: @escaping @Sendable (Payload) -> S
  ) where S.Element == Event, S.Failure == Never {
    feedback = .latest(events: Feedback.events(on: eventCasePath), effect: EffectRun.sequence(effect))
  }

  public func _resolve() -> ResolvedMachine<State, Event> {
    feedback._resolve()
  }
}

/// Runs an effect that makes no event, for each event, with the state after the reduction.
public struct SideEffect<State: Sendable, Event: Sendable>: StateMachine {
  public typealias Body = Never

  private let feedback: Feedback<State, Event>

  /// Runs a bounded, nonblocking effect inline with each event's post-reduction state.
  ///
  /// The effect runs in event-drain order on the draining thread, not necessarily
  /// the main thread. It does not run for the initial state or emit events.
  /// For sequential sends to an idle Store, it finishes before `send` returns.
  /// Reentrant or concurrently queued sends can return before their effects run;
  /// reentrant events are drained after the current event, without recursive reduction.
  /// Store teardown prevents future invocations, but cannot interrupt an effect
  /// already running. Use the async initializer for work that may suspend or block.
  ///
  /// The Store does not own work that the effect starts itself, such as an unstructured `Task`.
  /// Store teardown does not cancel that work. Use this for work that must finish after the
  /// Store goes away, for example a stop command that must reach the main actor.
  public init(
    synchronous effect: @escaping @Sendable (State, Event) -> Void
  ) {
    feedback = Feedback { _ in
      RunningFeedback(
        receive: { state, event in
          if let event { effect(state, event) }
        },
        cancel: {}
      )
    }
  }

  /// Runs an async effect for each event, with the post-reduction state.
  ///
  /// Each event starts its own task on the store's effect executor when the event is drained.
  /// Invocations run concurrently, in no guaranteed order. Store teardown cancels running
  /// invocations cooperatively. Do not use this initializer for work that must finish after the
  /// Store goes away: start that work from the synchronous initializer instead.
  public init(
    _ effect: @escaping @Sendable (State, Event) async -> Void
  ) {
    feedback = .merged(
      events: { { state, event in event.map { (state, $0) } } },
      effect: { input, _ in await effect(input.0, input.1) }
    )
  }

  public func _resolve() -> ResolvedMachine<State, Event> {
    feedback._resolve()
  }
}
