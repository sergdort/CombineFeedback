import CasePaths
import CombineFeedback
import XCTest

/// The contract of `OnEventMerged`: every matching event runs its effect, the effects run at the
/// same time, none is cancelled, and every output is delivered. Dropping the store cancels the
/// running effects.
final class OnEventMergedTests: XCTestCase {
  private var store: Store<LaneState, LaneEvent>?
  private var observation: StoreObservation?

  override func tearDown() {
    observation = nil
    store = nil
    super.tearDown()
  }

  func test_every_event_runs_while_the_first_effect_is_still_running_and_every_output_arrives() async {
    let probe = EffectProbe(blocking: ["a", "b", "c"])
    let tap = StateTap()
    let started = probe.watch("a.start", "b.start", "c.start")
    started.expectedFulfillmentCount = 3
    start(effect: asyncEffect(probe))
    observation = store?.observe { tap.receive($0) }

    store?.send(event: .setRequest("a"))
    store?.send(event: .setRequest("b"))
    store?.send(event: .setRequest("c"))
    await fulfillment(of: [started], timeout: 1)

    // Release in the order b, c, a, so the order of the outputs is known.
    let b = tap.expect(values: ["b"])
    await probe.release("b")
    await fulfillment(of: [b], timeout: 1)

    let bAndC = tap.expect(values: ["b", "c"])
    await probe.release("c")
    await fulfillment(of: [bAndC], timeout: 1)

    let all = tap.expect(values: ["b", "c", "a"])
    await probe.release("a")
    await fulfillment(of: [all], timeout: 1)
  }

  func test_dropping_the_store_cancels_the_running_effects() async {
    let probe = EffectProbe(blocking: ["a", "b"])
    let sawCancellation = LockedArray<Bool>()
    let started = probe.watch("a.start", "b.start")
    started.expectedFulfillmentCount = 2
    let checked = expectation(description: "both effects checked for cancellation")
    checked.expectedFulfillmentCount = 2
    start(
      effect: OnEventMerged<LaneState, LaneEvent, String?>(\.setRequest) { request async in
        let name = request ?? "nil"
        await probe.run(name)
        sawCancellation.append(Task.isCancelled)
        checked.fulfill()
        return .response(name)
      }
    )
    store?.send(event: .setRequest("a"))
    store?.send(event: .setRequest("b"))
    await fulfillment(of: [started], timeout: 1)

    store = nil
    await probe.release("a")
    await probe.release("b")
    await fulfillment(of: [checked], timeout: 1)
    XCTAssertEqual(sawCancellation.values, [true, true])
  }

  // MARK: Helpers

  private func asyncEffect(_ probe: EffectProbe) -> OnEventMerged<LaneState, LaneEvent, String?> {
    OnEventMerged(\.setRequest) { request async in
      let name = request ?? "nil"
      await probe.run(name)
      return .response(name)
    }
  }

  private func start<Effect: StateMachine>(
    effect: Effect
  ) where Effect.State == LaneState, Effect.Event == LaneEvent {
    store = Store(
      initial: LaneState(),
      machine: Machine<LaneState, LaneEvent> {
        laneReducer
        effect
      }
    )
  }
}
