import CasePaths
import CombineFeedback
import CombineFeedbackTest
import XCTest

/// Effects run on a `TestEffectExecutor`, so each test decides when they run and reads the
/// state right after `effects.runCurrent()`.
final class CombineFeedbackTests: XCTestCase {
  private let effects = TestEffectExecutor()
  private var observation: StoreObservation?

  override func tearDown() {
    observation = nil
    super.tearDown()
  }

  // MARK: OnChange

  func test_onChange_fires_for_initial_projected_value() {
    let store = Store(
      initial: State(request: "a", values: []),
      machine: Machine<State, Event> {
        requestReducer
        OnChange<State, Event, String>(of: \.request) { request async in
          .response(request)
        }
      },
      effects: effects
    )

    effects.runCurrent()

    XCTAssertEqual(store.state.values, ["a"])
  }

  func test_onChange_skips_repeated_projected_values() {
    let store = Store(
      initial: State(request: "a", values: []),
      machine: Machine<State, Event> {
        requestReducer
        OnChange<State, Event, String>(of: \.request) { request async in
          .response(request)
        }
      },
      effects: effects
    )
    effects.runCurrent()

    store.send(event: .setRequest("a"))
    effects.runCurrent()
    XCTAssertEqual(store.state.values, ["a"])

    store.send(event: .setRequest("b"))
    effects.runCurrent()
    XCTAssertEqual(store.state.values, ["a", "b"])
  }

  /// The "a" effect replaces its own value. Everything it sends after that is dropped.
  func test_onChange_drops_later_events_of_the_effect_for_a_previous_value() {
    let store = Store(
      initial: State(request: "a", values: []),
      machine: Machine<State, Event> {
        requestReducer
        OnChange<State, Event, String>(of: \.request) { request in
          ArrayAsyncSequence<Event>(request == "a" ? [.setRequest("b"), .response("stale")] : [])
        }
      },
      effects: effects
    )

    effects.runCurrent()

    XCTAssertEqual(store.state, State(request: "b", values: []))
  }

  /// The "a" effect runs while the drain is busy with `setRequest("b")`, so its output waits in
  /// the queue. The lane then replaces the "a" run, and the queued output must go with it.
  func test_onChange_drops_queued_events_of_the_effect_for_a_previous_value() {
    let effects = effects
    let store = Store(
      initial: State(request: "a", values: []),
      machine: Machine<State, Event> {
        requestReducer
        OnChange<State, Event, String>(of: \.request) { request async in
          .response(request)
        }
      },
      effects: effects
    )
    // An observer sees each state before the lanes see it. This observer runs the waiting "a"
    // effect inside the drain, once, at the moment the request changes to "b".
    let runs = LockedCounter()
    observation = store.observe { state in
      if state.request == "b", runs.increment() == 1 {
        effects.runCurrent()
      }
    }

    store.send(event: .setRequest("b"))
    XCTAssertEqual(store.state.values, [], "the queued output of the replaced effect is dropped")

    effects.runCurrent()
    XCTAssertEqual(store.state.values, ["b"])
  }

  func test_optional_onChange_suppresses_nil() {
    let calls = LockedCounter()
    let store = Store(
      initial: State(request: nil, values: []),
      machine: Machine<State, Event> {
        requestReducer
        OnChange<State, Event, String>(of: \.request) { request async in
          _ = calls.increment()
          return .response(request)
        }
      },
      effects: effects
    )

    effects.runCurrent()

    XCTAssertEqual(calls.value, 0)
    XCTAssertEqual(store.state.values, [])
  }

  func test_optional_onChange_cancels_active_work_when_projection_becomes_nil() {
    let store = Store(
      initial: State(request: "a", values: []),
      machine: Machine<State, Event> {
        requestReducer
        OnChange<State, Event, String>(of: \.request) { _ in
          ArrayAsyncSequence<Event>([.setRequest(nil), .response("stale")])
        }
      },
      effects: effects
    )

    effects.runCurrent()

    XCTAssertEqual(store.state, State(request: nil, values: []))
  }

