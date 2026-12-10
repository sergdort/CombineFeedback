import CasePaths
import Combine

/// Runs an effect for every event of one case. The effects run at the same time.
///
/// Use it for independent commands, such as deleting two documents one after the other: each
/// command must run, and a later one must not cancel or replace an earlier one.
///
/// - Every matching event starts its effect at once. No effect is cancelled or dropped.
/// - Every effect's output is delivered, in the order the effects end.
/// - When the system ends, the running effects are cancelled.
///
/// ``OnEvent`` is latest-wins: a new matching event cancels the running effect. Pick the type by
/// the run policy the effect needs.
public struct OnEventMerged<State, Event, Payload>: StateMachine {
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
        .flatMap { makeEffect($0, output).enqueue(to: output) }
    }
  }

  public init<Effect: Publisher>(
    _ eventCasePath: CaseKeyPath<Event, Void>,
    _ effect: @escaping () -> Effect
  ) where Event: CasePathable, Payload == Void, Effect.Output == Event, Effect.Failure == Never {
    self.init(eventCasePath) { _ in effect() }
  }

  /// Every matching event starts its own task, and none is cancelled. See ``OnEventMerged``.
  @available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
  public init(
    _ eventCasePath: CaseKeyPath<Event, Payload>,
    _ effect: @escaping (Payload) async -> Event
  ) where Event: CasePathable {
    self.init(eventCasePath, output: { payload, output in
      TaskPublisher(executor: output.effectExecutor) { await effect(payload) }
    })
  }

  /// Every matching event starts its own task, and none is cancelled. See ``OnEventMerged``.
  @available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
  public init(
    _ eventCasePath: CaseKeyPath<Event, Void>,
    _ effect: @escaping () async -> Event
  ) where Event: CasePathable, Payload == Void {
    self.init(eventCasePath, output: { _, output in
      TaskPublisher(executor: output.effectExecutor) { await effect() }
    })
  }

  public func _resolve() -> ResolvedMachine<State, Event> {
    feedback._resolve()
  }
}
