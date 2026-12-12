import CombineFeedback
import Testing

/// An executor may run a job inside `enqueue`. The lane must not hold a lock while it makes the
/// task, because the task takes that lock when it ends.
@Suite struct InlineExecutorTests {
  @Test func anExecutorThatRunsJobsInlineRunsAnEffectThatEndsAtOnce() {
    let store = Store(
      initial: LaneState(),
      machine: Machine<LaneState, LaneEvent> {
        laneReducer
        OnChange<LaneState, LaneEvent, String>(of: \.request) { request async in
          .response(request)
        }
      },
      effects: InlineExecutor()
    )

    store.send(event: .setRequest("a"))

    #expect(store.state.values == ["a"])
  }
}

/// Runs each job on the thread that enqueues it, before `enqueue` returns.
private final class InlineExecutor: TaskExecutor, Sendable {
  func enqueue(_ job: consuming ExecutorJob) {
    job.runSynchronously(on: asUnownedTaskExecutor())
  }
}
