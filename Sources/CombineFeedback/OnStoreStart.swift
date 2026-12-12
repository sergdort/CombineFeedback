/// Starts an `AsyncSequence` when the store starts, and sends its elements as events.
///
/// The sequence is built once per start of the feedback. A finite sequence is one-shot: its end
/// does not start it again after later state updates. When the store ends, the iteration is
/// cancelled and the events that this effect queued are dropped.
///
/// In optional `IfLet` or case-based `Scope` composition, the feedback is cancelled when the
/// child goes away and starts again, with a new sequence, when the child comes back.
public struct OnStoreStart<State: Sendable, Event: Sendable, Sequence: AsyncSequence & Sendable>: StateMachine
  where Sequence.Element == Event,
  Sequence.Failure == Never
{
  public typealias Body = Never

  private let onChange: OnChange<State, Event, Bool>

  public init(_ sequence: @escaping @Sendable () -> Sequence) {
    onChange = OnChange(of: { _ in true }) { _ in
      sequence()
    }
  }

  public func _resolve() -> ResolvedMachine<State, Event> {
    onChange._resolve()
  }
}