  // MARK: OnEvent

  func test_onEvent_matches_case_path_payload() {
    let store = Store(
      initial: State(request: nil, values: []),
      machine: Machine<State, Event> {
        requestReducer
        OnEvent<State, Event, String?>(\.setRequest) { request async in
          .response(request ?? "nil")
        }
      },
      effects: effects
    )

    store.send(event: .noop)
    effects.runCurrent()
    XCTAssertEqual(store.state.values, [])

    store.send(event: .setRequest("a"))
    effects.runCurrent()
    XCTAssertEqual(store.state.values, ["a"])
  }

  func test_onEvent_no_payload_convenience_matches_void_case_path() {
    let store = Store(
      initial: State(request: nil, values: []),
      machine: Machine<State, Event> {
        requestReducer
        OnEvent<State, Event, Void>(\.noop) { () async in
          .response("retried")
        }
      },
      effects: effects
    )

    store.send(event: .noop)
    effects.runCurrent()

    XCTAssertEqual(store.state.values, ["retried"])
  }

  func test_onEvent_non_matching_events_do_not_cancel_in_flight_work() {
    let effect = EndlessEffect()
    let store = Store(
      initial: State(request: nil, values: []),
      machine: Machine<State, Event> {
        OnEvent<State, Event, String?>(\.setRequest) { _ async in
          await effect.run()
          return .noop
        }
      },
      effects: effects
    )

    store.send(event: .setRequest("a"))
    effects.runCurrent()
    store.send(event: .noop)
    effects.runCurrent()
    XCTAssertEqual(effect.starts.value, 1)
    XCTAssertEqual(effect.cancels.value, 0)

    store.send(event: .setRequest("b"))
    effects.runCurrent()
    XCTAssertEqual(effect.starts.value, 2)
    XCTAssertEqual(effect.cancels.value, 1)
  }

  func test_onEvent_latest_wins_is_scoped_to_each_lane() {
    let firstLane = EndlessEffect()
    let secondLane = EndlessEffect()
    let store = Store(
      initial: State(request: nil, values: []),
      machine: Machine<State, Event> {
        OnEvent<State, Event, String?>(\.setRequest) { _ async in
          await firstLane.run()
          return .noop
        }

        OnEvent<State, Event, String?>(\.setRequest) { _ async in
          await secondLane.run()
          return .noop
        }
      },
      effects: effects
    )

    store.send(event: .setRequest("a"))
    effects.runCurrent()
    XCTAssertEqual(firstLane.starts.value, 1)
    XCTAssertEqual(secondLane.starts.value, 1)
    XCTAssertEqual(firstLane.cancels.value, 0)
    XCTAssertEqual(secondLane.cancels.value, 0)

    store.send(event: .setRequest("b"))
    effects.runCurrent()
    XCTAssertEqual(firstLane.cancels.value, 1)
    XCTAssertEqual(secondLane.cancels.value, 1)
  }

  func test_onEvent_asyncSequence_effect_emits_events() {
    let store = Store(
      initial: State(request: nil, values: []),
      machine: Machine<State, Event> {
        requestReducer
        OnEvent<State, Event, String?>(\.setRequest) { request in
          ArrayAsyncSequence<Event>([.response(request ?? "nil"), .response("done")])
        }
      },
      effects: effects
    )

    store.send(event: .setRequest("a"))
    effects.runCurrent()

    XCTAssertEqual(store.state.values, ["a", "done"])
  }

  // MARK: Loop

  func test_every_accepted_event_emits_state_even_when_unchanged() {
    let observed = LockedArray<State>()
    let store = Store(
      initial: State(request: nil, values: []),
      machine: Machine<State, Event> {}
    )
    observation = store.observe { observed.append($0) }

    store.send(event: .noop)

    XCTAssertEqual(observed.values, [State(request: nil, values: []), State(request: nil, values: [])])
  }

