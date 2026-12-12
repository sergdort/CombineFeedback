import CasePaths
import CombineFeedback
import CombineFeedbackTest
import XCTest

/// The contract of the async `OnChange` and `OnEvent` lanes: they are latest-wins. A new value
/// cancels the task of the previous effect before `send` returns, drops its output, and starts
/// the new effect. The lane never waits for the old effect to end. Swift task cancellation is
/// cooperative, so these tests use effects that ignore cancellation until the test calls
/// `probe.finish(_:)`. The new effect must start and deliver while the old one still runs.
///
/// The effects run on a `TestEffectExecutor`, so each check reads the log after `runCurrent()`
/// and waits for no time.
@MainActor
final class AsyncEffectOrderingTests: XCTestCase {
  // MARK: OnChange

  func test_onChange_async_starts_the_new_effect_while_the_old_one_ignores_cancellation() {
    let probe = EffectProbe()
    assertNewEffectStartsWhileOldOneRuns(
      probe: probe,
      initial: LaneState(request: "a"),
      effect: OnChange<LaneState, LaneEvent, String>(of: \.request) { request async in
        await probe.run(request)
        return .response(request)
      }
    )
  }

  func test_onChange_async_with_nonOptional_projection_starts_the_new_effect_while_the_old_one_ignores_cancellation() {
    let probe = EffectProbe()
    assertNewEffectStartsWhileOldOneRuns(
      probe: probe,
      initial: LaneState(request: "a"),
      effect: OnChange<LaneState, LaneEvent, String>(of: { $0.request ?? "none" }) { request async in
        await probe.run(request)
        return .response(request)
      }
    )
  }

  func test_onChange_asyncSequence_starts_the_new_iteration_while_the_old_one_ignores_cancellation() {
    let probe = EffectProbe()
    assertNewEffectStartsWhileOldOneRuns(
      probe: probe,
      initial: LaneState(request: "a"),
      effect: OnChange<LaneState, LaneEvent, String>(of: \.request) { request in
        ProbeSequence(probe: probe, name: request)
      }
    )
  }

  func test_onChange_asyncSequence_with_nonOptional_projection_starts_the_new_iteration_while_the_old_one_ignores_cancellation() {
    let probe = EffectProbe()
    assertNewEffectStartsWhileOldOneRuns(
      probe: probe,
      initial: LaneState(request: "a"),
      effect: OnChange<LaneState, LaneEvent, String>(of: { $0.request ?? "none" }) { request in
        ProbeSequence(probe: probe, name: request)
      }
    )
  }

  func test_onChange_async_delivers_only_the_latest_of_two_quick_changes() {
    let probe = EffectProbe()
    assertOnlyTheLatestOfQuickChangesIsDelivered(
      probe: probe,
      initial: LaneState(request: "a"),
      effect: OnChange<LaneState, LaneEvent, String>(of: \.request) { request async in
        await probe.run(request)
        return .response(request)
      }
    )
  }

  func test_onChange_asyncSequence_delivers_only_the_latest_of_two_quick_changes() {
    let probe = EffectProbe()
    assertOnlyTheLatestOfQuickChangesIsDelivered(
      probe: probe,
      initial: LaneState(request: "a"),
      effect: OnChange<LaneState, LaneEvent, String>(of: \.request) { request in
        ProbeSequence(probe: probe, name: request)
      }
    )
  }

  func test_onChange_async_drops_the_output_of_every_replaced_effect_that_ignores_cancellation() {
    // "a" and "b" both ignore cancellation. "c" starts and delivers while both still run.
    let probe = EffectProbe()
    probe.finish("c")
    let store = makeStore(
      initial: LaneState(request: "a"),
      effect: OnChange<LaneState, LaneEvent, String>(of: \.request) { request async in
        await probe.run(request)
        return .response(request)
      }
    )
    store.effects.runCurrent()

    store.send(.setRequest("b"))
    store.effects.runCurrent()
    store.send(.setRequest("c"))
    store.effects.runCurrent()
    XCTAssertEqual(probe.log, ["a.start", "a.cancel", "b.start", "b.cancel", "c.start", "c.end"])
    XCTAssertEqual(store.state.values, ["c"])

    probe.finish("a")
    probe.finish("b")
    store.effects.runCurrent()
    XCTAssertEqual(Array(probe.log.suffix(2)), ["a.end", "b.end"])
    XCTAssertEqual(store.state.values, ["c"], "the output of a cancelled effect must not be delivered")
  }

  // MARK: OnEvent

  func test_onEvent_async_starts_the_new_effect_while_the_old_one_ignores_cancellation() {
    let probe = EffectProbe()
    assertNewEffectStartsWhileOldOneRuns(
      probe: probe,
      firstEvent: .setRequest("a"),
      effect: OnEvent<LaneState, LaneEvent, String?>(\.setRequest) { request async in
        let name = request ?? "nil"
        await probe.run(name)
        return .response(name)
      }
    )
  }

