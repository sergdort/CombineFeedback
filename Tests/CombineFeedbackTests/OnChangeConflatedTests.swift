import CasePaths
import CombineFeedback
import CombineFeedbackTest
import Foundation
import XCTest

/// The contract of `OnChangeConflated`: one effect at a time. A running effect is never
/// cancelled by a new value, and its output is delivered. While it runs, only the newest
/// value waits; it starts when the running effect ends. Dropping the store cancels the running
/// effect and drops the waiting value.
///
/// An effect waits until the test calls `probe.finish(_:)`. The effects run on a
/// `TestEffectExecutor`, so each check reads the log after `runCurrent()` and waits for no time.
@MainActor
final class OnChangeConflatedTests: XCTestCase {
  func test_a_new_value_waits_for_the_running_effect_and_both_outputs_are_delivered() {
    let probe = EffectProbe()
    let store = makeStore(initial: LaneState(request: "a"), effect: asyncEffect(probe))
    store.effects.runCurrent()

    store.send(.setRequest("b"))
    store.effects.runCurrent()
    XCTAssertEqual(probe.log, ["a.start"], "a new value must not start, and must not cancel, while an effect runs")

    probe.finish("a")
    store.effects.runCurrent()
    XCTAssertEqual(probe.log, ["a.start", "a.end", "b.start"])
    XCTAssertEqual(store.state.values, ["a"])

    probe.finish("b")
    store.effects.runCurrent()
    XCTAssertEqual(probe.log, ["a.start", "a.end", "b.start", "b.end"])
    XCTAssertEqual(store.state.values, ["a", "b"])
  }

  func test_only_the_newest_waiting_value_runs() {
    let probe = EffectProbe()
    let store = makeStore(initial: LaneState(request: "a"), effect: asyncEffect(probe))
    store.effects.runCurrent()

    store.send(.setRequest("b"))
    store.send(.setRequest("c"))
    probe.finish("a")
    store.effects.runCurrent()
    XCTAssertEqual(probe.log, ["a.start", "a.end", "c.start"], "a replaced waiting value must never run")

    probe.finish("c")
    store.effects.runCurrent()
    XCTAssertEqual(probe.log, ["a.start", "a.end", "c.start", "c.end"])
    XCTAssertEqual(store.state.values, ["a", "c"])
  }

  func test_nil_clears_the_waiting_value_without_cancelling_the_running_effect() {
    let probe = EffectProbe()
    let store = makeStore(initial: LaneState(request: "a"), effect: asyncEffect(probe))
    store.effects.runCurrent()

    store.send(.setRequest("b"))
    store.send(.setRequest(nil))
    XCTAssertEqual(probe.log, ["a.start"])

    probe.finish("a")
    store.effects.runCurrent()
    XCTAssertEqual(probe.log, ["a.start", "a.end"])
    XCTAssertEqual(store.state.values, ["a"])
    XCTAssertEqual(store.effects.pendingJobCount, 0)
  }

  func test_dropping_the_store_drops_the_waiting_value() {
    let probe = EffectProbe()
    var store: TestStore? = makeStore(initial: LaneState(request: "a"), effect: asyncEffect(probe))
    let effects = store!.effects
    effects.runCurrent()

    store?.send(.setRequest("b"))
    store = nil
    probe.finish("a")
    effects.runCurrent()

    XCTAssertEqual(probe.log, ["a.start", "a.cancel", "a.end"])
    XCTAssertEqual(effects.pendingJobCount, 0)
  }

  func test_dropping_the_store_cancels_the_running_effect() {
    let probe = EffectProbe()
    let sawCancellation = LockedArray<Bool>()
    var store: TestStore? = makeStore(
      initial: LaneState(request: "a"),
      effect: OnChangeConflated<LaneState, LaneEvent, String>(of: \.request) { request async in
        await probe.run(request)
        sawCancellation.append(Task.isCancelled)
        return .response(request)
      }
    )
    let effects = store!.effects
    effects.runCurrent()

    store = nil
    XCTAssertEqual(probe.log, ["a.start", "a.cancel"])

    probe.finish("a")
    effects.runCurrent()
    XCTAssertEqual(sawCancellation.values, [true])
  }

