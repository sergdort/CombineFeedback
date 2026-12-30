import CasePaths

/// Runs an effect for every event of one case. The effects run at the same time.
///
/// Use it for independent commands, such as deleting two documents one after the other: each
/// command must run, and a later one must not cancel or replace an earlier one.
///
/// - Every matching event starts its effect at once. No effect is cancelled or dropped.
/// - Every effect's output is delivered, in the order the effects make it. An effect makes one
///   event, or a sequence of events.
/// - When the store ends, or the `IfLet` or `Scope` child that holds the feedback goes away, the
///   loop cancels the running effects and drops their output. The cancel is synchronous: it
///   happens inside the loop, before that `send` returns.
///
/// ``OnEvent`` is latest-wins: a new matching event cancels the running effect. Pick the type by
/// the run policy the effect needs.
public struct OnEventMerged<State: Sendable, Event: CasePathable & Sendable, Payload: Sendable>: StateMachine {
  public typealias Body = Never

  private let feedback: Feedback<State, Event>

  public init(
    _ eventCasePath: CaseKeyPath<Event, Payload>,
    _ effect: @escaping @Sendable (Payload) async -> Event
  ) {
    feedback = .merged(events: Feedback.events(on: eventCasePath), effect: EffectRun.async(effect))
  }

  public init(
    _ eventCasePath: CaseKeyPath<Event, Void>,
    _ effect: @escaping @Sendable () async -> Event
  ) where Payload == Void {
    self.init(eventCasePath) { _ in await effect() }
  }

  /// Runs the effect only for the events that `isAccepted` approves.
  ///
  /// Use it when the reducer decides which commands it accepts, for example one command at a time
  /// for each package. `isAccepted` gets the state after the reduction of the event, and the
  /// payload of the event. It runs in the loop, so it must be short and must not block. An event
  /// that it rejects starts no effect.
  public init(
    _ eventCasePath: CaseKeyPath<Event, Payload>,
    where isAccepted: @escaping @Sendable (State, Payload) -> Bool,
    _ effect: @escaping @Sendable (Payload) async -> Event
  ) {
    feedback = .merged(
      events: Feedback.events(on: eventCasePath, where: isAccepted),
      effect: EffectRun.async(effect)
    )
  }

  /// `effect` builds the sequence inside the effect's task. Every element is an event. The sequences
  /// of several events run at the same time, each to its own end.
  public init<S: AsyncSequence & Sendable>(
    _ eventCasePath: CaseKeyPath<Event, Payload>,
    _ effect: @escaping @Sendable (Payload) -> S
  ) where S.Element == Event, S.Failure == Never {
    feedback = .merged(events: Feedback.events(on: eventCasePath), effect: EffectRun.sequence(effect))
  }

  /// The sequence form of ``init(_:where:_:)``: an event that `isAccepted` rejects builds no
  /// sequence.
  public init<S: AsyncSequence & Sendable>(
    _ eventCasePath: CaseKeyPath<Event, Payload>,
    where isAccepted: @escaping @Sendable (State, Payload) -> Bool,
    _ effect: @escaping @Sendable (Payload) -> S
  ) where S.Element == Event, S.Failure == Never {
    feedback = .merged(
      events: Feedback.events(on: eventCasePath, where: isAccepted),
      effect: EffectRun.sequence(effect)
    )
  }

  /// Gives the effect the state after the reduction of the event, and a `send` function for the events
  /// it makes.
  ///
  /// Use it when something outside the machine reports back later, zero or more times, for example
  /// a screen that the effect opens:
  ///
  /// ```swift
  /// OnEventMerged(\.pickerTapped) { [navigation] state, _, send in
  ///   await navigation.showPicker(state.selection) { send(.picked($0)) }
  /// }
  /// ```
  ///
  /// `send` works after the effect returned, so the effect does not have to wait for the answer. It
  /// works from any thread, and it does not keep the store alive. When the store ends, or the
  /// `IfLet` or `Scope` child that holds the feedback goes away, `send` does nothing. A child that
  /// one event replaces with another did not go away: `send` then reaches the new child.
  // Disfavored, because a closure that takes a payload of three values apart fits this form too.
  @_disfavoredOverload
  public init(
    _ eventCasePath: CaseKeyPath<Event, Payload>,
    _ effect: @escaping @Sendable (State, Payload, _ send: @escaping @Sendable (Event) -> Void) async -> Void
  ) {
    feedback = .merged(
      events: Feedback.eventsWithState(on: eventCasePath),
      effect: { input, send in await effect(input.state, input.payload, send) }
    )
  }

  public func _resolve() -> ResolvedMachine<State, Event> {
    feedback._resolve()
  }
}