  func test_store_runtime_accepts_complete_machine() {
    let store = Store(
      initial: State(request: nil, values: []),
      machine: Machine<State, Event> {
        requestReducer
      }
    )

    store.send(event: Event.setRequest("a"))

    XCTAssertEqual(store.state.request, "a")
  }

  // MARK: SideEffect

  func test_sideEffect_runs_after_reducer_for_real_events_only() {
    let observed = LockedArray<String?>()
    let store = Store(
      initial: State(request: nil, values: []),
      machine: Machine<State, Event> {
        requestReducer
        SideEffect<State, Event> { state, _ in
          observed.append(state.request)
        }
      },
      effects: effects
    )

    effects.runCurrent()
    XCTAssertEqual(observed.values, [], "the initial state is not an event")

    store.send(event: .setRequest("a"))
    effects.runCurrent()
    XCTAssertEqual(observed.values, ["a"])
  }

  func test_sideEffect_does_not_cancel_previous_event_work() {
    let effect = EndlessEffect()
    let store = Store(
      initial: State(request: nil, values: []),
      machine: Machine<State, Event> {
        SideEffect<State, Event> { _, _ in
          await effect.run()
        }
      },
      effects: effects
    )

    store.send(event: .noop)
    effects.runCurrent()
    store.send(event: .noop)
    effects.runCurrent()

    XCTAssertEqual(effect.starts.value, 2)
    XCTAssertEqual(effect.cancels.value, 0)
  }

  // MARK: Scope

  func test_scope_composes_child_reducer_and_feedback() {
    let observed = LockedArray<String>()
    let store = Store(
      initial: ParentState(child: ChildState(value: "a")),
      machine: Machine<ParentState, ParentEvent> {
        Scope(state: \.child, event: \.child) {
          Machine<ChildState, ChildEvent> {
            childReducer
            addsOneMark
          }
        }
      },
      effects: effects
    )
    observation = store.observe { observed.append($0.child.value) }

    effects.runCurrent()

    XCTAssertEqual(observed.values, ["a", "a!"])
  }

  func test_scope_composes_case_path_child_reducer_and_feedback() {
    let observed = LockedArray<String?>()
    let store = Store(
      initial: SwitchParentState.child(ChildState(value: "a")),
      machine: Machine<SwitchParentState, ParentEvent> {
        Scope(state: \.child, event: \.child) {
          Machine<ChildState, ChildEvent> {
            childReducer
            addsOneMark
          }
        }
      },
      effects: effects
    )
    observation = store.observe { observed.append($0[case: \.child]?.value) }

    effects.runCurrent()

    XCTAssertEqual(observed.values, ["a", "a!"])
  }

  func test_case_path_scope_drops_later_child_output_when_parent_leaves_case() {
    let observed = LockedArray<String?>()
    let store = Store(
      initial: SwitchParentState.child(ChildState(value: "a")),
      machine: Machine<SwitchParentState, ParentEvent> {
        Scope(state: \.child, event: \.child) {
          Machine<ChildState, ChildEvent> {
            childReducer
            removesParentThenSendsStale
          }
        }

        Reducer { (state: inout SwitchParentState, event: ParentEvent) in
          if case .child(.removeParent) = event {
            state = .other
          }
        }
      },
      effects: effects
    )
    observation = store.observe { observed.append($0[case: \.child]?.value) }

    effects.runCurrent()

    XCTAssertEqual(observed.values, ["a", nil], "the stale event must not reach the loop")
  }

  // MARK: IfLet

  func test_ifLet_ignores_child_events_while_state_is_nil() {
    let observed = LockedArray<String?>()
    let store = Store(
      initial: OptionalParentState(child: ChildState(value: "a")),
      machine: Machine<OptionalParentState, ParentEvent> {
        optionalParentReducer
        IfLet(state: \.child, event: \.child) {
          Machine<ChildState, ChildEvent> {
            childReducer
          }
        }
      }
    )
    observation = store.observe { observed.append($0.child?.value) }

    store.send(event: .removeChild)
    store.send(event: .child(.set("b")))

    XCTAssertEqual(observed.values, ["a", nil, nil])
  }

