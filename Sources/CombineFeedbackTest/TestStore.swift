import CombineFeedback

/// Drives a state machine in a test: send an event, run the effects, then read the state.
///
/// ```swift
/// store.send(.fetchNext)
/// store.runCurrent()
/// #expect(store.state.movies == [Movie(id: 1)])
/// ```
///
/// The test store runs the real `Store` and its feedbacks. Its async effects run on `effects`,
/// so they make progress only inside `runCurrent()`, on the test's thread. Like a production
/// `Store`, it reduces an event on the thread that sends it. Three rules hold:
///
/// - When `send` returns, the loop has reduced the event and started its feedbacks. Events
///   that the feedbacks send synchronously have also reduced.
/// - When `runCurrent()` returns, every ready effect has run until it waits again, and every
///   event it sent has reduced.
/// - No event reduces between two lines of synchronous test code.
///
/// A test store with the executor of an ``EffectOrderRun`` is different in two ways. Before it
/// sends an event, ``send(_:)`` can run ready effects, and the loop reduces their events first.
/// And `runCurrent()` can run the ready effects in another order.
/// ``checkEffectOrders(_:limit:_:)`` runs the test again and again with such orders. The rules
/// above hold in each of them.
///
/// Time is a dependency of the machine. Inject a clock, advance it in the test, then call
/// `runCurrent()`.
///
/// The test store does not support work that leaves the effect executor: a `@MainActor`
/// effect, an actor with its own executor, an unstructured `Task`, a callback on a real queue,
/// or real I/O. `runCurrent()` does not wait for that work, and the test store has no other
/// way to wait. Keep the contracts of the machine nonisolated, and pass fakes that answer on
/// the thread that calls them.
///
/// The test store is not tied to any actor, and it is not `Sendable`: use it from one place.
/// It reduces events on the thread that calls `send` and `runCurrent()`. A machine whose
/// synchronous effects need the main thread (for example `MainActor.assumeIsolated` in a
/// synchronous `SideEffect`) must be tested from a `@MainActor` test.
public final class TestStore<State: Sendable, Event: Sendable> {
  /// The underlying production store. Exposed so tests can `scope` or inspect it.
  public var store: Store<State, Event> { held! }

  /// `nil` only inside `deinit`, which releases the store before it runs the last tasks.
  private var held: Store<State, Event>?

  /// The number of this store in a run of `checkEffectOrders`, for the trace.
  private let number: Int

  /// The executor that runs this store's async effects. Nothing runs until `runCurrent()`.
  public let effects: TestEffectExecutor

  /// Creates a test store whose async effects run on `effects`, a new executor by default.
  ///
  /// Effects do not run until the test calls `runCurrent()`.
  public init<M: StateMachine>(
    initial: State,
    machine: M,
    effects: TestEffectExecutor = TestEffectExecutor()
  ) where M.State == State, M.Event == Event {
    self.effects = effects
    guard let recorder = effects.recorder else {
      self.number = 0
      self.held = Store(initial: initial, machine: machine, effects: effects)
      return
    }
    // A run of `checkEffectOrders` also records each event for its trace. The added reducer
    // does not change the state.
    self.number = recorder.addStore()
    let recorded = Machine<State, Event> {
      machine
      Reducer<State, Event> { _, event in recorder.didReduce(event) }
    }
    self.held = Store(initial: initial, machine: recorded, effects: effects)
  }

  /// The current state of the machine.
  public var state: State { store.state }

  /// Sends an event into the loop. The loop reduces the event and starts its
  /// feedbacks before `send` returns.
  ///
  /// In a run of ``checkEffectOrders(_:limit:_:)``, `send` can first run effects that are ready.
  public func send(_ event: Event) {
    let isRecorded = effects.willSend(event, store: number)
    store.send(event: event)
    if isRecorded { effects.didSend() }
  }

  /// Runs every ready effect until each one waits again (on a gate, a clock sleep, a stream),
  /// and reduces every event they sent. Effects that those events start run too.
  ///
  /// It is synchronous. After it returns, a plain read of `state` is safe: no polling, no
  /// yielding. It never waits for other executors (a `@MainActor` step, an actor with a custom
  /// executor, a real queue).
  public func runCurrent() {
    effects.runCurrent()
  }

  /// The release of the store cancels its effects, and a cancel makes a waiting task ready. A
  /// ready task that never runs keeps the executor and everything the effect holds alive, so
  /// the test store runs the cancelled tasks to their end.
  ///
  /// It does nothing when another store, for example a scope of `store`, still keeps the loop
  /// alive: that loop is not released yet.
  deinit {
    // A weak capture instead of `weak let`, which needs Swift 6.2 (the tools version is 6.1).
    let loopIsReleased = { [weak owner = held?.loopOwner] in owner == nil }
    held = nil
    if loopIsReleased() { effects.drain() }
  }
}
