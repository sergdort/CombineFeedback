import CasePaths
import CombineFeedback
import XCTest

// MARK: - Fixtures

/// The reducer of the lane tests: it stores the request and appends each response.
let laneReducer = Reducer<LaneState, LaneEvent> { state, event in
  switch event {
  case let .setRequest(request):
    state.request = request
  case let .response(value):
    state.values.append(value)
  case .ping:
    break
  }
}

struct LaneState: Equatable, Sendable {
  var request: String?
  var values: [String] = []
}

@CasePathable
enum LaneEvent: Equatable, Sendable {
  case setRequest(String?)
  case response(String)
  case ping
}

/// Records the order of effect starts and ends. An effect named in `blocking` ignores
/// cancellation after it starts: it waits on a continuation-based gate until the test
/// releases it.
final class EffectProbe: @unchecked Sendable {
  private let lock = NSLock()
  private var entries: [String] = []
  private var watchers: [String: XCTestExpectation] = [:]
  private var calls = 0
  private let gates: [String: AsyncGate]

  init(blocking names: [String]) {
    gates = Dictionary(uniqueKeysWithValues: names.map { ($0, AsyncGate()) })
  }

  var log: [String] {
    lock.lock()
    defer { lock.unlock() }
    return entries
  }

  /// Returns an expectation that is fulfilled when one of `entries` is logged.
  /// Register it before the step that can log the entry.
  func watch(_ entries: String...) -> XCTestExpectation {
    let expectation = XCTestExpectation(description: "log entry \(entries)")
    expectation.assertForOverFulfill = false
    lock.lock()
    for entry in entries {
      watchers[entry] = expectation
    }
    lock.unlock()
    return expectation
  }

  func release(_ name: String) async {
    await gates[name]?.open()
  }

  func run(_ name: String) async {
    record("\(name).start")
    // `AsyncGate.wait()` suspends on a continuation, so cancelling the task does not end it.
    await gates[name]?.wait()
    record("\(name).end")
  }

  /// Runs the next effect in the order of calls: "a", then "b", then "c".
  func runNext() async -> String {
    let name = nextName()
    await run(name)
    return name
  }

  private func nextName() -> String {
    lock.lock()
    defer { lock.unlock() }
    calls += 1
    return ["a", "b", "c"][calls - 1]
  }

  private func record(_ entry: String) {
    lock.lock()
    entries.append(entry)
    let watcher = watchers[entry]
    lock.unlock()
    watcher?.fulfill()
  }
}

/// Collects the values of the latest state and signals when they match.
final class StateTap: @unchecked Sendable {
  private let lock = NSLock()
  private var latest: [String] = []
  private var expected: (values: [String], expectation: XCTestExpectation)?
  private var forbidden: (values: Set<String>, expectation: XCTestExpectation)?

  var values: [String] {
    lock.lock()
    defer { lock.unlock() }
    return latest
  }

  func expect(values: [String]) -> XCTestExpectation {
    let expectation = XCTestExpectation(description: "state values \(values)")
    expectation.assertForOverFulfill = false
    lock.lock()
    expected = (values, expectation)
    let alreadyMatches = latest == values
    lock.unlock()
    if alreadyMatches {
      expectation.fulfill()
    }
    return expectation
  }

  /// Returns an inverted expectation that is fulfilled when a state holds one of `values`.
  func forbid(_ values: [String]) -> XCTestExpectation {
    let expectation = XCTestExpectation(description: "state never holds \(values)")
    expectation.isInverted = true
    expectation.assertForOverFulfill = false
    lock.lock()
    forbidden = (Set(values), expectation)
    lock.unlock()
    return expectation
  }

  func receive(_ state: LaneState) {
    lock.lock()
    latest = state.values
    let match = expected.flatMap { $0.values == state.values ? $0.expectation : nil }
    let violation = forbidden.flatMap { forbidden in
      state.values.contains(where: forbidden.values.contains) ? forbidden.expectation : nil
    }
    lock.unlock()
    match?.fulfill()
    violation?.fulfill()
  }
}

/// A sequence that runs one probe effect when it is iterated, then ends.
/// Creating the sequence has no side effect.
struct ProbeSequence: AsyncSequence, Sendable {
  typealias Element = LaneEvent
  typealias Failure = Never

  let probe: EffectProbe
  let name: String

  func makeAsyncIterator() -> Iterator {
    Iterator(probe: probe, name: name)
  }

  struct Iterator: AsyncIteratorProtocol {
    let probe: EffectProbe
    let name: String
    private var isDone = false

    init(probe: EffectProbe, name: String) {
      self.probe = probe
      self.name = name
    }

    mutating func next() async -> LaneEvent? {
      guard !isDone else { return nil }
      isDone = true
      await probe.run(name)
      return .response(name)
    }
  }
}
