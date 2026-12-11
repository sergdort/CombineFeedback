import CasePaths
import CombineFeedback
import CombineFeedbackTest
import Foundation
import XCTest

// MARK: - Fixtures

private struct EffectState: Equatable {
  var request: String?
  var responses: [String] = []
}

@CasePathable
private enum EffectEvent: Sendable {
  case setRequest(String?)
  case response(String)
}

private func effectReducer() -> Reducer<EffectState, EffectEvent> {
  Reducer { state, event in
  switch event {
  case let .setRequest(request): state.request = request
  case let .response(value): state.responses.append(value)
  }
  }
}

/// Counts how far a task got. Reads and writes may come from any thread.
private final class Progress: @unchecked Sendable {
  private let lock = NSLock()
  private var items: [String] = []
  func mark(_ item: String) { lock.lock(); items.append(item); lock.unlock() }
  var value: [String] { lock.lock(); defer { lock.unlock() }; return items }
}

/// A gate on a default actor (no custom executor), like a plain actor fake.
private actor DefaultActorGate {
  private var continuation: CheckedContinuation<Void, Never>?
  private var isOpen = false

  func wait() async {
    if isOpen { return }
    await withCheckedContinuation { continuation = $0 }
  }

  func open() {
    isOpen = true
    continuation?.resume()
    continuation = nil
  }

  func ping() {}
}

@MainActor
private func mainActorPing() {}


private func echoMachine(gate: DefaultActorGate? = nil) -> some StateMachine<EffectState, EffectEvent> {
  Machine {
    effectReducer()
    OnChange<EffectState, EffectEvent, String>(of: \.request) { request async in
      if request == "slow" { await gate?.wait() }
      return .response(request)
    }
  }
}

private func chainMachine() -> some StateMachine<EffectState, EffectEvent> {
  Machine {
    effectReducer()
    OnChange<EffectState, EffectEvent, String>(of: \.request) { request async in
      .response(request)
    }
    OnEvent<EffectState, EffectEvent, String>(\.response) { value async in
      .setRequest(value == "a" ? "b" : nil)
    }
  }
}

private func streamMachine(_ stream: AsyncStream<EffectEvent>) -> some StateMachine<EffectState, EffectEvent> {
  Machine {
    effectReducer()
    OnStoreStart<EffectState, EffectEvent, AsyncStream<EffectEvent>> { stream }
  }
}

/// Each lane records the value it builds a sequence for, and the sequence answers that value.
private func changeSequenceMachine(_ built: Progress) -> some StateMachine<EffectState, EffectEvent> {
  Machine {
    effectReducer()
    OnChange<EffectState, EffectEvent, String>(of: \.request) { request in
      built.mark(request)
      return answer(request)
    }
  }
}

private func eventSequenceMachine(_ built: Progress) -> some StateMachine<EffectState, EffectEvent> {
  Machine {
    effectReducer()
    OnEvent<EffectState, EffectEvent, String?>(\.setRequest) { request in
      built.mark(request ?? "nil")
      return answer(request ?? "nil")
    }
  }
}

/// Each lane records the value it calls its async closure for, and the closure answers that value.
private func changeClosureMachine(_ called: Progress) -> some StateMachine<EffectState, EffectEvent> {
  Machine {
    effectReducer()
    OnChange<EffectState, EffectEvent, String>(of: \.request) { request async in
      called.mark(request)
      return .response(request)
    }
  }
}

private func eventClosureMachine(_ called: Progress) -> some StateMachine<EffectState, EffectEvent> {
  Machine {
    effectReducer()
    OnEvent<EffectState, EffectEvent, String?>(\.setRequest) { request async in
      called.mark(request ?? "nil")
      return .response(request ?? "nil")
    }
  }
}

private func answer(_ request: String) -> AsyncStream<EffectEvent> {
  AsyncStream { continuation in
    continuation.yield(.response(request))
    continuation.finish()
  }
}

private func recorderMachine(_ record: @escaping @Sendable (String) async -> Void) -> some StateMachine<EffectState, EffectEvent> {
  Machine {
    effectReducer()
    SideEffect<EffectState, EffectEvent> { _, event in
      if case let .setRequest(request?) = event { await record(request) }
    }
  }
}

