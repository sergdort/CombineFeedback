import CasePaths
import CombineFeedback
import CombineFeedbackTest
import XCTest

/// The contract of `OnChangeConflated`: one effect at a time. A running effect is never
/// cancelled by a new value, and its output is delivered. While it runs, only the newest
/// value waits; it starts when the running effect ends. Dropping the store cancels the running
/// effect and drops the waiting value.
///
/// Effects "a", "b", and "c" wait on gates that the test opens. A check that an effect never
/// starts uses an inverted expectation. The window only decides how soon a broken lane is
/// caught; a correct lane never starts the effect, so the window cannot make a good run fail.
final class OnChangeConflatedTests: XCTestCase {
  private static let window: TimeInterval = 0.2

  private var store: Store<LaneState, LaneEvent>?
  private var observation: StoreObservation?

  override func tearDown() {
    observation = nil
    store = nil
    super.tearDown()
  }

  func test_a_new_value_waits_for_the_running_effect_and_both_outputs_are_delivered() async {
    let probe = EffectProbe(blocking: ["a", "b"])
    let tap = StateTap()
    let aStarted = probe.watch("a.start")
    start(initial: LaneState(request: "a"), effect: asyncEffect(probe))
    observation = store?.observe { tap.receive($0) }
    await fulfillment(of: [aStarted], timeout: 1)

    let bStartedEarly = probe.watch("b.start")
    bStartedEarly.isInverted = true
    store?.send(event: .setRequest("b"))
    await fulfillment(of: [bStartedEarly], timeout: Self.window)

    let bStarted = probe.watch("b.start")
    let aDelivered = tap.expect(values: ["a"])
    await probe.release("a")
    await fulfillment(of: [aDelivered, bStarted], timeout: 1)

    let bDelivered = tap.expect(values: ["a", "b"])
    await probe.release("b")
    await fulfillment(of: [bDelivered], timeout: 1)
    XCTAssertEqual(probe.log, ["a.start", "a.end", "b.start", "b.end"])
  }

  func test_only_the_newest_waiting_value_runs() async {
    let probe = EffectProbe(blocking: ["a", "b", "c"])
    let tap = StateTap()
    let aStarted = probe.watch("a.start")
    start(initial: LaneState(request: "a"), effect: asyncEffect(probe))
    observation = store?.observe { tap.receive($0) }
    await fulfillment(of: [aStarted], timeout: 1)

    store?.send(event: .setRequest("b"))
    store?.send(event: .setRequest("c"))

    let cStarted = probe.watch("c.start")
    await probe.release("a")
    await fulfillment(of: [cStarted], timeout: 1)

    let cDelivered = tap.expect(values: ["a", "c"])
    await probe.release("c")
    await fulfillment(of: [cDelivered], timeout: 1)
    XCTAssertEqual(probe.log, ["a.start", "a.end", "c.start", "c.end"], "a replaced waiting value must never run")
  }

  func test_nil_clears_the_waiting_value_without_cancelling_the_running_effect() async {
    let probe = EffectProbe(blocking: ["a", "b"])
    let tap = StateTap()
    let aStarted = probe.watch("a.start")
    start(initial: LaneState(request: "a"), effect: asyncEffect(probe))
    observation = store?.observe { tap.receive($0) }
    await fulfillment(of: [aStarted], timeout: 1)

    store?.send(event: .setRequest("b"))
    store?.send(event: .setRequest(nil))

    let aDelivered = tap.expect(values: ["a"])
    let bStarted = probe.watch("b.start")
    bStarted.isInverted = true
    await probe.release("a")
    await fulfillment(of: [aDelivered], timeout: 1)
    await fulfillment(of: [bStarted], timeout: Self.window)
    XCTAssertEqual(probe.log, ["a.start", "a.end"])
  }

  func test_dropping_the_store_drops_the_waiting_value() async {
    let probe = EffectProbe(blocking: ["a", "b"])
    let aStarted = probe.watch("a.start")
    start(initial: LaneState(request: "a"), effect: asyncEffect(probe))
    await fulfillment(of: [aStarted], timeout: 1)

    store?.send(event: .setRequest("b"))
    store = nil

    let bStarted = probe.watch("b.start")
    bStarted.isInverted = true
    await probe.release("a")
    await fulfillment(of: [bStarted], timeout: Self.window)
    XCTAssertFalse(probe.log.contains("b.start"))
  }

  func test_dropping_the_store_cancels_the_running_effect() async {
    let probe = EffectProbe(blocking: ["a"])
    let sawCancellation = LockedArray<Bool>()
    let aStarted = probe.watch("a.start")
    let aChecked = expectation(description: "a checked for cancellation")
    start(
      initial: LaneState(request: "a"),
      effect: OnChangeConflated<LaneState, LaneEvent, String>(of: \.request) { request async in
        await probe.run(request)
        sawCancellation.append(Task.isCancelled)
        aChecked.fulfill()
        return .response(request)
      }
    )
    await fulfillment(of: [aStarted], timeout: 1)

    store = nil
    await probe.release("a")
    await fulfillment(of: [aChecked], timeout: 1)
    XCTAssertEqual(sawCancellation.values, [true])
  }

  /// The lane drops a value only while an effect runs. When each effect ends before the next
  /// value arrives, every value runs.
  @MainActor
  func test_effects_that_end_before_the_next_value_run_every_value_in_order() {
    let store = TestStore(
      initial: LaneState(request: "a"),
      machine: Machine<LaneState, LaneEvent> {
        laneReducer
        OnChangeConflated<LaneState, LaneEvent, String>(of: \.request) { request async in
          .response(request)
        }
      }
    )
    store.effects.runCurrent()

    store.send(.setRequest("b"))
    store.effects.runCurrent()
    store.send(.setRequest("c"))
    store.effects.runCurrent()

    XCTAssertEqual(store.state.values, ["a", "b", "c"])
  }

  /// "b" ends at once and sends `setRequest("c")`, so the lane receives "c" while the "b" run is
  /// still the running effect. The lane must start "c" when "b" ends, and must not lose it.
  func test_an_effect_whose_output_changes_the_value_starts_the_next_effect() async {
    let probe = EffectProbe(blocking: ["a", "c"])
    let tap = StateTap()
    let aStarted = probe.watch("a.start")
    let cStarted = probe.watch("c.start")
    start(
      initial: LaneState(request: "a"),
      effect: OnChangeConflated<LaneState, LaneEvent, String>(of: \.request) { request async in
        if request == "b" {
          return .setRequest("c")
        }
        await probe.run(request)
        return .response(request)
      }
    )
    observation = store?.observe { tap.receive($0) }
    await fulfillment(of: [aStarted], timeout: 1)

    store?.send(event: .setRequest("b"))
    await probe.release("a")
    await fulfillment(of: [cStarted], timeout: 1)

    let cDelivered = tap.expect(values: ["a", "c"])
    await probe.release("c")
    await fulfillment(of: [cDelivered], timeout: 1)
  }

  // MARK: Helpers

  private func asyncEffect(_ probe: EffectProbe) -> OnChangeConflated<LaneState, LaneEvent, String> {
    OnChangeConflated(of: \.request) { request async in
      await probe.run(request)
      return .response(request)
    }
  }

  private func start<Effect: StateMachine>(
    initial: LaneState,
    effect: Effect
  ) where Effect.State == LaneState, Effect.Event == LaneEvent {
    store = Store(
      initial: initial,
      machine: Machine<LaneState, LaneEvent> {
        laneReducer
        effect
      }
    )
  }
}
