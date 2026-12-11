import CombineFeedback
import CombineFeedbackTest
import Testing

/// A task that is queued and never run keeps its executor alive, and with it everything that
/// its effect holds. A released test store must leave no such task.
@MainActor
@Suite struct TestStoreReleaseTests {
  /// The effect sleeps on a clock, so the cancel of the release makes its task ready.
  @Test func aReleasedTestStoreRunsItsCancelledEffectsAndReleasesItsExecutor() async {
    let clock = ManualClock()
    weak var executor: TestEffectExecutor?
    do {
      let store = TestStore(
        initial: LaneState(request: "a"),
        machine: Machine<LaneState, LaneEvent> {
          laneReducer
          OnChange<LaneState, LaneEvent, String>(of: \.request) { request async in
            try? await clock.sleep(for: .seconds(1))
            return .response(request)
          }
        }
      )
      executor = store.effects
      await store.runCurrent()
    }

    #expect(executor?.pendingJobCount == nil, "pending jobs: \(executor?.pendingJobCount ?? 0)")
  }

  @Test func aReleasedTestStoreWithNoEffectReleasesItsExecutor() async {
    weak var executor: TestEffectExecutor?
    do {
      let store = TestStore(initial: LaneState(), machine: Machine<LaneState, LaneEvent> { laneReducer })
      executor = store.effects
      await store.runCurrent()
    }

    #expect(executor?.pendingJobCount == nil, "pending jobs: \(executor?.pendingJobCount ?? 0)")
  }

  /// A scoped store keeps the loop alive. The release of the test store must not run the
  /// effects of a loop that another store still uses.
  @Test func aReleasedTestStoreLeavesTheEffectsOfALoopThatAScopedStoreKeepsAlive() async {
    let scoped: Store<[String], LaneEvent>
    let executor: TestEffectExecutor
    do {
      let store = TestStore(
        initial: LaneState(),
        machine: Machine<LaneState, LaneEvent> {
          laneReducer
          OnChange<LaneState, LaneEvent, String>(of: \.request) { request async in .response(request) }
        }
      )
      scoped = store.store.scope(getValue: { $0.values })
      executor = store.effects
      store.send(.setRequest("a"))
      #expect(executor.pendingJobCount == 1)
    }

    #expect(executor.pendingJobCount == 1, "pending jobs: \(executor.pendingJobCount)")
    #expect(scoped.state == [])

    // The scoped store is the owner now, so the test runs the effect itself.
    executor.runCurrent()
    #expect(scoped.state == ["a"])
  }
}