// MARK: - TestEffectExecutor

@MainActor
final class TestEffectExecutorTests: XCTestCase {
  func test_a_task_does_not_run_until_runCurrent() {
    let executor = TestEffectExecutor()
    let progress = Progress()

    let task = Task(executorPreference: executor) { progress.mark("ran") }

    XCTAssertEqual(progress.value, [])
    XCTAssertEqual(executor.pendingJobCount, 1)
    XCTAssertEqual(executor.runCurrent(), 1)
    XCTAssertEqual(progress.value, ["ran"])
    _ = task
  }

  func test_the_default_order_runs_the_jobs_in_the_order_they_became_ready() {
    XCTAssertEqual(orderOfEightTasks(on: TestEffectExecutor()), Array(0 ..< 8))
    XCTAssertEqual(orderOfEightTasks(on: TestEffectExecutor(order: .fifo)), Array(0 ..< 8))
  }

  func test_a_seeded_order_runs_every_job_once_and_repeats_for_the_same_seed() {
    for seed in UInt64(1) ... 20 {
      let order = orderOfEightTasks(on: TestEffectExecutor(order: .seeded(seed)))
      XCTAssertEqual(order.sorted(), Array(0 ..< 8), "seed \(seed)")
      XCTAssertEqual(order, orderOfEightTasks(on: TestEffectExecutor(order: .seeded(seed))), "seed \(seed)")
    }
  }

  func test_seeds_give_orders_other_than_fifo() {
    let orders = Set((UInt64(1) ... 20).map { orderOfEightTasks(on: TestEffectExecutor(order: .seeded($0))) })
    XCTAssertGreaterThan(orders.count, 10)
    XCTAssertFalse(orders.contains(Array(0 ..< 8)))
  }

  func test_runCurrent_runs_jobs_that_other_jobs_queue() {
    let executor = TestEffectExecutor()
    let progress = Progress()

    Task(executorPreference: executor) {
      progress.mark("outer")
      Task(executorPreference: executor) { progress.mark("inner") }
    }
    executor.runCurrent()

    XCTAssertEqual(progress.value, ["outer", "inner"])
  }

  func test_a_task_parks_on_a_gate_and_resumes_on_the_executor_after_release() async {
    let executor = TestEffectExecutor()
    let progress = Progress()
    let gate = DefaultActorGate()

    Task(executorPreference: executor) {
      progress.mark("before")
      await gate.wait()
      progress.mark("after")
    }
    executor.runCurrent()
    XCTAssertEqual(progress.value, ["before"], "the task parks on the gate")

    await gate.open()
    XCTAssertEqual(progress.value, ["before"], "release only queues the resumed task")
    XCTAssertEqual(executor.pendingJobCount, 1)

    executor.runCurrent()
    XCTAssertEqual(progress.value, ["before", "after"])
  }

  /// Evidence for "do plain actor fakes run on the task's preferred executor": the whole
  /// chain finishes inside one `runCurrent()`, so the actor's job ran on the executor.
  func test_a_default_actor_call_runs_on_the_preferred_executor() {
    let executor = TestEffectExecutor()
    let progress = Progress()
    let actor = DefaultActorGate()

    Task(executorPreference: executor) {
      await actor.ping()
      progress.mark("after actor")
    }
    executor.runCurrent()

    XCTAssertEqual(progress.value, ["after actor"])
  }

  /// Evidence for "how do `@MainActor` steps interact": the call goes to the main actor, so
  /// `runCurrent()` returns before it ends. The task resumes on the executor afterwards.
  func test_a_MainActor_step_leaves_the_executor_until_the_main_actor_runs_it() async {
    let executor = TestEffectExecutor()
    let progress = Progress()

    Task(executorPreference: executor) {
      await mainActorPing()
      progress.mark("after main actor")
    }
    executor.runCurrent()
    XCTAssertEqual(progress.value, [], "the main actor step has not run: the test holds the main actor")

    await Task.yield()
    executor.runCurrent()
    XCTAssertEqual(progress.value, ["after main actor"])
  }

