import CasePaths

/// Runs an effect for every event of one case. The effects run at the same time.
///
/// Use it for independent commands, such as deleting two documents one after the other: each
/// command must run, and a later one must not cancel or replace an earlier one.
///
/// - Every matching event starts its effect at once. No effect is cancelled or dropped.
/// - Every effect's output is delivered, in the order the effects end.
/// - When the store ends, the running effects are cancelled.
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
    feedback = .lane(.merged, items: Feedback.events(on: eventCasePath), effect: EffectRun.async(effect))
  }

  public init(
    _ eventCasePath: CaseKeyPath<Event, Void>,
    _ effect: @escaping @Sendable () async -> Event
  ) where Payload == Void {
    self.init(eventCasePath) { _ in await effect() }
  }

  public func _resolve() -> ResolvedMachine<State, Event> {
    feedback._resolve()
  }
}
