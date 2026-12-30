import CasePaths
import CombineFeedback
import CombineFeedbackTest
import XCTest

@CasePathable
private enum SyncCheckEvent: Equatable, Sendable {
  case start
  case setPage(Int)
  case logPage(Int)
}

private struct SyncEventCheckMachine: StateMachine {
  struct State: Equatable, Sendable {
    var logged: [Int] = []
  }

  @StateMachineBuilder<State, SyncCheckEvent>
  var body: some StateMachine<State, SyncCheckEvent> {
    Reducer<State, SyncCheckEvent> { state, event in
      if case let .logPage(value) = event {
        state.logged.append(value)
      }
    }
    eventFeedback
  }

  var eventFeedback: OnEvent<State, SyncCheckEvent, Void> {
    OnEvent(\.start) { () -> SyncCheckEvent in
      .logPage(42)
    }
  }
}

private struct SyncPayloadCheckMachine: StateMachine {
  struct State: Equatable, Sendable {
    var logged: [Int] = []
  }

  var reducer: Reducer<State, SyncCheckEvent> {
    Reducer { state, event in
      switch event {
      case .start, .setPage:
        break
      case let .logPage(value):
        state.logged.append(value)
      }
    }
  }

  var feedback: OnEvent<State, SyncCheckEvent, Int> {
    OnEvent(\.setPage) { (value: Int) -> SyncCheckEvent in
      .logPage(value * 2)
    }
  }

  @StateMachineBuilder<State, SyncCheckEvent>
  var body: some StateMachine<State, SyncCheckEvent> {
    reducer
    feedback
  }
}

private struct SyncChangeCheckMachine: StateMachine {
  struct State: Equatable, Sendable {
    var page = 0
    var logged: [Int] = []
  }

  var reducer: Reducer<State, SyncCheckEvent> {
    Reducer { state, event in
      switch event {
      case .start:
        break
      case let .setPage(value):
        state.page = value
      case let .logPage(value):
        state.logged.append(value)
      }
    }
  }

  var feedback: OnChange<State, SyncCheckEvent, Int> {
    OnChange(of: { (state: State) -> Int in state.page }) { (value: Int) -> SyncCheckEvent in
      .logPage(value)
    }
  }

  @StateMachineBuilder<State, SyncCheckEvent>
  var body: some StateMachine<State, SyncCheckEvent> {
    reducer
    feedback
  }
}

// The tests read the state right after `send`, and never call `runCurrent()`. Only the
// synchronous form makes its event inside the drain, so a closure that binds to the async
// form fails these tests.
@MainActor
final class SyncOverloadResolutionTests: XCTestCase {
  func testSyncVoidEventClosureResolvesAndRuns() {
    let store = TestStore(initial: SyncEventCheckMachine.State(), machine: SyncEventCheckMachine())

    store.send(.start)

    XCTAssertEqual(store.state.logged, [42])
  }

  func testSyncPayloadEventClosureResolvesAndRuns() {
    let store = TestStore(
      initial: SyncPayloadCheckMachine.State(),
      machine: SyncPayloadCheckMachine()
    )

    store.send(.setPage(21))

    XCTAssertEqual(store.state.logged, [42])
  }

  func testSyncChangeClosureResolvesAndRuns() {
    let store = TestStore(
      initial: SyncChangeCheckMachine.State(),
      machine: SyncChangeCheckMachine()
    )

    store.send(.start)
    XCTAssertEqual(store.state.logged, [0])

    store.send(.setPage(3))
    XCTAssertEqual(store.state.logged, [0, 3])
  }

  func testAsyncClosureStillResolves() {
    let machine = OnEvent<Void, SyncCheckEvent, Void>(\.start) { () async -> SyncCheckEvent in
      .start
    }
    _ = machine._resolve()
  }
}

// MARK: - A payload of three values

@CasePathable
private enum TripleEvent: Sendable {
  case triple(Int, String, Bool)
  case done
}

/// `OnEventMerged` has a form whose effect takes the state, the payload, and `send`. A closure that
/// takes a payload of three values apart also has three parameters, and must stay the payload form.
/// The body here says nothing about the types of the values, so the call does not compile when the
/// two forms are equal candidates.
@MainActor
final class TriplePayloadOverloadTests: XCTestCase {
  func test_a_closure_that_takes_a_payload_of_three_values_apart_returns_an_event() {
    let effect = OnEventMerged<Bool, TripleEvent, (Int, String, Bool)>(\.triple) { _, _, _ in
      TripleEvent.done
    }
    let store = TestStore(
      initial: false,
      machine: Machine<Bool, TripleEvent> {
        Reducer { isDone, event in
          if case .done = event { isDone = true }
        }
        effect
      }
    )

    store.send(.triple(1, "a", true))
    store.runCurrent()

    XCTAssertTrue(store.state)
  }
}