  /// The lane drops a value only while an effect runs. When each effect ends before the next
  /// value arrives, every value runs.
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
  func test_an_effect_whose_output_changes_the_value_starts_the_next_effect() {
    let probe = EffectProbe()
    let store = makeStore(
      initial: LaneState(request: "a"),
      effect: OnChangeConflated<LaneState, LaneEvent, String>(of: \.request) { request async in
        if request == "b" {
          return .setRequest("c")
        }
        await probe.run(request)
        return .response(request)
      }
    )
    store.effects.runCurrent()

    store.send(.setRequest("b"))
    probe.finish("a")
    store.effects.runCurrent()
    XCTAssertEqual(probe.log, ["a.start", "a.end", "c.start"])

    probe.finish("c")
    store.effects.runCurrent()
    XCTAssertEqual(store.state.values, ["a", "c"])
  }

  /// The projection depends on the result of the effect: `unsaved` is `picked` minus `saved`.
  /// Another thread holds the drain when the first effect sends `saved`, so that event is queued
  /// and not yet reduced when the effect returns. The lane must read the waiting value only after
  /// that event is reduced: it then runs `["font"]`, not `["layout", "font"]`, and "layout" is
  /// saved once.
  func test_the_waiting_value_is_read_after_the_output_of_the_previous_run_is_reduced() {
    let saves = LockedArray<[String]>()
    let drain = BlockedDrain()
    let store = TestStore(
      initial: SaveState(),
      machine: Machine<SaveState, SaveEvent> {
        Reducer<SaveState, SaveEvent> { state, event in
          switch event {
          case let .pick(item): state.picked.append(item)
          case let .saved(items): state.saved.append(contentsOf: items)
          case .block: break
          }
        }
        OnChangeConflated<SaveState, SaveEvent, [String]>(of: { (state: SaveState) -> [String]? in
          state.unsaved.isEmpty ? nil : state.unsaved
        }) { items async in
          saves.append(items)
          return .saved(items)
        }
        SideEffect<SaveState, SaveEvent>(synchronous: { _, event in
          if case .block = event { drain.block() }
        })
      }
    )

    store.send(.pick("layout"))
    store.send(.pick("font"))

    // `block` reduces on another thread and holds the drain until the test releases it.
    let blocker = store.store
    DispatchQueue.global().async {
      blocker.send(event: .block)
      drain.markDone()
    }
    drain.waitUntilBlocked()

    store.runCurrent()
    XCTAssertEqual(saves.values, [["layout"]], "the lane must not start the waiting value before `saved` is reduced")

    drain.release()
    drain.waitUntilDone()
    store.runCurrent()

    XCTAssertEqual(saves.values, [["layout"], ["font"]])
    XCTAssertEqual(store.state.saved, ["layout", "font"])
  }

  // MARK: Helpers

  private func asyncEffect(_ probe: EffectProbe) -> OnChangeConflated<LaneState, LaneEvent, String> {
    OnChangeConflated(of: \.request) { request async in
      await probe.run(request)
      return .response(request)
    }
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

private struct SaveState: Equatable, Sendable {
  var picked: [String] = []
  var saved: [String] = []

  var unsaved: [String] { picked.filter { !saved.contains($0) } }
}

private enum SaveEvent: Equatable, Sendable {
  case pick(String)
  case saved([String])
  case block
}

/// Holds the drain of a store on the thread that reduces `block`, until the test releases it.
private final class BlockedDrain: @unchecked Sendable {
  private let blocked = DispatchSemaphore(value: 0)
  private let released = DispatchSemaphore(value: 0)
  private let done = DispatchSemaphore(value: 0)

  func block() {
    blocked.signal()
    released.wait()
  }

  func waitUntilBlocked() { blocked.wait() }
  func release() { released.signal() }
  func markDone() { done.signal() }
  func waitUntilDone() { done.wait() }
}
