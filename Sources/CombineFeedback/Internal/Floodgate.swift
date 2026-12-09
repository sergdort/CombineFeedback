import Foundation
import Combine

final class Floodgate<State, Event, S: Subscriber>: Subscription where S.Input == State, S.Failure == Never {
  struct QueueState {
    var events: [(Event, Token)] = []
    /// Events from other threads that no drain may see yet. Used only when
    /// `drainsOnMainThread` is set. See `process(_:for:)`.
    var pending: [(Event, Token)] = []
    var isOuterLifetimeEnded = false
    var hasEvents: Bool {
      events.isEmpty == false && isOuterLifetimeEnded == false
    }

    mutating func admitPending() {
      events.append(contentsOf: pending)
      pending.removeAll()
    }
  }

  let stateDidChange = PassthroughSubject<(State, Event?), Never>()

  private let reducerLock = NSLock()
  private var state: State
  private var hasStarted = false
  private var cancelable: Cancellable?

  /// Guards `queue`. Events arrive from any thread; `reducerLock` guards only the drain.
  private let queueLock = NSLock()
  private var queue = QueueState()
  private let reducer: Reducer<State, Event>
  private let feedbacks: [Feedback<State, Event>]
  private let sink: S
  /// When `true`, only the main thread drains the loop. An event that arrives
  /// on another thread waits in `pending` until the next outer drain on the
  /// main thread starts. Only `CombineFeedbackTest` sets this, through
  /// `Store`'s testing SPI.
  private let drainsOnMainThread: Bool
  private let effectExecutor: (any TaskExecutor)?
  private lazy var eventConsumer = FeedbackEventConsumer<Event>(
    process: { [weak self] event, token in self?.process(event, for: token) },
    dequeueAllEvents: { [weak self] token in self?.dequeueAllEvents(for: token) }
  )

  init(
    state: State,
    feedbacks: [Feedback<State, Event>],
    sink: S,
    reducer: Reducer<State, Event>,
    drainsOnMainThread: Bool,
    effectExecutor: (any TaskExecutor)?
  ) {
    self.effectExecutor = effectExecutor
    self.state = state
    self.feedbacks = feedbacks
    self.sink = sink
    self.reducer = reducer
    self.drainsOnMainThread = drainsOnMainThread
  }

  func bootstrap() {
    reducerLock.lock()
    defer { reducerLock.unlock() }

    guard !hasStarted else { return }
    hasStarted = true
    self.cancelable = feedbacks.map {
      $0.run(
        FeedbackInput(updates: stateDidChange.eraseToAnyPublisher()),
        FeedbackOutput(consumer: eventConsumer, effectExecutor: effectExecutor)
      )
    }
    _ = self.sink.receive(state)
    stateDidChange.send((state, nil))
    drainEvents()
  }

  func request(_ demand: Subscribers.Demand) {}

  func cancel() {
    stateDidChange.send(completion: .finished)
    cancelable?.cancel()
    queueLock.withLock {
      queue.isOuterLifetimeEnded = true
    }
  }

  private func process(_ event: Event, for token: Token) {
    if drainsOnMainThread {
      processDrainingOnMainThread(event, for: token)
    } else {
      enqueue(event, for: token)
      drainIfPossible()
    }
  }

  /// The test store's path (`drainsOnMainThread` is `true`). `Store` never
  /// takes it.
  ///
  /// An event from another thread waits in `pending`, so a drain that is
  /// already running never sees it. It stays in the queue state, so
  /// `dequeueAllEvents(for:)` still removes it if its source is cancelled.
  private func processDrainingOnMainThread(_ event: Event, for token: Token) {
    guard Thread.isMainThread else {
      queueLock.withLock { queue.pending.append((event, token)) }
      let request = MainThreadDrain(floodgate: self)
      DispatchQueue.main.async { request.floodgate?.admitPendingAndDrain() }
      return
    }
    // On this path only the main thread takes `reducerLock`, and it holds the
    // lock while it bootstraps or drains. So a failed `try` means this event
    // comes from a feedback inside that drain: append it and let the running
    // drain reduce it. A successful `try` starts an outer drain: admit the
    // events that arrived before it first, in the order they arrived.
    let startsDrain = reducerLock.try()
    queueLock.withLock {
      if startsDrain { queue.admitPending() }
      queue.events.append((event, token))
    }
    if startsDrain { drainHoldingLock() }
  }