  /// An effect closure is `@Sendable`, so it does not take the isolation of the code that forms
  /// it. A closure formed in this `@MainActor` test runs on the effect executor.
  func test_an_effect_closure_formed_on_the_MainActor_stays_on_the_executor() {
    let executor = TestEffectExecutor()
    let store = Store(
      initial: EffectState(),
      machine: Machine {
        effectReducer()
        OnChange<EffectState, EffectEvent, String>(of: \.request) { request async in
          .response(request)
        }
      },
      effects: executor
    )

    store.send(event: .setRequest("a"))
    executor.runCurrent()

    XCTAssertEqual(store.state.responses, ["a"])
  }

  /// An effect that needs the main actor says so in its closure. It then leaves the executor.
  /// This is the same hop as a `@MainActor` step inside an effect.
  func test_an_effect_closure_marked_MainActor_hops_to_it() async {
    let executor = TestEffectExecutor()
    let store = Store(
      initial: EffectState(),
      machine: Machine {
        effectReducer()
        OnChange<EffectState, EffectEvent, String>(of: \.request) { @MainActor request async in
          .response(request)
        }
      },
      effects: executor
    )

    store.send(event: .setRequest("a"))
    executor.runCurrent()
    XCTAssertEqual(store.state.responses, [], "the effect waits for the main actor, which the test holds")

    await Task.yield()
    executor.runCurrent()
    XCTAssertEqual(store.state.responses, ["a"])
  }

  func test_a_cancelled_task_ends_on_the_executor() async {
    let executor = TestEffectExecutor()
    let progress = Progress()
    let gate = DefaultActorGate()

    let task = Task(executorPreference: executor) {
      await gate.wait()
      progress.mark("cancelled: \(Task.isCancelled)")
    }
    executor.runCurrent()
    task.cancel()
    await gate.open()
    executor.runCurrent()

    XCTAssertEqual(progress.value, ["cancelled: true"])
  }

  // MARK: Store

  func test_a_store_starts_effects_only_in_runCurrent() async {
    let executor = TestEffectExecutor()
    let store = Store(
      initial: EffectState(),
      machine: echoMachine(),
      effects: executor
    )

    store.send(event: .setRequest("a"))
    XCTAssertEqual(store.state.responses, [])
    XCTAssertEqual(executor.pendingJobCount, 1)

    executor.runCurrent()
    XCTAssertEqual(store.state.responses, ["a"])
  }

  func test_a_store_without_an_executor_still_runs_effects_on_the_global_executor() async {
    let store = Store(
      initial: EffectState(),
      machine: echoMachine()
    )

    store.send(event: .setRequest("a"))
    // The effect runs on another thread, so the test waits for the state that holds its
    // response. No clock is part of the wait.
    var responses: [String] = []
    for await state in store.states where !state.responses.isEmpty {
      responses = state.responses
      break
    }

    XCTAssertEqual(responses, ["a"])
  }

  func test_latest_wins_drops_the_output_of_the_cancelled_effect() async {
    let gate = DefaultActorGate()
    let executor = TestEffectExecutor()
    let store = Store(
      initial: EffectState(),
      machine: echoMachine(gate: gate),
      effects: executor
    )

    store.send(event: .setRequest("slow"))
    executor.runCurrent()
    store.send(event: .setRequest("fast"))
    executor.runCurrent()
    XCTAssertEqual(store.state.responses, ["fast"])

    await gate.open()
    executor.runCurrent()
    XCTAssertEqual(store.state.responses, ["fast"], "the cancelled effect's output is dropped")
  }

  func test_onChange_builds_no_sequence_for_a_value_replaced_before_its_job_runs() {
    let built = Progress()
    let executor = TestEffectExecutor()
    let store = Store(initial: EffectState(), machine: changeSequenceMachine(built), effects: executor)

    store.send(event: .setRequest("a"))
    store.send(event: .setRequest("b"))
    executor.runCurrent()

    XCTAssertEqual(built.value, ["b"], "the replaced value's sequence is never built")
    XCTAssertEqual(store.state.responses, ["b"])
  }

