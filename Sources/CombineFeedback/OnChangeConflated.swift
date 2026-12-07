import Combine
import Foundation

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
    self.init(of: projection, output: { value, _ in effect(value) })
  }

  public init<Effect: Publisher>(
    of projection: @escaping (State) -> Value?,
    _ effect: @escaping (Value) -> Effect
  ) where Value: Equatable, Effect.Output == Event, Effect.Failure == Never {
    self.init(of: projection, output: { value, _ in effect(value) })
  }

  /// Builds the effect with the loop's output, so an async effect can start on the store's
  /// effect executor.
  init<Effect: Publisher>(
    of projection: @escaping (State) -> Value,
    output makeEffect: @escaping (Value, FeedbackOutput<Event>) -> Effect
  ) where Value: Equatable, Effect.Output == Event, Effect.Failure == Never {
    self.feedback = Feedback { input, output in
      ConflatedLane<Value>(
        values: input.changes(of: projection).map(Optional.some).eraseToAnyPublisher(),
        effect: { makeEffect($0, output).enqueue(to: output).eraseToAnyPublisher() }
      )
    }
  }

  init<Effect: Publisher>(
    of projection: @escaping (State) -> Value?,
    output makeEffect: @escaping (Value, FeedbackOutput<Event>) -> Effect
  ) where Value: Equatable, Effect.Output == Event, Effect.Failure == Never {
    self.feedback = Feedback { input, output in
      ConflatedLane<Value>(
        values: input.changes(of: projection),
        effect: { makeEffect($0, output).enqueue(to: output).eraseToAnyPublisher() }
      )
    }
  }

  /// One task at a time: a new value waits for the running task, and only the newest value
  /// waits. See ``OnChangeConflated``.
  @available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
  public init(
    of projection: @escaping (State) -> Value,
    _ effect: @escaping (Value) async -> Event
  ) where Value: Equatable {
    self.init(of: projection, output: { value, output in
      TaskPublisher(executor: output.effectExecutor) { await effect(value) }
    })
  }

  /// One task at a time: a new value waits for the running task, and only the newest value
  /// waits. `nil` clears the waiting value. See ``OnChangeConflated``.
  @available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
  public init(
    of projection: @escaping (State) -> Value?,
    _ effect: @escaping (Value) async -> Event
  ) where Value: Equatable {
    self.init(of: projection, output: { value, output in
      TaskPublisher(executor: output.effectExecutor) { await effect(value) }
    })
  }

  public func _resolve() -> ResolvedMachine<State, Event> {
    feedback._resolve()
  }
}

/// Starts one effect at a time and keeps only the newest value that arrives while it runs.
///
/// Each run has a generation number. A completion from an older generation is ignored, so an
/// effect that ends synchronously, inside `run`, cannot be mistaken for the one that follows it.
private final class ConflatedLane<Value>: Cancellable, @unchecked Sendable {
  private enum Waiting {
    case none
    case value(Value)
  }

  private let lock = NSLock()
  private let effect: (Value) -> AnyPublisher<Never, Never>
  private var upstream: AnyCancellable?
  private var running: AnyCancellable?
  private var isRunning = false
  private var waiting = Waiting.none
  private var generation = 0
  private var isCancelled = false

  init(values: AnyPublisher<Value?, Never>, effect: @escaping (Value) -> AnyPublisher<Never, Never>) {
    self.effect = effect
    let subscription = values.sink { [weak self] value in
      self?.receive(value)
    }
    lock.lock()
    upstream = subscription
    lock.unlock()
  }

  func cancel() {
    lock.lock()
    isCancelled = true
    waiting = .none
    let upstream = self.upstream
    let running = self.running
    self.upstream = nil
    self.running = nil
    lock.unlock()
    upstream?.cancel()
    running?.cancel()
  }

  private func receive(_ value: Value?) {
    lock.lock()
    guard !isCancelled else {
      lock.unlock()
      return
    }
    guard let value else {
      waiting = .none
      lock.unlock()
      return
    }
    guard !isRunning else {
      waiting = .value(value)
      lock.unlock()
      return
    }
    isRunning = true
    let id = nextGeneration()
    lock.unlock()
    run(value, id: id)
  }

  /// Call with `lock` held, in the same section that starts the run, so a run never has an
  /// earlier id than the run it follows.
  private func nextGeneration() -> Int {
    generation += 1
    return generation
  }

  private func run(_ value: Value, id: Int) {
    let subscription = effect(value).sink(
      receiveCompletion: { [weak self] _ in self?.finish(id) },
      receiveValue: { _ in }
    )

    lock.lock()
    if isCancelled {
      lock.unlock()
      subscription.cancel()
      return
    }
    // The effect may have ended inside `sink`. Keep the subscription only while it is the
    // running one.
    if generation == id, isRunning {
      running = subscription
    }
    lock.unlock()
  }

  private func finish(_ id: Int) {
    lock.lock()
    guard !isCancelled, id == generation else {
      lock.unlock()
      return
    }
    running = nil
    guard case let .value(next) = waiting else {
      isRunning = false
      lock.unlock()
      return
    }
    waiting = .none
    let nextID = nextGeneration()
    lock.unlock()
    run(next, id: nextID)
  }
}