  /// `reducerLock` and `queue` guard the floodgate's state on every thread, so
  /// a drain request may cross to the main queue.
  private struct MainThreadDrain: @unchecked Sendable {
    weak var floodgate: Floodgate?
  }

  private func admitPendingAndDrain() {
    queueLock.withLock { queue.admitPending() }
    drainIfPossible()
  }

  private func drainIfPossible() {
    if reducerLock.try() { drainHoldingLock() }
  }

  /// Call only while holding `reducerLock`. Releases it before it returns.
  private func drainHoldingLock() {
    repeat {
      drainEvents()
      reducerLock.unlock()
    } while queueLock.withLock({ queue.hasEvents }) && reducerLock.try()
    // ^^^
    // Restart the event draining after we unlock the reducer lock, iff:
    //
    // 1. the queue still has unprocessed events; and
    // 2. no concurrent actor has taken the reducer lock, which implies no event draining would be started
    //    unless we take active action.
    //
    // This eliminates a race condition in the following sequence of operations:
    //
    // |              Thread A              |              Thread B              |
    // |------------------------------------|------------------------------------|
    // |     concurrent dequeue: no item    |                                    |
    // |                                    |         concurrent enqueue         |
    // |                                    |         trylock lock: BUSY         |
    // |            unlock lock             |                                    |
    // |                                    |                                    |
    // |             <<<  The enqueued event is left unprocessed. >>>            |
    //
    // The trylock-unlock duo has a synchronize-with relationship, which ensures that Thread A must see any
    // concurrent enqueue that *happens before* the trylock.
  }

  private func dequeueAllEvents(for token: Token) {
    queueLock.withLock {
      queue.events.removeAll(where: { _, t in t == token })
      queue.pending.removeAll(where: { _, t in t == token })
    }
  }

  private func enqueue(_ event: Event, for token: Token) {
    queueLock.withLock { queue.events.append((event, token)) }
  }

  private func dequeue() -> Event? {
    queueLock.withLock {
      guard !queue.isOuterLifetimeEnded, !queue.events.isEmpty else {
        return nil
      }
      return queue.events.removeFirst().0
    }
  }

  private func drainEvents() {
    // Drain any recursively produced events.
    while let next = dequeue() {
      consume(next)
    }
  }

  private func consume(_ event: Event) {
    reducer(&state, event)
    _ = sink.receive(state)
    stateDidChange.send((state, event))
  }
}

public extension Publisher where Failure == Never {
  func enqueue(to output: FeedbackOutput<Output>) -> Publishers.Enqueue<Self> {
    return Publishers.Enqueue(upstream: self, output: output)
  }
}

public extension Publishers {
  struct Enqueue<Upstream: Publisher>: Publisher where Upstream.Failure == Never {
    public typealias Output = Never
    public typealias Failure = Never
    private let upstream: Upstream
    private let output: FeedbackOutput<Upstream.Output>

    init(upstream: Upstream, output: FeedbackOutput<Upstream.Output>) {
      self.upstream = upstream
      self.output = output
    }

    public func receive<S>(subscriber: S) where S: Subscriber, Failure == S.Failure, Output == S.Input {
      let token = Token()
      self.upstream.handleEvents(
        receiveOutput: { value in
          self.output.consumer.process(value, for: token)
        },
        receiveCancel: {
          self.output.consumer.dequeueAllEvents(for: token)
        }
      )
      .flatMap { _ -> Empty<Never, Never> in
        Empty()
      }
      .receive(subscriber: subscriber)
    }
  }
}
