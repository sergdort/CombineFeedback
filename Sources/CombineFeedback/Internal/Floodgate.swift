import Synchronization

/// Marks the events of one effect run. The loop drops the events of a closed token, both the
/// queued ones and the ones sent later. A token is also closed when its parent is.
final class Token: Sendable {
  private let parent: Token?
  private let closed = Atomic(false)

  init(parent: Token? = nil) {
    self.parent = parent
  }

  var isClosed: Bool {
    closed.load(ordering: .sequentiallyConsistent) || parent?.isClosed == true
  }

  func close() {
    closed.store(true, ordering: .sequentiallyConsistent)
  }
}

/// A listener for every state of a loop. The loop calls it inside the drain, in order.
final class StateObserver<State: Sendable>: Sendable {
  private let onState: @Sendable (State) -> Void
  private let onEnd: @Sendable () -> Void
  private let cancelled = Atomic(false)

  init(onState: @escaping @Sendable (State) -> Void, onEnd: @escaping @Sendable () -> Void) {
    self.onState = onState
    self.onEnd = onEnd
  }

  func receive(_ state: State) {
    if !cancelled.load(ordering: .sequentiallyConsistent) { onState(state) }
  }

  func finish() {
    if !cancelled.load(ordering: .sequentiallyConsistent) { onEnd() }
  }

  /// Stops delivery. Returns `false` when the observer was cancelled before.
  func cancel() -> Bool {
    !cancelled.exchange(true, ordering: .sequentiallyConsistent)
  }
}

/// The loop of a store. It takes commands from any thread and runs them one at a time.
///
/// A command goes to the queue, then the caller tries to take the drain lock. The thread that
/// holds the lock runs every queued command in order: it reduces an event, then hands the new
/// state to the observers and the feedbacks. A caller that cannot take the lock returns at once,
/// so a send from inside the drain is queued and never recurses.
final class Floodgate<State: Sendable, Event: Sendable>: Sendable {
  private enum Command {
    case start([Feedback<State, Event>])
    case event(Event, Token)
    /// Work that a lane queued behind the events of its run. It runs after those events are
    /// reduced.
    case afterQueued(@Sendable () -> Void)
    case attach(StateObserver<State>)
    case detach(StateObserver<State>)
    case end
  }

  private struct Queue {
    var commands: [Command]
    var isEnded = false

    /// Returns `false` when the loop has ended. The command is then dropped.
    mutating func add(_ command: Command) -> Bool {
      guard !isEnded else { return false }
      commands.append(command)
      return true
    }

    /// An ended loop drops its queued events and the work that follows them, so no lane starts a
    /// run after the end. It still runs the other commands.
    mutating func next() -> Command? {
      while !commands.isEmpty {
        let command = commands.removeFirst()
        if isEnded {
          switch command {
          case .event, .afterQueued: continue
          default: break
          }
        }
        return command
      }
      return nil
    }
  }

  /// What only the drain may touch.
  private struct Loop {
    var state: State
    var feedbacks: [RunningFeedback<State, Event>] = []
    var observers: [StateObserver<State>] = []
  }

  private let queue: Mutex<Queue>
  /// The drain lock. Nothing waits for it: a caller either takes it at once or leaves.
  private let loop: Mutex<Loop>
  /// A copy of the newest state, so that `state` is readable inside the drain.
  private let current: Mutex<State>
  private let reducer: Reducer<State, Event>
  private let executor: (any TaskExecutor)?
  private let input = Token()

  init(
    state: State,
    reducer: Reducer<State, Event>,
    feedbacks: [Feedback<State, Event>],
    executor: (any TaskExecutor)?
  ) {
    self.queue = Mutex(Queue(commands: [.start(feedbacks)]))
    self.loop = Mutex(Loop(state: state))
    self.current = Mutex(state)
    self.reducer = reducer
    self.executor = executor
    drain()
  }

  var state: State {
    current.withLock { $0 }
  }

  func send(_ event: Event) {
    send(event, for: input)
  }

  /// Calls `onState` with the current state, then with every later state. The first call is
  /// made before this method returns, unless another thread holds the drain.
  func observe(
    onState: @escaping @Sendable (State) -> Void,
    onEnd: @escaping @Sendable () -> Void
  ) -> StoreObservation {
    let observer = StateObserver(onState: onState, onEnd: onEnd)
    if !run(.attach(observer)) { onEnd() }
    return StoreObservation { [weak self] in
      if observer.cancel() { _ = self?.run(.detach(observer)) }
    }
  }

  /// Ends the loop: drops the queued events, refuses later ones, and cancels every effect.
  ///
  /// The effects are cancelled inside the drain, like every other decision of a lane. When
  /// another thread holds the drain, `end()` does not wait for it: that thread finishes its
  /// current command, which can be the reduction of one event, and then cancels the effects.
  func end() {
    queue.withLock {
      $0.isEnded = true
      $0.commands.append(.end)
    }
    drain()
  }

  private func send(_ event: Event, for token: Token) {
    _ = run(.event(event, token))
  }

  private func run(_ command: Command) -> Bool {
    guard queue.withLock({ $0.add(command) }) else { return false }
    drain()
    return true
  }

  private func drain() {
    repeat {
      let didDrain: Void? = loop.withLockIfAvailable { loop in
        while let command = queue.withLock({ $0.next() }) {
          perform(command, in: &loop)
        }
      }
      guard didDrain != nil else { return }
    } while queue.withLock { !$0.commands.isEmpty }
    // ^^^
    // Drain again after the unlock when the queue has commands. This closes a race:
    //
    // |              Thread A              |              Thread B              |
    // |------------------------------------|------------------------------------|
    // |      takes a command: none left    |                                    |
    // |                                    |          adds a command            |
    // |                                    |       tries the lock: BUSY         |
    // |              unlocks               |                                    |
    //
    // Without the check, the command of thread B stays in the queue. With it, thread A sees
    // every command that was added before the failed try of thread B.
  }

  private func perform(_ command: Command, in loop: inout Loop) {
    switch command {
    case let .start(feedbacks):
      let output = FeedbackOutput<Event>(
        executor: executor,
        send: { [weak self] event, token in self?.send(event, for: token) },
        afterQueued: { [weak self] work in _ = self?.run(.afterQueued(work)) }
      )
      loop.feedbacks = feedbacks.map { $0.start(output) }
      for feedback in loop.feedbacks { feedback.receive(loop.state, nil) }
    case let .event(event, token):
      guard !token.isClosed else { return }
      reducer(&loop.state, event)
      let state = loop.state
      current.withLock { $0 = state }
      for observer in loop.observers { observer.receive(state) }
      for feedback in loop.feedbacks { feedback.receive(state, event) }
    case let .afterQueued(work):
      work()
    case let .attach(observer):
      loop.observers.append(observer)
      observer.receive(loop.state)
    case let .detach(observer):
      loop.observers.removeAll { $0 === observer }
    case .end:
      for feedback in loop.feedbacks { feedback.cancel() }
      for observer in loop.observers { observer.finish() }
      loop.feedbacks = []
      loop.observers = []
    }
  }
}
