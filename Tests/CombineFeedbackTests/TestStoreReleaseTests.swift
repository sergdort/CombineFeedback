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
}
