/// Runs a state machine: it holds the state, reduces events, and runs the effects.
///
/// The loop ends when the last store over it goes away: it cancels every effect and reduces no
/// later event. When another thread reduces at that moment, that thread finishes the event it
/// works on, then cancels the effects.
///
/// A store is safe to use from any thread. `State` and `Event` are `Sendable`, and every closure
/// that the loop keeps is `@Sendable`, because the loop reduces on the thread that sends and runs
/// effects on the effect executor.
///
/// The conformance is `@unchecked` only because `Store` is an open class: the compiler cannot
/// check the state a subclass adds. The store itself holds one immutable, `Sendable` box.
/// A subclass must restate `@unchecked Sendable` and keep its own state safe.
open class Store<State: Sendable, Event: Sendable>: @unchecked Sendable {
  private let box: any StoreBox<State, Event>

  /// The object that owns the loop. A store and every scope of it return the same object, and it
  /// goes away with the last of them.
  package var loopOwner: AnyObject {
    box.loopOwner
  }

  /// The state after the last reduction.
  public var state: State {
    box.current
  }

  /// The current state, then each new state. A slow reader gets the newest state and skips the
  /// states in between.
  ///
  /// Each iteration observes the store on its own. The sequence does not keep the store alive:
  /// an iteration ends when the last store over the loop goes away.
  public var states: some AsyncSequence<State, Never> & Sendable {
    box.states
  }

  init(box: any StoreBox<State, Event>) {
    self.box = box
  }

  /// Creates a store that starts every async effect on the global concurrent executor.
  public init<M: StateMachine>(
    initial: State,
    machine: M
  ) where M.State == State, M.Event == Event {
    self.box = RootStoreBox(
      initial: initial,
      machine: machine,
      effectExecutor: nil
    )
  }

  /// Creates a store that starts every async effect on `effects`.
  ///
  /// Pass an executor to control when effects run, for example `CombineFeedbackTest`'s
  /// `TestEffectExecutor`. Effects keep the executor as their task executor preference (SE-0417),
  /// so code that an effect awaits also runs on it, unless that code is isolated to an actor with
  /// its own executor.
  public init<M: StateMachine>(
    initial: State,
    machine: M,
    effects: any TaskExecutor
  ) where M.State == State, M.Event == Event {
    self.box = RootStoreBox(
      initial: initial,
      machine: machine,
      effectExecutor: effects
    )
  }

  /// Reduces `event` before it returns, on the calling thread.
  ///
  /// Two cases queue the event instead:
  ///
  /// - A send from inside the loop (a reducer, a synchronous effect, or a listener). The loop
  ///   reduces the event after the event it works on, before the outer `send` returns.
  /// - A send while another thread reduces. `send` returns at once and the other thread reduces
  ///   the event, so the event is not reduced yet when `send` returns.
  ///
  /// The loop reduces queued events in the order they were queued.
  ///
  /// The thread that reduces also reduces the events that other threads queue while it runs,
  /// with no limit. So an effect that emits events very fast can keep a sender, for example the
  /// main thread, inside `send`. An effect that emits at a high rate should throttle, conflate,
  /// or buffer its output before it emits.
  open func send(event: Event) {
    box.send(event)
  }

  /// Calls `listener` with the current state, then with the state after each reduction.
  ///
  /// The calls are synchronous and in order, on the thread that reduces, before the effects see
  /// the state. No state is skipped. A send from `listener` is queued and reduced after the
  /// current event. Keep `listener` short: it runs inside the loop.
  ///
  /// The first call happens before `observe` returns, except when another thread reduces at that
  /// moment: then that thread makes the first call, in order with the states that follow.
  ///
  /// - Returns: The observation. `listener` is called until the observation is cancelled or
  ///   deallocated, so keep it.
  public func observe(_ listener: @escaping @Sendable (State) -> Void) -> StoreObservation {
    box.observe(onState: listener, onEnd: {})
  }

  public func scope<S: Sendable>(
    getValue: @Sendable @escaping (State) -> S
  ) -> Store<S, Event> {
    Store<S, Event>(
      box: box.scoped(state: getValue, event: { $0 })
    )
  }

  public func scope<S: Sendable, E: Sendable>(
    getValue: @Sendable @escaping (State) -> S,
    event: @Sendable @escaping (E) -> Event
  ) -> Store<S, E> {
    Store<S, E>(
      box: box.scoped(state: getValue, event: event)
    )
  }

  public func scoped<S: Sendable, E: Sendable>(
    to scope: KeyPath<State, S> & Sendable,
    event: @Sendable @escaping (E) -> Event
  ) -> Store<S, E> {
    Store<S, E>(box: box.scoped(state: { $0[keyPath: scope] }, event: event))
  }
}

/// A running ``Store/observe(_:)``. The listener is called until the observation is cancelled or
/// deallocated.
public final class StoreObservation: Sendable {
  private let onCancel: @Sendable () -> Void

  init(onCancel: @escaping @Sendable () -> Void) {
    self.onCancel = onCancel
  }

  deinit {
    onCancel()
  }

  /// Stops the calls to the listener. A call that runs on another thread at this moment can
  /// still end after `cancel` returns. Calling `cancel` again does nothing.
  public func cancel() {
    onCancel()
  }
}
