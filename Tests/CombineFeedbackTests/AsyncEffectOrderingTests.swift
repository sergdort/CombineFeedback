import CasePaths
import Combine
@testable import CombineFeedback
import XCTest

/// The contract of the async `OnChange` and `OnEvent` lanes: they are latest-wins. On a new
/// value the previous effect is cancelled, its output is dropped, and the new effect starts
/// at once. The lane never waits for the old effect to end. Swift task cancellation is
/// cooperative, so these tests use an effect "a" that ignores cancellation until the test
/// opens its gate. The new effect must start and deliver while "a" still runs.
///
/// A check that the old output never arrives uses an inverted expectation. The window only
/// decides how soon a broken lane is caught. A correct lane never delivers the old output,
/// so the window cannot make a good run fail.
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

  func test_onChange_async_starts_the_new_effect_while_the_old_one_ignores_cancellation() async {
    let probe = EffectProbe(blocking: ["a"])
    await assertNewEffectStartsWhileOldOneRuns(
      probe: probe,
      initial: LaneState(request: "a"),
      effect: OnChange<LaneState, LaneEvent, String>(of: \.request) { request async in
        await probe.run(request)
        return .response(request)
      }
    )
  }

  func test_onChange_async_with_nonOptional_projection_starts_the_new_effect_while_the_old_one_ignores_cancellation() async {
    let probe = EffectProbe(blocking: ["a"])
    await assertNewEffectStartsWhileOldOneRuns(
      probe: probe,
      initial: LaneState(request: "a"),
      effect: OnChange<LaneState, LaneEvent, String>(of: { $0.request ?? "none" }) { request async in
        await probe.run(request)
        return .response(request)
      }
    )
  }

  func test_onChange_asyncSequence_starts_the_new_iteration_while_the_old_one_ignores_cancellation() async throws {
    guard #available(iOS 18.0, macOS 15.0, tvOS 18.0, watchOS 11.0, *) else {
      throw XCTSkip("Typed AsyncSequence.Failure is unavailable on this OS")
    }

    let probe = EffectProbe(blocking: ["a"])
    await assertNewEffectStartsWhileOldOneRuns(
      probe: probe,
      initial: LaneState(request: "a"),
      effect: OnChange<LaneState, LaneEvent, String>(of: \.request) { request in
        ProbeSequence(probe: probe, name: request)
      }
    )
  }

  func test_onChange_asyncSequence_with_nonOptional_projection_starts_the_new_iteration_while_the_old_one_ignores_cancellation() async throws {
    guard #available(iOS 18.0, macOS 15.0, tvOS 18.0, watchOS 11.0, *) else {
      throw XCTSkip("Typed AsyncSequence.Failure is unavailable on this OS")
    }

    let probe = EffectProbe(blocking: ["a"])
    await assertNewEffectStartsWhileOldOneRuns(
      probe: probe,
      initial: LaneState(request: "a"),
      effect: OnChange<LaneState, LaneEvent, String>(of: { $0.request ?? "none" }) { request in
        ProbeSequence(probe: probe, name: request)
      }
    )
  }

  func test_onChange_async_delivers_only_the_latest_of_two_quick_changes() async {
    let probe = EffectProbe(blocking: ["a", "b"])
    await assertOnlyTheLatestOfQuickChangesIsDelivered(
      probe: probe,
      initial: LaneState(request: "a"),
      effect: OnChange<LaneState, LaneEvent, String>(of: \.request) { request async in
        await probe.run(request)
        return .response(request)
      }
    )
  }

  func test_onChange_asyncSequence_delivers_only_the_latest_of_two_quick_changes() async throws {
    guard #available(iOS 18.0, macOS 15.0, tvOS 18.0, watchOS 11.0, *) else {
      throw XCTSkip("Typed AsyncSequence.Failure is unavailable on this OS")
    }

    let probe = EffectProbe(blocking: ["a", "b"])
    await assertOnlyTheLatestOfQuickChangesIsDelivered(
      probe: probe,
      initial: LaneState(request: "a"),
      effect: OnChange<LaneState, LaneEvent, String>(of: \.request) { request in
        ProbeSequence(probe: probe, name: request)
      }
    )
  }

  func test_onChange_async_drops_the_output_of_every_replaced_effect_that_ignores_cancellation() async {
    // "a" and "b" both ignore cancellation. "c" starts and delivers while both still run.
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
    await fulfillment(of: [bStarted], timeout: 1)

    let cStarted = probe.watch("c.start")
    let cDelivered = tap.expect(values: ["c"])
    input.send(.setRequest("c"))
    await fulfillment(of: [cStarted, cDelivered], timeout: 1)
    XCTAssertEqual(probe.log, ["a.start", "b.start", "c.start", "c.end"])

    let oldOutput = tap.forbid(["a", "b"])
    let oldEffectsEnded = probe.watch("a.end", "b.end")
    oldEffectsEnded.expectedFulfillmentCount = 2
    await probe.release("a")
    await probe.release("b")
    await fulfillment(of: [oldEffectsEnded], timeout: 1)
    await fulfillment(of: [oldOutput], timeout: Self.window)

    XCTAssertEqual(tap.values, ["c"], "the output of a cancelled effect must not be delivered")
  }

  // MARK: OnEvent

  func test_onEvent_async_starts_the_new_effect_while_the_old_one_ignores_cancellation() async {
    let probe = EffectProbe(blocking: ["a"])
    await assertNewEffectStartsWhileOldOneRuns(
      probe: probe,
      firstEvent: .setRequest("a"),
      effect: OnEvent<LaneState, LaneEvent, String?>(\.setRequest) { request async in
        let name = request ?? "nil"
        await probe.run(name)
        return .response(name)
      }
    )
  }

  func test_onEvent_async_without_payload_starts_the_new_effect_while_the_old_one_ignores_cancellation() async {
    let probe = EffectProbe(blocking: ["a"])
    await assertNewEffectStartsWhileOldOneRuns(
      probe: probe,
      firstEvent: .ping,
      secondEvent: .ping,
      effect: OnEvent<LaneState, LaneEvent, Void>(\.ping) { () async in
        let name = await probe.runNext()
        return .response(name)
      }
    )
  }

  func test_onEvent_asyncSequence_starts_the_new_iteration_while_the_old_one_ignores_cancellation() async throws {
    guard #available(iOS 18.0, macOS 15.0, tvOS 18.0, watchOS 11.0, *) else {
      throw XCTSkip("Typed AsyncSequence.Failure is unavailable on this OS")
    }

    let probe = EffectProbe(blocking: ["a"])
    await assertNewEffectStartsWhileOldOneRuns(
      probe: probe,
      firstEvent: .setRequest("a"),
      effect: OnEvent<LaneState, LaneEvent, String?>(\.setRequest) { request in
        ProbeSequence(probe: probe, name: request ?? "nil")
      }
    )
  }

  func test_onEvent_async_delivers_only_the_latest_of_two_quick_events() async {
    let probe = EffectProbe(blocking: ["a", "b"])
    await assertOnlyTheLatestOfQuickChangesIsDelivered(
      probe: probe,
      firstEvent: .setRequest("a"),
      effect: OnEvent<LaneState, LaneEvent, String?>(\.setRequest) { request async in
        let name = request ?? "nil"
        await probe.run(name)
        return .response(name)
      }
    )
  }

  func test_onEvent_asyncSequence_delivers_only_the_latest_of_two_quick_events() async throws {
    guard #available(iOS 18.0, macOS 15.0, tvOS 18.0, watchOS 11.0, *) else {
      throw XCTSkip("Typed AsyncSequence.Failure is unavailable on this OS")
    }

    let probe = EffectProbe(blocking: ["a", "b"])
    await assertOnlyTheLatestOfQuickChangesIsDelivered(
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
  /// starts and delivers while "a" is still blocked. When "a" ends later, its output is
  /// dropped.
  private func assertNewEffectStartsWhileOldOneRuns<Effect: StateMachine>(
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

    // "a" is still blocked here. A lane that waits for it would never start "b".
    let bStarted = probe.watch("b.start")
    let bDelivered = tap.expect(values: ["b"])
    input.send(secondEvent)
    await fulfillment(of: [bStarted, bDelivered], timeout: 1)
    XCTAssertEqual(
      probe.log, ["a.start", "b.start", "b.end"],
      "the new effect must start and end while the old effect still runs",
      file: file, line: line
    )

    await assertOldOutputIsDropped(probe: probe, tap: tap, file: file, line: line)
  }

  /// "a" and "b" ignore cancellation. "b" and "c" arrive one after the other. "c" starts
  /// while "a" still runs, and only its output is delivered. "b" may or may not start
  /// before "c" replaces it; either way it never delivers.
  private func assertOnlyTheLatestOfQuickChangesIsDelivered<Effect: StateMachine>(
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

    let cStarted = probe.watch("c.start")
    let cDelivered = tap.expect(values: ["c"])
    input.send(.setRequest("b"))
    input.send(.setRequest("c"))
    await fulfillment(of: [cStarted, cDelivered], timeout: 1)
    XCTAssertFalse(
      probe.log.contains("a.end"),
      "the new effect must not wait for the old effect to end",
      file: file, line: line
    )

    await assertOldOutputIsDropped(probe: probe, tap: tap, also: "b", file: file, line: line)
    XCTAssertEqual(tap.values, ["c"], "a replaced effect must not deliver", file: file, line: line)
  }

  /// Opens the gate of "a" (and of `other`), waits until "a" has ended, and checks that no
  /// output of these effects reaches the reducer.
  private func assertOldOutputIsDropped(
    probe: EffectProbe,
    tap: StateTap,
    also other: String? = nil,
    file: StaticString,
    line: UInt
  ) async {
    let expected = tap.values
    let oldOutput = tap.forbid(["a"] + (other.map { [$0] } ?? []))
    let aEnded = probe.watch("a.end")
    await probe.release("a")
    if let other {
      await probe.release(other)
    }
    await fulfillment(of: [aEnded], timeout: 1)
    await fulfillment(of: [oldOutput], timeout: Self.window)
    XCTAssertEqual(
      tap.values, expected,
      "the output of a cancelled effect must not be delivered",
      file: file, line: line
    )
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
private final class StateTap: @unchecked Sendable {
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
