/// Runs an effect for each new value of a projection of the state, one effect at a time.
///
/// Use it for work that a cancel cannot undo, such as a write to a database: two writes for the
/// same value must not overlap, and the newest value must land last.
///
/// - A new value never cancels the running effect. The running effect ends and its output is
///   delivered.
/// - While an effect runs, only the newest value waits. A value that a newer one replaces never
///   runs. The waiting value starts when the running effect ends.
/// - The lane reads the waiting value after the loop has reduced the events of the effect that
///   ended. A projection that depends on the result of the effect (for example, the values that
///   are not saved yet) therefore never starts a value that the ended effect already handled. The
///   lane still waits for nothing: the effect's task queues "finished" behind its events, and the
///   loop handles it in order. The guarantee covers only the events that the effect returns. An
///   event that a feedback sends in reaction to them is queued behind "finished", so put the
///   result in the state with the effect's own event.
/// - With an optional projection, `nil` clears the waiting value and leaves the running effect
///   alone.
/// - When the store ends, or the `IfLet` or `Scope` child that holds the feedback goes away, the
///   loop cancels the running effect and drops its output and the waiting value. The cancel is
///   synchronous: it happens inside the loop, before that `send` returns.
///
/// ``OnChange`` is latest-wins: a new value cancels the running effect. Pick the type by the run
/// policy the effect needs.
public struct OnChangeConflated<State: Sendable, Event: Sendable, Value: Equatable & Sendable>: StateMachine {
  public typealias Body = Never

  private let feedback: Feedback<State, Event>

  public init(
    of projection: @escaping @Sendable (State) -> Value,
    _ effect: @escaping @Sendable (Value) async -> Event
  ) {
    feedback = .conflated(changes: Feedback.changes(of: projection), effect: EffectRun.async(effect))
  }

  public init(
    of projection: @escaping @Sendable (State) -> Value?,
    _ effect: @escaping @Sendable (Value) async -> Event
  ) {
    feedback = .conflated(changes: Feedback.changes(ofOptional: projection), effect: EffectRun.async(effect))
  }

  public func _resolve() -> ResolvedMachine<State, Event> {
    feedback._resolve()
  }
}
