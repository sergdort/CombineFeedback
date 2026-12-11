import Synchronization

/// Records when an effect starts, when its task is cancelled, and when it ends.
///
/// An effect ignores the cancellation: it waits until the test calls `finish(_:)`. So the test
/// reads the `cancel` entry at the moment the lane cancels the task, and decides itself when the
/// effect answers. The wait is a continuation, so it resumes on the effect executor.
final class CancellationProbe: Sendable {
  private struct State {
    var log: [String] = []
    var finished: Set<String> = []
    var waiting: [String: CheckedContinuation<Void, Never>] = [:]
  }

  private let state = Mutex(State())

  var log: [String] {
    state.withLock { $0.log }
  }

  func run(_ name: String) async {
    record("\(name).start")
    await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        let isFinished = state.withLock { state in
          if state.finished.contains(name) { return true }
          state.waiting[name] = continuation
          return false
        }
        if isFinished { continuation.resume() }
      }
    } onCancel: {
      record("\(name).cancel")
    }
    record("\(name).end")
  }

  /// Lets the effect `name` end. With a `TestEffectExecutor`, it ends in the next `runCurrent()`.
  func finish(_ name: String) {
    state.withLock { state in
      state.finished.insert(name)
      return state.waiting.removeValue(forKey: name)
    }?.resume()
  }

  private func record(_ entry: String) {
    state.withLock { $0.log.append(entry) }
  }
}
