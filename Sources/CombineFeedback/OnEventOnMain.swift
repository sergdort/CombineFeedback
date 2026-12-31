import CasePaths
import Foundation

/// Runs a synchronous effect on the main actor for every event of one case.
///
/// Use it to start something that belongs to the main actor and that can report back later, for
/// example a screen that a tap opens:
///
/// ```swift
/// OnEventOnMain(\.pickerTapped) { [navigation] state, _, send in
///   navigation.showPicker(state.selection) { send(.picked($0)) }
/// }
/// ```
///
/// The effect gets the state after the reduction of the event, the payload of the event, and a
/// `send` function for the events it makes.
///
/// - When the main thread reduces the event, the effect runs inside the loop, in event order. For
///   a send from the main thread to an idle store, it finishes before `send` returns.
/// - When another thread reduces the event, the effect runs on the main queue a moment later. A
///   send from the main thread can take this way too, because a thread that reduces also takes the
///   events that others queue. An effect that waits for the main queue can run after the effect of
///   a later event that the main thread reduced.
/// - Every matching event runs its effect. When the store ends, or the `IfLet` or `Scope` child
///   that holds the feedback goes away, an effect that still waits does not run.
///
/// `send` works until the feedback ends, also after the effect returned. It works from any thread,
/// and it does not keep the store alive. After the end it does nothing. A child that one event
/// replaces with another did not go away: `send` then reaches the new child.
///
/// An event that the effect sends before it returns waits for the current event when the effect
/// runs inside the loop. On the main queue the effect runs outside the loop, so an idle store
/// reduces that event before `send` returns.
///
/// A test that drives its effects by hand (`TestStore`, `TestEffectExecutor`) must run on the main
/// actor. When the test itself sends from another thread, the effect does not run and the test
/// fails. A fake that sends from its own queue is not supported: the effect does not run either,
/// but Swift Testing can only warn, because it does not know which test the queue belongs to.
///
/// The effect must be short and must not block: it can run inside the loop. Use the `send` form of
/// ``OnEventMerged`` when the effect has to await something.
public struct OnEventOnMain<State: Sendable, Event: CasePathable & Sendable, Payload: Sendable>: StateMachine {
  public typealias Body = Never

  private let feedback: Feedback<State, Event>

  public init(
    _ eventCasePath: CaseKeyPath<Event, Payload>,
    _ effect: @escaping @MainActor @Sendable (
      State, Payload, _ send: @escaping @Sendable (Event) -> Void
    ) -> Void
  ) {
    let events = Feedback<State, Event>.eventsWithState(on: eventCasePath)
    feedback = Feedback { output in
      let token = Token()
      let send: @Sendable (Event) -> Void = { [send = output.send] in send($0, token) }
      let next = events()
      return RunningFeedback(
        receive: { state, event in
          guard let input = next(state, event) else { return }
          if Thread.isMainThread {
            MainActor.assumeIsolated { effect(input.state, input.payload, send) }
          } else if let executor = output.executor as? any ManualEffectExecutor {
            executor.reportMainEffectOffTheMainThread()
          } else {
            DispatchQueue.main.async {
              if !token.isClosed { effect(input.state, input.payload, send) }
            }
          }
        },
        cancel: token.close
      )
    }
  }

  public func _resolve() -> ResolvedMachine<State, Event> {
    feedback._resolve()
  }
}