  func test_ifLet_drops_later_child_output_when_child_state_becomes_nil() {
    let observed = LockedArray<String?>()
    let store = Store(
      initial: OptionalParentState(child: ChildState(value: "a")),
      machine: Machine<OptionalParentState, ParentEvent> {
        optionalParentReducer
        IfLet(state: \.child, event: \.child) {
          Machine<ChildState, ChildEvent> {
            childReducer
            removesParentThenSendsStale
          }
        }
      },
      effects: effects
    )
    observation = store.observe { observed.append($0.child?.value) }

    effects.runCurrent()

    XCTAssertEqual(observed.values, ["a", nil], "the stale event must not reach the loop")
  }

  func test_ifLet_keeps_child_feedback_alive_across_parent_events() {
    let starts = LockedCounter()
    let store = Store(
      initial: OptionalParentState(child: ChildState(value: "a")),
      machine: Machine<OptionalParentState, ParentEvent> {
        optionalParentReducer
        IfLet(state: \.child, event: \.child) {
          Machine<ChildState, ChildEvent> {
            countsStarts(starts)
          }
        }
      },
      effects: effects
    )
    effects.runCurrent()

    store.send(event: .noop)
    effects.runCurrent()
    store.send(event: .noop)
    effects.runCurrent()

    XCTAssertEqual(starts.value, 1)
  }

  func test_ifLet_restarts_child_feedback_when_child_state_returns() {
    let starts = LockedCounter()
    let store = Store(
      initial: OptionalParentState(child: ChildState(value: "a")),
      machine: Machine<OptionalParentState, ParentEvent> {
        optionalParentReducer
        IfLet(state: \.child, event: \.child) {
          Machine<ChildState, ChildEvent> {
            countsStarts(starts)
          }
        }
      },
      effects: effects
    )
    effects.runCurrent()

    store.send(event: .removeChild)
    effects.runCurrent()
    XCTAssertEqual(starts.value, 1)

    store.send(event: .addChild)
    effects.runCurrent()
    XCTAssertEqual(starts.value, 2)
  }

  // MARK: StoreBinding

  @MainActor
  func test_storeBinding_exposesInitialState() {
    let store = Store<BindingTestState, BindingTestEvent>(
      initial: BindingTestState(count: 0, text: ""),
      machine: BindingTestMachine()
    )

    let binding = StoreBinding<BindingTestState, BindingTestEvent>(store)

    XCTAssertEqual(binding.wrappedValue, BindingTestState(count: 0, text: ""))
  }

  @MainActor
  func test_storeBinding_sendsEventsThroughStore() {
    let store = Store<BindingTestState, BindingTestEvent>(
      initial: BindingTestState(count: 0, text: ""),
      machine: BindingTestMachine()
    )

    let binding = StoreBinding<BindingTestState, BindingTestEvent>(store)
    binding.projectedValue.send(.increment)

    XCTAssertEqual(store.state.count, 1)
  }

  @MainActor
  func test_storeBinding_keyPathBindingSendsMappedEvent() {
    let store = Store<BindingTestState, BindingTestEvent>(
      initial: BindingTestState(count: 0, text: ""),
      machine: BindingTestMachine()
    )

    let binding = StoreBinding<BindingTestState, BindingTestEvent>(store)
    binding.projectedValue.binding(for: \.text, event: BindingTestEvent.setText).wrappedValue = "hello"

    XCTAssertEqual(store.state.text, "hello")
  }

