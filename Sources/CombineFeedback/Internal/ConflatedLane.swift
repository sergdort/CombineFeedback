import Combine
import Foundation

/// Starts one effect at a time and keeps only the newest value that arrives while it runs.
///
/// Each run has a generation number. A completion from an older generation is ignored, so an
/// effect that ends synchronously, inside `run`, cannot be mistaken for the one that follows it.
final class ConflatedLane<Value>: Cancellable, @unchecked Sendable {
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
