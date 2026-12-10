import Combine

/// Runs an effect for each new value of a projection of the state, one effect at a time.
///
/// Use it for work that a cancel cannot undo, such as a write to a database: two writes for the
/// same value must not overlap, and the newest value must land last.
///
/// - A new value never cancels the running effect. The running effect ends and its output is
///   delivered.
/// - While an effect runs, only the newest value waits. A value that a newer one replaces never
///   runs. The waiting value starts when the running effect ends.
/// - With an optional projection, `nil` clears the waiting value and leaves the running effect
///   alone.
/// - When the system ends, the running effect is cancelled and the waiting value is dropped.
///
/// ``OnChange`` is latest-wins: a new value cancels the running effect. Pick the type by the run
/// policy the effect needs.
public struct OnChangeConflated<State, Event, Value>: StateMachine {
  public typealias Body = Never

  private let feedback: Feedback<State, Event>

  public init<Effect: Publisher>(
    of projection: @escaping (State) -> Value,
    _ effect: @escaping (Value) -> Effect
  ) where Value: Equatable, Effect.Output == Event, Effect.Failure == Never {
    feedback = .publisherLane(.conflated, items: Feedback.changeItems(of: projection), effect: effect)
  }

  public init<Effect: Publisher>(
    of projection: @escaping (State) -> Value?,
    _ effect: @escaping (Value) -> Effect
  ) where Value: Equatable, Effect.Output == Event, Effect.Failure == Never {
    feedback = .publisherLane(.conflated, items: Feedback.changeItems(ofOptional: projection), effect: effect)
  }

  /// One task at a time: a new value waits for the running task, and only the newest value
  /// waits. See ``OnChangeConflated``.
  @available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
  public init(
    of projection: @escaping (State) -> Value,
    _ effect: @escaping (Value) async -> Event
  ) where Value: Equatable {
    feedback = .lane(.conflated, of: projection, effect: EffectRun.async(effect))
  }

  /// One task at a time: a new value waits for the running task, and only the newest value
  /// waits. `nil` clears the waiting value. See ``OnChangeConflated``.
  @available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
  public init(
    of projection: @escaping (State) -> Value?,
    _ effect: @escaping (Value) async -> Event
  ) where Value: Equatable {
    feedback = .lane(.conflated, ofOptional: projection, effect: EffectRun.async(effect))
  }

  public func _resolve() -> ResolvedMachine<State, Event> {
    feedback._resolve()
  }
}