  @MainActor
  func test_storeBinding_constantEventBindingSendsEvent() {
    let store = Store<BindingTestState, BindingTestEvent>(
      initial: BindingTestState(count: 0, text: ""),
      machine: BindingTestMachine()
    )

    let binding = StoreBinding<BindingTestState, BindingTestEvent>(store)
    binding.projectedValue.binding(for: \.text, event: BindingTestEvent.increment).wrappedValue = "ignored"

    XCTAssertEqual(store.state.count, 1)
    XCTAssertEqual(store.state.text, "")
  }
}

// MARK: - Helpers

/// An effect body that runs until its task is cancelled. It counts its starts and the
/// cancellations it sees.
private final class EndlessEffect: Sendable {
  let starts = LockedCounter()
  let cancels = LockedCounter()

  func run() async {
    _ = starts.increment()
    let (stream, continuation) = AsyncStream<Never>.makeStream()
    // The stream has no values and no end, so the loop ends only when the task is cancelled.
    for await _ in stream {}
    withExtendedLifetime(continuation) {}
    if Task.isCancelled {
      _ = cancels.increment()
    }
  }
}

private let requestReducer = Reducer<State, Event> { state, event in
  switch event {
  case let .setRequest(request):
    state.request = request
  case let .response(value):
    state.values.append(value)
  case .noop:
    break
  }
}

private let childReducer = Reducer<ChildState, ChildEvent> { state, event in
  if case let .set(value) = event {
    state.value = value
  }
}

private let optionalParentReducer = Reducer<OptionalParentState, ParentEvent> { state, event in
  switch event {
  case .addChild:
    state.child = ChildState(value: "a")
  case .removeChild, .child(.removeParent):
    state.child = nil
  case .child, .noop:
    break
  }
}

/// Adds one "!" to a value that has none, so the loop settles after one event.
private var addsOneMark: OnChange<ChildState, ChildEvent, String> {
  OnChange(of: \.value) { value in
    ArrayAsyncSequence<ChildEvent>(value.hasSuffix("!") ? [] : [.set(value + "!")])
  }
}

/// Asks the parent to remove the child, then sends an event that must be dropped.
private var removesParentThenSendsStale: OnChange<ChildState, ChildEvent, String> {
  OnChange(of: \.value) { _ in
    ArrayAsyncSequence<ChildEvent>([.removeParent, .set("stale")])
  }
}

/// Counts how many times the child feedback starts: `OnStoreStart` builds its sequence once
/// for each start.
private func countsStarts(
  _ starts: LockedCounter
) -> OnStoreStart<ChildState, ChildEvent, ArrayAsyncSequence<ChildEvent>> {
  OnStoreStart {
    _ = starts.increment()
    return ArrayAsyncSequence([])
  }
}

private struct BindingTestState: Equatable, Sendable {
  var count: Int
  var text: String
}

private enum BindingTestEvent: Sendable {
  case increment
  case setText(String)
}

private struct BindingTestMachine: StateMachine {
  typealias State = BindingTestState
  typealias Event = BindingTestEvent

  @StateMachineBuilder<State, Event>
  var body: some StateMachine<State, Event> {
    Reducer { (state: inout BindingTestState, event: BindingTestEvent) in
      switch event {
      case .increment:
        state.count += 1
      case let .setText(text):
        state.text = text
      }
    }
  }
}

private struct State: Equatable, Sendable {
  var request: String?
  var values: [String]
}

@CasePathable
private enum Event: Equatable, Sendable {
  case setRequest(String?)
  case response(String)
  case noop
}

private struct ParentState: Equatable, Sendable {
  var child: ChildState
}

private struct OptionalParentState: Equatable, Sendable {
  var child: ChildState?
}

@CasePathable
private enum SwitchParentState: Equatable, Sendable {
  case child(ChildState)
  case other
}

@CasePathable
private enum ParentEvent: Equatable, Sendable {
  case child(ChildEvent)
  case addChild
  case removeChild
  case noop
}

private struct ChildState: Equatable, Sendable {
  var value: String
}

private enum ChildEvent: Equatable, Sendable {
  case set(String)
  case removeParent
}
