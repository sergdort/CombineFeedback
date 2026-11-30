import CasePaths
import Combine
@testable import CombineFeedback
import XCTest

/// The contract of the async `OnChange` and `OnEvent` lanes: on a new value the previous
/// effect is cancelled, and the new effect's work starts only after the previous effect
/// has ended. Swift task cancellation is cooperative, so these tests use an effect "a"
/// that ignores cancellation until the test opens its gate.
///
/// A wait that must not end early (the new effect must not start while "a" runs) uses an
/// inverted expectation. The window only decides how soon a broken lane is caught. A
/// correct lane never starts early, so the window cannot make a good run fail.
@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
final class AsyncEffectOrderingTests: XCTestCase {
  private let input = PassthroughSubject<LaneEvent, Never>()
  private var cancellable: AnyCancellable?

  override func tearDown() {
    cancellable?.cancel()
    cancellable = nil
    super.tearDown()
  }

  // MARK: OnChange

  func test_onChange_async_waits_for_the_previous_effect_to_end() async {
    let probe = EffectProbe(blocking: ["a"])
    await assertSecondEffectWaitsForFirst(
      probe: probe,
      initial: LaneState(request: "a"),
      effect: OnChange<LaneState, LaneEvent, String>(of: \.request) { request async in
        await probe.run(request)
        return .response(request)
      }
    )
  }

  func test_onChange_async_with_nonOptional_projection_waits_for_the_previous_effect_to_end() async {
    let probe = EffectProbe(blocking: ["a"])
    await assertSecondEffectWaitsForFirst(
      probe: probe,
      initial: LaneState(request: "a"),
      effect: OnChange<LaneState, LaneEvent, String>(of: { $0.request ?? "none" }) { request async in
        await probe.run(request)
        return .response(request)
      }
    )
  }

  func test_onChange_asyncSequence_waits_for_the_previous_iteration_to_end() async throws {
    guard #available(iOS 18.0, macOS 15.0, tvOS 18.0, watchOS 11.0, *) else {
      throw XCTSkip("Typed AsyncSequence.Failure is unavailable on this OS")
    }

