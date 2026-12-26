import CasePaths
import CombineFeedback
import CombineFeedbackTest
import XCTest

/// The contract of `OnEventMerged(_:where:)`: the reducer decides which commands it accepts, and
/// the effect runs for the accepted ones only. The predicate reads the state after the reduction
/// of the event. The accepted effects still run at the same time, and none is cancelled.
@MainActor
final class OnEventMergedWhereTests: XCTestCase {
  func test_an_event_the_reducer_rejected_runs_no_effect() async {
    let started = LockedArray<Command>()
    let store = makeStore(started: started, gates: [:])
    let first = Command(id: 1, slot: "a")
    let duplicate = Command(id: 2, slot: "a")

    store.send(.requested(first))
    store.send(.requested(duplicate))
    XCTAssertEqual(store.state, Slots(running: ["a": 1]))

    store.runCurrent()
    XCTAssertEqual(started.values, [first])
    XCTAssertEqual(store.state, Slots(finished: [first]))
  }

  func test_the_predicate_reads_the_state_after_the_reduction_of_the_event() async {
    let seen = LockedArray<Slots>()
    let store = TestStore(
      initial: Slots(),
      machine: Machine<Slots, SlotEvent> {
        slotReducer
        OnEventMerged(
          \.requested,
          where: { state, _ in
            seen.append(state)
            return true
          }
        ) { command async in
          .finished(command)
        }
      }
    )

    store.send(.requested(Command(id: 1, slot: "a")))

    XCTAssertEqual(seen.values, [Slots(running: ["a": 1])])
  }

  func test_accepted_events_run_at_the_same_time_and_none_is_cancelled() async {
    let started = LockedArray<Command>()
    let gates = ["a": AsyncGate(), "b": AsyncGate()]
    let store = makeStore(started: started, gates: gates)
    let a = Command(id: 1, slot: "a")
    let b = Command(id: 2, slot: "b")

    store.send(.requested(a))
    store.send(.requested(b))
    store.runCurrent()
    XCTAssertEqual(started.values, [a, b])
    XCTAssertEqual(store.state, Slots(running: ["a": 1, "b": 2]))

    await gates["b"]?.open()
    store.runCurrent()
    XCTAssertEqual(store.state, Slots(running: ["a": 1], finished: [b]))

    await gates["a"]?.open()
    store.runCurrent()
    XCTAssertEqual(store.state, Slots(finished: [b, a]))
  }

  func test_a_slot_that_was_freed_accepts_the_next_command() async {
    let started = LockedArray<Command>()
    let store = makeStore(started: started, gates: [:])
    let first = Command(id: 1, slot: "a")
    let second = Command(id: 2, slot: "a")

    store.send(.requested(first))
    store.runCurrent()
    store.send(.requested(second))
    store.runCurrent()

    XCTAssertEqual(started.values, [first, second])
    XCTAssertEqual(store.state, Slots(finished: [first, second]))
  }

  func test_an_event_the_reducer_rejected_builds_no_sequence() {
    let started = LockedArray<Command>()
    let store = TestStore(
      initial: Slots(),
      machine: Machine<Slots, SlotEvent> {
        slotReducer
        OnEventMerged(\.requested, where: { state, command in state.running[command.slot] == command.id }) {
          command in
          started.append(command)
          return AsyncStream<SlotEvent> { continuation in
            continuation.yield(.finished(command))
            continuation.finish()
          }
        }
      }
    )
    let first = Command(id: 1, slot: "a")

    store.send(.requested(first))
    store.send(.requested(Command(id: 2, slot: "a")))
    store.runCurrent()

    XCTAssertEqual(started.values, [first])
    XCTAssertEqual(store.state, Slots(finished: [first]))
  }

  // MARK: Helpers

  /// A store whose effect records each command it starts, then waits on the gate of its slot.
  private func makeStore(
    started: LockedArray<Command>,
    gates: [String: AsyncGate]
  ) -> TestStore<Slots, SlotEvent> {
    TestStore(
      initial: Slots(),
      machine: Machine<Slots, SlotEvent> {
        slotReducer
        OnEventMerged(\.requested, where: { state, command in state.running[command.slot] == command.id }) {
          command async in
          started.append(command)
          await gates[command.slot]?.wait()
          return .finished(command)
        }
      }
    )
  }
}

// MARK: - Fixtures

private struct Command: Equatable, Sendable {
  let id: Int
  let slot: String
}

/// One command at a time for each slot.
private struct Slots: Equatable, Sendable {
  var running: [String: Int] = [:]
  var finished: [Command] = []
}

@CasePathable
private enum SlotEvent: Sendable {
  case requested(Command)
  case finished(Command)
}

/// Accepts a command only while its slot is free. A rejected command leaves the state as it is.
private let slotReducer = Reducer<Slots, SlotEvent> { state, event in
  switch event {
  case let .requested(command):
    guard state.running[command.slot] == nil else { return }
    state.running[command.slot] = command.id
  case let .finished(command):
    guard state.running[command.slot] == command.id else { return }
    state.running[command.slot] = nil
    state.finished.append(command)
  }
}
