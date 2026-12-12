/// What a `Store` talks to: a loop, or a part of one.
protocol StoreBox<State, Event>: Sendable {
  associatedtype State: Sendable
  associatedtype Event: Sendable

  var current: State { get }
  var states: StateSequence<State> { get }
  /// The object that owns the loop. It is the root box, also for a scoped box.
  var loopOwner: AnyObject { get }

  func send(_ event: Event)

  func observe(
    onState: @escaping @Sendable (State) -> Void,
    onEnd: @escaping @Sendable () -> Void
  ) -> StoreObservation

  func scoped<S: Sendable, E: Sendable>(
    state: @escaping @Sendable (State) -> S,
    event: @escaping @Sendable (E) -> Event
  ) -> any StoreBox<S, E>
}

/// Owns the loop of a store. The loop ends when the last store over it goes away.
final class RootStoreBox<State: Sendable, Event: Sendable>: StoreBox {
  private let floodgate: Floodgate<State, Event>

  init<M: StateMachine>(
    initial: State,
    machine: M,
    effectExecutor: (any TaskExecutor)?
  ) where M.State == State, M.Event == Event {
    let resolved = machine._resolve()
    floodgate = Floodgate(
      state: initial,
      reducer: resolved.reducer,
      feedbacks: resolved.feedbacks,
      executor: effectExecutor
    )
  }

  deinit {
    floodgate.end()
  }

  var loopOwner: AnyObject { self }

  var current: State {
    floodgate.state
  }

  var states: StateSequence<State> {
    StateSequence { [weak self] onState, onEnd in
      self?.observe(onState: onState, onEnd: onEnd)
    }
  }

  func send(_ event: Event) {
    floodgate.send(event)
  }

  func observe(
    onState: @escaping @Sendable (State) -> Void,
    onEnd: @escaping @Sendable () -> Void
  ) -> StoreObservation {
    floodgate.observe(onState: onState, onEnd: onEnd)
  }

  func scoped<S: Sendable, E: Sendable>(
    state: @escaping @Sendable (State) -> S,
    event: @escaping @Sendable (E) -> Event
  ) -> any StoreBox<S, E> {
    ScopedStoreBox(root: self, state: state, event: event)
  }
}

/// A part of a loop. It points at the root, so a scope of a scope adds no layer.
struct ScopedStoreBox<RootState: Sendable, RootEvent: Sendable, State: Sendable, Event: Sendable>: StoreBox {
  let root: RootStoreBox<RootState, RootEvent>
  let state: @Sendable (RootState) -> State
  let event: @Sendable (Event) -> RootEvent

  var loopOwner: AnyObject { root }

  var current: State {
    state(root.current)
  }

  var states: StateSequence<State> {
    StateSequence { [weak root, state] onState, onEnd in
      root?.observe(onState: { onState(state($0)) }, onEnd: onEnd)
    }
  }

  func send(_ event: Event) {
    root.send(self.event(event))
  }

  func observe(
    onState: @escaping @Sendable (State) -> Void,
    onEnd: @escaping @Sendable () -> Void
  ) -> StoreObservation {
    root.observe(onState: { [state] in onState(state($0)) }, onEnd: onEnd)
  }

  func scoped<S: Sendable, E: Sendable>(
    state: @escaping @Sendable (State) -> S,
    event: @escaping @Sendable (E) -> Event
  ) -> any StoreBox<S, E> {
    ScopedStoreBox<RootState, RootEvent, S, E>(
      root: root,
      state: { [outer = self.state] in state(outer($0)) },
      event: { [outer = self.event] in outer(event($0)) }
    )
  }
}

/// The states of a store. Each iteration observes the store on its own, and holds the store
/// weakly: the iteration ends when the store goes away.
struct StateSequence<State: Sendable>: AsyncSequence, Sendable {
  typealias Subscribe = @Sendable (
    _ onState: @escaping @Sendable (State) -> Void,
    _ onEnd: @escaping @Sendable () -> Void
  ) -> StoreObservation?

  /// Returns `nil` when the store is gone.
  let subscribe: Subscribe

  func makeAsyncIterator() -> AsyncStream<State>.Iterator {
    // The buffer holds one state, so a slow reader gets the newest state and skips the others.
    AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
      // The handler is set before the subscription, because a handler that is set after the
      // stream ended is never called, and would keep the observation alive.
      let observation = Protected<StoreObservation?>(nil)
      continuation.onTermination = { _ in
        observation.withLock { $0.take() }?.cancel()
      }
      guard let subscribed = subscribe({ continuation.yield($0) }, { continuation.finish() }) else {
        return continuation.finish()
      }
      observation.withLock { $0 = subscribed }
    }.makeAsyncIterator()
  }
}