    let probe = EffectProbe(blocking: ["a"])
    await assertSecondEffectWaitsForFirst(
      probe: probe,
      initial: LaneState(request: "a"),
      effect: OnChange<LaneState, LaneEvent, String>(of: \.request) { request in
        ProbeSequence(probe: probe, name: request)
      }
    )
  }

  func test_onChange_asyncSequence_with_nonOptional_projection_waits_for_the_previous_iteration_to_end() async throws {
    guard #available(iOS 18.0, macOS 15.0, tvOS 18.0, watchOS 11.0, *) else {
      throw XCTSkip("Typed AsyncSequence.Failure is unavailable on this OS")
    }

    let probe = EffectProbe(blocking: ["a"])
    await assertSecondEffectWaitsForFirst(
      probe: probe,
      initial: LaneState(request: "a"),
      effect: OnChange<LaneState, LaneEvent, String>(of: { $0.request ?? "none" }) { request in
        ProbeSequence(probe: probe, name: request)
      }
    )
  }

  func test_onChange_async_skips_an_effect_that_was_superseded_while_it_waited() async {
    let probe = EffectProbe(blocking: ["a"])
    await assertSupersededEffectNeverRuns(
      probe: probe,
      initial: LaneState(request: "a"),
      effect: OnChange<LaneState, LaneEvent, String>(of: \.request) { request async in
        await probe.run(request)
        return .response(request)
      }
    )
  }

  func test_onChange_asyncSequence_skips_an_iteration_that_was_superseded_while_it_waited() async throws {
    guard #available(iOS 18.0, macOS 15.0, tvOS 18.0, watchOS 11.0, *) else {
      throw XCTSkip("Typed AsyncSequence.Failure is unavailable on this OS")
    }

    let probe = EffectProbe(blocking: ["a"])
    await assertSupersededEffectNeverRuns(
      probe: probe,
      initial: LaneState(request: "a"),
      effect: OnChange<LaneState, LaneEvent, String>(of: \.request) { request in
        ProbeSequence(probe: probe, name: request)
      }
    )
  }

  func test_onChange_async_waits_for_an_effect_that_started_and_ignores_cancellation() async {
    // "a" ends, so "b" starts and ignores its cancellation. "c" must wait for "b".
    let probe = EffectProbe(blocking: ["a", "b"])
    let tap = StateTap()
    let aStarted = probe.watch("a.start")
    cancellable = makeSystem(
      initial: LaneState(request: "a"),
      effect: OnChange<LaneState, LaneEvent, String>(of: \.request) { request async in
        await probe.run(request)
        return .response(request)
      }
    ).sink { tap.receive($0) }
    await fulfillment(of: [aStarted], timeout: 1)

    let bStarted = probe.watch("b.start")
    input.send(.setRequest("b"))
    await probe.release("a")
    await fulfillment(of: [bStarted], timeout: 1)

    let cMustWait = probe.watch("c.start", inverted: true)
    let finished = tap.expect(values: ["c"])
    input.send(.setRequest("c"))
    await fulfillment(of: [cMustWait], timeout: Self.window)
    probe.unwatch("c.start")

    await probe.release("b")
    await fulfillment(of: [finished], timeout: 1)

    XCTAssertEqual(
      probe.log,
      ["a.start", "a.end", "b.start", "b.end", "c.start", "c.end"]
    )
    XCTAssertEqual(tap.values, ["c"], "the output of a cancelled effect must not be delivered")
  }

  // MARK: OnEvent

  func test_onEvent_async_waits_for_the_previous_effect_to_end() async {
    let probe = EffectProbe(blocking: ["a"])
    await assertSecondEffectWaitsForFirst(
      probe: probe,
      firstEvent: .setRequest("a"),
      effect: OnEvent<LaneState, LaneEvent, String?>(\.setRequest) { request async in
        let name = request ?? "nil"
        await probe.run(name)
        return .response(name)
      }
    )
  }

  func test_onEvent_async_without_payload_waits_for_the_previous_effect_to_end() async {
    let probe = EffectProbe(blocking: ["a"])
    await assertSecondEffectWaitsForFirst(
      probe: probe,
      firstEvent: .ping,
      secondEvent: .ping,
      effect: OnEvent<LaneState, LaneEvent, Void>(\.ping) { () async in
        let name = await probe.runNext()
        return .response(name)
      }
    )
  }

  func test_onEvent_asyncSequence_waits_for_the_previous_iteration_to_end() async throws {
    guard #available(iOS 18.0, macOS 15.0, tvOS 18.0, watchOS 11.0, *) else {
      throw XCTSkip("Typed AsyncSequence.Failure is unavailable on this OS")
    }

    let probe = EffectProbe(blocking: ["a"])
    await assertSecondEffectWaitsForFirst(
      probe: probe,
      firstEvent: .setRequest("a"),
      effect: OnEvent<LaneState, LaneEvent, String?>(\.setRequest) { request in
        ProbeSequence(probe: probe, name: request ?? "nil")
      }
    )
  }

  func test_onEvent_async_skips_an_effect_that_was_superseded_while_it_waited() async {
    let probe = EffectProbe(blocking: ["a"])
    await assertSupersededEffectNeverRuns(
      probe: probe,
      firstEvent: .setRequest("a"),
      effect: OnEvent<LaneState, LaneEvent, String?>(\.setRequest) { request async in
        let name = request ?? "nil"
        await probe.run(name)
        return .response(name)
      }
    )
  }

  func test_onEvent_asyncSequence_skips_an_iteration_that_was_superseded_while_it_waited() async throws {
    guard #available(iOS 18.0, macOS 15.0, tvOS 18.0, watchOS 11.0, *) else {
      throw XCTSkip("Typed AsyncSequence.Failure is unavailable on this OS")
    }

    let probe = EffectProbe(blocking: ["a"])
    await assertSupersededEffectNeverRuns(
      probe: probe,
      firstEvent: .setRequest("a"),
      effect: OnEvent<LaneState, LaneEvent, String?>(\.setRequest) { request in
        ProbeSequence(probe: probe, name: request ?? "nil")
      }
    )
  }

  // MARK: Scenarios

  private static let window: TimeInterval = 0.2

  /// "a" runs and ignores cancellation. A second trigger cancels it. The second effect "b"
  /// must not start until "a" has ended, and only its output is delivered.
  private func assertSecondEffectWaitsForFirst<Effect: StateMachine>(
    probe: EffectProbe,
    initial: LaneState = LaneState(),
    firstEvent: LaneEvent? = nil,
    secondEvent: LaneEvent = .setRequest("b"),
    effect: Effect,
    file: StaticString = #filePath,
    line: UInt = #line
  ) async where Effect.State == LaneState, Effect.Event == LaneEvent {
    let tap = StateTap()
    let aStarted = probe.watch("a.start")
    cancellable = makeSystem(initial: initial, effect: effect).sink { tap.receive($0) }
    if let firstEvent {
      input.send(firstEvent)
    }
    await fulfillment(of: [aStarted], timeout: 1)

    let bMustWait = probe.watch("b.start", inverted: true)
    let finished = tap.expect(values: ["b"])
    input.send(secondEvent)
    await fulfillment(of: [bMustWait], timeout: Self.window)
    probe.unwatch("b.start")

    await probe.release("a")
    await fulfillment(of: [finished], timeout: 1)

    XCTAssertEqual(
      probe.log, ["a.start", "a.end", "b.start", "b.end"],
      "the second effect must start after the first effect has ended",
      file: file, line: line
    )
    XCTAssertEqual(
      tap.values, ["b"],
      "the output of a cancelled effect must not be delivered",
      file: file, line: line
    )
  }

  /// "a" runs and ignores cancellation. "b" arrives, and "c" arrives while "b" waits.
  /// "b" must never run. "c" runs after "a" has ended.
  private func assertSupersededEffectNeverRuns<Effect: StateMachine>(
    probe: EffectProbe,
    initial: LaneState = LaneState(),
    firstEvent: LaneEvent? = nil,
    effect: Effect,
    file: StaticString = #filePath,
    line: UInt = #line
  ) async where Effect.State == LaneState, Effect.Event == LaneEvent {
    let tap = StateTap()
    let aStarted = probe.watch("a.start")
    cancellable = makeSystem(initial: initial, effect: effect).sink { tap.receive($0) }
    if let firstEvent {
      input.send(firstEvent)
    }
    await fulfillment(of: [aStarted], timeout: 1)

    let nothingElseMayStart = probe.watch("b.start", "c.start", inverted: true)
    let finished = tap.expect(values: ["c"])
    input.send(.setRequest("b"))
    input.send(.setRequest("c"))
    await fulfillment(of: [nothingElseMayStart], timeout: Self.window)
    probe.unwatch("b.start", "c.start")

    await probe.release("a")
    await fulfillment(of: [finished], timeout: 1)

    XCTAssertEqual(
      probe.log, ["a.start", "a.end", "c.start", "c.end"],
      "b was cancelled while it waited, so its work must not run",
      file: file, line: line
    )
    XCTAssertEqual(tap.values, ["c"], file: file, line: line)
  }

  private func makeSystem<Effect: StateMachine>(
    initial: LaneState,
    effect: Effect
  ) -> AnyPublisher<LaneState, Never> where Effect.State == LaneState, Effect.Event == LaneEvent {
    let input = self.input
    return Publishers.system(
      initial: initial,
      machine: Machine<LaneState, LaneEvent> {
        Reducer { (state: inout LaneState, event: LaneEvent) in
          switch event {
          case let .setRequest(request):
            state.request = request
          case let .response(value):
            state.values.append(value)
          case .ping:
            break
          }
        }

        Feedback<LaneState, LaneEvent>.custom { _, output in
          input.enqueue(to: output)
        }

        effect
      }
    )
  }
}

