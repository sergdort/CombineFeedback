import Foundation
import Combine

// Legacy copy of the Combine bridge that the library deleted. Two existing tests still build
// publishers with it (CombineFeedbackTests, OnChangeConflatedTests). Test-only.
@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
struct TaskPublisher<Output>: Publisher {
  typealias Failure = Never

  let executor: (any TaskExecutor)?
  let work: () async -> Output

  init(executor: (any TaskExecutor)? = nil, work: @escaping () async -> Output) {
    self.executor = executor
    self.work = work
  }

  func receive<S>(subscriber: S) where S: Subscriber, Failure == S.Failure, Output == S.Input {
    let subscription = TaskSubscription(executor: executor, work: work, subscriber: AnySubscriber(subscriber))
    subscriber.receive(subscription: subscription)
    subscription.start()
  }

  final class TaskSubscription: Combine.Subscription, @unchecked Sendable {
    private let lock = NSLock()
    private var isCancelled = false
    private var handle: Task<Void, Never>?
    private let executor: (any TaskExecutor)?
    private let work: () async -> Output
    private let subscriber: AnySubscriber<Output, Never>

    init(executor: (any TaskExecutor)?, work: @escaping () async -> Output, subscriber: AnySubscriber<Output, Never>) {
      self.executor = executor
      self.work = work
      self.subscriber = subscriber
    }

    func start() {
      lock.lock()
      // `start()` runs after `receive(subscription:)`, so a synchronous cancel
      // from the subscriber (or a concurrent cancel from a re-subscribing
      // operator) can land first. Without this guard the task would launch and
      // deliver to an already-cancelled subscriber, re-entering the loop as a
      // stale, already-flushed effect output.
      guard !isCancelled else {
        lock.unlock()
        return
      }
      self.handle = Task(executorPreference: executor) { [self] in
        // A job cancelled before it runs never calls its closure: a newer value replaced it,
        // or the store went away.
        guard !Task.isCancelled else {
          subscriber.receive(completion: .finished)
          return
        }
        let result = await work()
        // `cancel()` cancels this task, so `Task.isCancelled` covers a cancel
        // that arrives while `work()` is suspended. The lock above only closes
        // the cancel-before-`start()` window, which is not reachable here.
        guard !Task.isCancelled else {
          subscriber.receive(completion: .finished)
          return
        }
        _ = subscriber.receive(result)
        subscriber.receive(completion: .finished)
      }
      lock.unlock()
    }

    func request(_ demand: Subscribers.Demand) {}

    func cancel() {
      lock.lock()
      isCancelled = true
      let handle = self.handle
      self.handle = nil
      lock.unlock()
      handle?.cancel()
    }
  }
}