  func test_onEvent_builds_no_sequence_for_an_event_replaced_before_its_job_runs() {
    let built = Progress()
    let executor = TestEffectExecutor()
    let store = Store(initial: EffectState(), machine: eventSequenceMachine(built), effects: executor)

    store.send(event: .setRequest("a"))
    store.send(event: .setRequest("b"))
    executor.runCurrent()

    XCTAssertEqual(built.value, ["b"], "the replaced event's sequence is never built")
    XCTAssertEqual(store.state.responses, ["b"])
  }

  func test_onChange_calls_no_async_closure_for_a_value_replaced_before_its_job_runs() {
    let called = Progress()
    let executor = TestEffectExecutor()
    let store = Store(initial: EffectState(), machine: changeClosureMachine(called), effects: executor)

    store.send(event: .setRequest("a"))
    store.send(event: .setRequest("b"))
    executor.runCurrent()

    XCTAssertEqual(called.value, ["b"], "the replaced value's closure is never called")
    XCTAssertEqual(store.state.responses, ["b"])
  }

  func test_onEvent_calls_no_async_closure_for_an_event_replaced_before_its_job_runs() {
    let called = Progress()
    let executor = TestEffectExecutor()
    let store = Store(initial: EffectState(), machine: eventClosureMachine(called), effects: executor)

    store.send(event: .setRequest("a"))
    store.send(event: .setRequest("b"))
    executor.runCurrent()

    XCTAssertEqual(called.value, ["b"], "the replaced event's closure is never called")
    XCTAssertEqual(store.state.responses, ["b"])
  }

  func test_an_AsyncStream_effect_delivers_yielded_values_in_runCurrent() async {
    let (stream, continuation) = AsyncStream<EffectEvent>.makeStream()
    let executor = TestEffectExecutor()
    let store = Store(
      initial: EffectState(),
      machine: streamMachine(stream),
      effects: executor
    )

    executor.runCurrent()
    continuation.yield(.response("one"))
    continuation.yield(.response("two"))
    XCTAssertEqual(store.state.responses, [])

    executor.runCurrent()
    XCTAssertEqual(store.state.responses, ["one", "two"])
  }

  func test_an_effect_that_sends_an_event_that_starts_another_effect_runs_in_one_runCurrent() async {
    let executor = TestEffectExecutor()
    let store = Store(
      initial: EffectState(),
      machine: chainMachine(),
      effects: executor
    )

    store.send(event: .setRequest("a"))
    executor.runCurrent()

    XCTAssertEqual(store.state.responses, ["a", "b"])
  }

  // MARK: TestStore

  func test_TestStore_reads_state_right_after_runCurrent() async {
    let store = TestStore(
      initial: EffectState(),
      machine: echoMachine()
    )

    store.send(.setRequest("a"))
    XCTAssertEqual(store.state.responses, [])
    await store.runCurrent()
    XCTAssertEqual(store.state.responses, ["a"])
  }

  /// A nonisolated async closure that a `SideEffect` calls runs inside `runCurrent()`.
  func test_a_nonisolated_recorder_called_from_a_SideEffect_runs_inside_runCurrent() async {
    let progress = Progress()
    let store = TestStore(
      initial: EffectState(),
      machine: recorderMachine { progress.mark($0) }
    )

    store.send(.setRequest("a"))
    XCTAssertEqual(progress.value, [])
    await store.runCurrent()
    XCTAssertEqual(progress.value, ["a"])
  }

  /// `runCurrent()` is pure: it does not give the main actor a turn. A `@MainActor` step stays
  /// pending until the test suspends on its own.
  func test_runCurrent_does_not_flush_MainActor_steps() async {
    let progress = Progress()
    let store = TestStore(
      initial: EffectState(),
      machine: recorderMachine { value in
        await mainActorPing()
        progress.mark(value)
      }
    )

    store.send(.setRequest("a"))
    await store.runCurrent()
    XCTAssertEqual(progress.value, [], "the main actor step is still queued behind the test")

    await Task.yield()
    await store.runCurrent()
    XCTAssertEqual(progress.value, ["a"])
  }
}

/// Starts eight tasks on `executor` and returns the order in which `runCurrent()` runs them.
private func orderOfEightTasks(on executor: TestEffectExecutor) -> [Int] {
  let order = LockedArray<Int>()
  for index in 0 ..< 8 {
    Task(executorPreference: executor) { order.append(index) }
  }
  executor.runCurrent()
  return order.values
}