// MARK: - Fixtures

private struct LaneState: Equatable {
  var request: String?
  var values: [String] = []
}

@CasePathable
private enum LaneEvent: Equatable, Sendable {
  case setRequest(String?)
  case response(String)
  case ping
}

/// Records the order of effect starts and ends. An effect named in `blocking` ignores
/// cancellation after it starts: it waits on a continuation-based gate until the test
/// releases it.
@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
private final class EffectProbe: @unchecked Sendable {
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
  func watch(_ entries: String..., inverted: Bool = false) -> XCTestExpectation {
    let expectation = XCTestExpectation(description: "log entry \(entries)")
    expectation.isInverted = inverted
    expectation.assertForOverFulfill = false
    lock.lock()
    for entry in entries {
      watchers[entry] = expectation
    }
    lock.unlock()
    return expectation
  }

  /// Stops fulfilling the expectation after the test has waited on it.
  func unwatch(_ entries: String...) {
    lock.lock()
    for entry in entries {
      watchers[entry] = nil
    }
    lock.unlock()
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
private final class StateTap: @unchecked Sendable {
  private let lock = NSLock()
  private var latest: [String] = []
  private var expected: (values: [String], expectation: XCTestExpectation)?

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

  func receive(_ state: LaneState) {
    lock.lock()
    latest = state.values
    let match = expected.flatMap { $0.values == state.values ? $0.expectation : nil }
    lock.unlock()
    match?.fulfill()
  }
}

/// A sequence that runs one probe effect when it is iterated, then ends.
/// Creating the sequence has no side effect.
@available(iOS 18.0, macOS 15.0, tvOS 18.0, watchOS 11.0, *)
private struct ProbeSequence: AsyncSequence, Sendable {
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
