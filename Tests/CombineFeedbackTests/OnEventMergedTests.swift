import CasePaths
import CombineFeedback
import CombineFeedbackTest
import XCTest

/// The contract of `OnEventMerged`: every matching event runs its effect, the effects run at the
/// same time, none is cancelled, and every output is delivered. Dropping the store cancels the
/// running effects.
///
/// An effect waits until the test calls `probe.finish(_:)`. The effects run on a
/// `TestEffectExecutor`, so each check reads the log after `runCurrent()` and waits for no time.
@MainActor
final class OnEventMergedTests: XCTestCase {
  func test_every_event_runs_while_the_first_effect_is_still_running_and_every_output_arrives() {
    let probe = EffectProbe()
    let store = makeStore(effect: asyncEffect(probe))

    store.send(.setRequest("a"))
    store.send(.setRequest("b"))
    store.send(.setRequest("c"))
    store.effects.runCurrent()
    XCTAssertEqual(probe.log, ["a.start", "b.start", "c.start"])

    // The effects end in the order b, c, a, so the order of the outputs is known.
    probe.finish("b")
    store.effects.runCurrent()
    XCTAssertEqual(store.state.values, ["b"])

    probe.finish("c")
    store.effects.runCurrent()
    XCTAssertEqual(store.state.values, ["b", "c"])

    probe.finish("a")
    store.effects.runCurrent()
    XCTAssertEqual(store.state.values, ["b", "c", "a"])
    XCTAssertEqual(probe.log, ["a.start", "b.start", "c.start", "b.end", "c.end", "a.end"], "no effect is cancelled")
  }

  func test_dropping_the_store_cancels_the_running_effects() {
    let probe = EffectProbe()
    let sawCancellation = LockedArray<Bool>()
    var store: TestStore? = makeStore(
      effect: OnEventMerged<LaneState, LaneEvent, String?>(\.setRequest) { request async in
        let name = request ?? "nil"
        await probe.run(name)
        sawCancellation.append(Task.isCancelled)
        return .response(name)
      }
    )
    let effects = store!.effects
    store?.send(.setRequest("a"))
    store?.send(.setRequest("b"))
    effects.runCurrent()

    store = nil
    XCTAssertEqual(probe.log, ["a.start", "b.start", "a.cancel", "b.cancel"])

    probe.finish("a")
    probe.finish("b")
    effects.runCurrent()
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

  private func makeStore<Effect: StateMachine>(
    effect: Effect
  ) -> TestStore<LaneState, LaneEvent> where Effect.State == LaneState, Effect.Event == LaneEvent {
    TestStore(
      initial: LaneState(),
      machine: Machine<LaneState, LaneEvent> {
        laneReducer
        effect
      }
    )
  }
}