  func test_onEvent_async_without_payload_starts_the_new_effect_while_the_old_one_ignores_cancellation() {
    let probe = EffectProbe()
    assertNewEffectStartsWhileOldOneRuns(
      probe: probe,
      firstEvent: .ping,
      secondEvent: .ping,
      effect: OnEvent<LaneState, LaneEvent, Void>(\.ping) { () async in
        let name = await probe.runNext()
        return .response(name)
      }
    )
  }

  func test_onEvent_asyncSequence_starts_the_new_iteration_while_the_old_one_ignores_cancellation() {
    let probe = EffectProbe()
    assertNewEffectStartsWhileOldOneRuns(
      probe: probe,
      firstEvent: .setRequest("a"),
      effect: OnEvent<LaneState, LaneEvent, String?>(\.setRequest) { request in
        ProbeSequence(probe: probe, name: request ?? "nil")
      }
    )
  }

  func test_onEvent_async_delivers_only_the_latest_of_two_quick_events() {
    let probe = EffectProbe()
    assertOnlyTheLatestOfQuickChangesIsDelivered(
      probe: probe,
      firstEvent: .setRequest("a"),
      effect: OnEvent<LaneState, LaneEvent, String?>(\.setRequest) { request async in
        let name = request ?? "nil"
        await probe.run(name)
        return .response(name)
      }
    )
  }

  func test_onEvent_asyncSequence_delivers_only_the_latest_of_two_quick_events() {
    let probe = EffectProbe()
    assertOnlyTheLatestOfQuickChangesIsDelivered(
      probe: probe,
      firstEvent: .setRequest("a"),
      effect: OnEvent<LaneState, LaneEvent, String?>(\.setRequest) { request in
        ProbeSequence(probe: probe, name: request ?? "nil")
      }
    )
  }

  // MARK: Scenarios

  /// "a" runs and ignores cancellation. A second trigger cancels it before `send` returns. The
  /// second effect "b" starts and delivers while "a" still runs. When "a" ends later, its
  /// output is dropped.
  private func assertNewEffectStartsWhileOldOneRuns<Effect: StateMachine>(
    probe: EffectProbe,
    initial: LaneState = LaneState(),
    firstEvent: LaneEvent? = nil,
    secondEvent: LaneEvent = .setRequest("b"),
    effect: Effect,
    file: StaticString = #filePath,
    line: UInt = #line
  ) where Effect.State == LaneState, Effect.Event == LaneEvent {
    probe.finish("b")
    let store = makeStore(initial: initial, effect: effect)
    if let firstEvent {
      store.send(firstEvent)
    }
    store.effects.runCurrent()
    XCTAssertEqual(probe.log, ["a.start"], file: file, line: line)

    store.send(secondEvent)
    XCTAssertEqual(
      probe.log, ["a.start", "a.cancel"],
      "the old effect must be cancelled before send returns",
      file: file, line: line
    )

    // "a" still runs here. A lane that waits for it would never start "b".
    store.effects.runCurrent()
    XCTAssertEqual(
      probe.log, ["a.start", "a.cancel", "b.start", "b.end"],
      "the new effect must start and end while the old effect still runs",
      file: file, line: line
    )
    XCTAssertEqual(store.state.values, ["b"], file: file, line: line)

    probe.finish("a")
    store.effects.runCurrent()
    XCTAssertEqual(probe.log.last, "a.end", file: file, line: line)
    XCTAssertEqual(
      store.state.values, ["b"],
      "the output of a cancelled effect must not be delivered",
      file: file, line: line
    )
  }

  /// "a" runs and ignores cancellation. "b" and "c" arrive one after the other, before the
  /// executor runs. "b" is replaced before it starts, so its effect is never called. "c" starts
  /// while "a" still runs, and only its output is delivered.
  private func assertOnlyTheLatestOfQuickChangesIsDelivered<Effect: StateMachine>(
    probe: EffectProbe,
    initial: LaneState = LaneState(),
    firstEvent: LaneEvent? = nil,
    effect: Effect,
    file: StaticString = #filePath,
    line: UInt = #line
  ) where Effect.State == LaneState, Effect.Event == LaneEvent {
    probe.finish("c")
    let store = makeStore(initial: initial, effect: effect)
    if let firstEvent {
      store.send(firstEvent)
    }
    store.effects.runCurrent()

    store.send(.setRequest("b"))
    store.send(.setRequest("c"))
    store.effects.runCurrent()
    XCTAssertEqual(
      probe.log, ["a.start", "a.cancel", "c.start", "c.end"],
      "a replaced effect that has not started must never run, and the new effect must not wait for the old one",
      file: file, line: line
    )
    XCTAssertEqual(store.state.values, ["c"], file: file, line: line)

    probe.finish("a")
    store.effects.runCurrent()
    XCTAssertEqual(probe.log.last, "a.end", file: file, line: line)
    XCTAssertEqual(store.state.values, ["c"], "a replaced effect must not deliver", file: file, line: line)
  }

  private func makeStore<Effect: StateMachine>(
    initial: LaneState,
    effect: Effect
  ) -> TestStore<LaneState, LaneEvent> where Effect.State == LaneState, Effect.Event == LaneEvent {
    TestStore(
      initial: initial,
      machine: Machine<LaneState, LaneEvent> {
        laneReducer
        effect
      }
    )
  }
}
