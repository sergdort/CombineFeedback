import CasePaths
import CombineFeedback
import CombineFeedbackTest
import XCTest

/// The contract of the `send` form of `OnEventMerged`: the effect gets the state after the reduction
/// of its event, and `send` works until the feedback ends, also after the effect returned.
@MainActor
final class OnEventMergedSendTests: XCTestCase {
  func test_the_effect_gets_the_payload_and_the_state_after_the_reduction_of_its_event() {
    let seen = LockedArray<[String?]>()
    let store = makeStore { state, payload, _ in seen.append([state.request, payload]) }

    store.send(.setRequest("a"))
    store.runCurrent()

    XCTAssertEqual(seen.values, [["a", "a"]])
  }

  func test_every_answer_arrives_after_the_effects_returned_and_after_later_events() {
    let answers = LockedArray<@Sendable (String) -> Void>()
    let store = makeStore { _, _, send in answers.append { send(.response($0)) } }
    store.send(.setRequest("a"))
    store.runCurrent()
    store.send(.setRequest("b"))
    store.runCurrent()

    answers.values[1]("b1")
    answers.values[0]("a1")
    answers.values[0]("a2")

    XCTAssertEqual(store.state.values, ["b1", "a1", "a2"])
  }

  func test_a_kept_send_keeps_neither_the_store_nor_its_executor_alive_and_then_does_nothing() {
    let answers = LockedArray<@Sendable (String) -> Void>()
    var store: TestStore? = makeStore { _, _, send in answers.append { send(.response($0)) } }
    let releasedStore = { [weak store] in store }
    let releasedEffects = { [weak effects = store?.effects] in effects }
    store?.send(.setRequest("a"))
    store?.runCurrent()
    XCTAssertEqual(answers.values.count, 1)

    store = nil

    XCTAssertNil(releasedStore())
    XCTAssertNil(releasedEffects())
    answers.values[0]("late")
  }

  func test_send_does_nothing_after_the_child_that_holds_the_effect_went_away() {
    let answers = LockedArray<@Sendable (String) -> Void>()
    let store = TestStore(
      initial: LaneParentState(child: LaneState()),
      machine: parentMachine(
        OnEventMerged<LaneState, LaneEvent, String?>(\.setRequest) { _, _, send in
          answers.append { send(.response($0)) }
        }
      )
    )
    store.send(.child(.setRequest("a")))
    store.runCurrent()
    answers.values[0]("a1")
    XCTAssertEqual(store.state.child?.values, ["a1"])

    store.send(.close)
    store.send(.open(LaneState()))
    answers.values[0]("late")

    XCTAssertEqual(store.state.child, LaneState(), "an answer for the closed child does not reach the new one")
  }

  // MARK: Helpers

  private func makeStore(
    effect: @escaping @Sendable (LaneState, String?, @escaping @Sendable (LaneEvent) -> Void) async -> Void
  ) -> TestStore<LaneState, LaneEvent> {
    TestStore(
      initial: LaneState(),
      machine: Machine<LaneState, LaneEvent> {
        laneReducer
        OnEventMerged(\.setRequest, effect)
      }
    )
  }
}
