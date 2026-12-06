import CasePaths
import Combine
@testable import CombineFeedback
import XCTest

/// The contract of `OnChangeConflated`: one effect at a time. A running effect is never
/// cancelled by a new value, and its output is delivered. While it runs, only the newest
/// value waits; it starts when the running effect ends. Tearing the system down cancels the
/// running effect and drops the waiting value.
///
/// Effects "a", "b", and "c" wait on gates that the test opens. A check that an effect never
/// starts uses an inverted expectation. The window only decides how soon a broken lane is
/// caught; a correct lane never starts the effect, so the window cannot make a good run fail.
@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
final class OnChangeConflatedTests: XCTestCase {
  private static let window: TimeInterval = 0.2

  private let input = PassthroughSubject<LaneEvent, Never>()
  private var cancellable: AnyCancellable?

  override func tearDown() {
    cancellable?.cancel()
    cancellable = nil
    super.tearDown()
  }

  func test_a_new_value_waits_for_the_running_effect_and_both_outputs_are_delivered() async {
    let probe = EffectProbe(blocking: ["a", "b"])
    let tap = StateTap()
    let aStarted = probe.watch("a.start")
    cancellable = makeSystem(initial: LaneState(request: "a"), effect: asyncEffect(probe)).sink { tap.receive($0) }
    await fulfillment(of: [aStarted], timeout: 1)

    let bStartedEarly = probe.watch("b.start")
    bStartedEarly.isInverted = true
    input.send(.setRequest("b"))
    await fulfillment(of: [bStartedEarly], timeout: Self.window)

    let bStarted = probe.watch("b.start")
    let aDelivered = tap.expect(values: ["a"])
    await probe.release("a")
    await fulfillment(of: [aDelivered, bStarted], timeout: 1)

    let bDelivered = tap.expect(values: ["a", "b"])
    await probe.release("b")
    await fulfillment(of: [bDelivered], timeout: 1)
    XCTAssertEqual(probe.log, ["a.start", "a.end", "b.start", "b.end"])
  }

  func test_only_the_newest_waiting_value_runs() async {
    let probe = EffectProbe(blocking: ["a", "b", "c"])
    let tap = StateTap()
    let aStarted = probe.watch("a.start")
    cancellable = makeSystem(initial: LaneState(request: "a"), effect: asyncEffect(probe)).sink { tap.receive($0) }
    await fulfillment(of: [aStarted], timeout: 1)

    input.send(.setRequest("b"))
    input.send(.setRequest("c"))

    let cStarted = probe.watch("c.start")
    await probe.release("a")
    await fulfillment(of: [cStarted], timeout: 1)

    let cDelivered = tap.expect(values: ["a", "c"])
    await probe.release("c")
    await fulfillment(of: [cDelivered], timeout: 1)
    XCTAssertEqual(probe.log, ["a.start", "a.end", "c.start", "c.end"], "a replaced waiting value must never run")
  }

  func test_nil_clears_the_waiting_value_without_cancelling_the_running_effect() async {
    let probe = EffectProbe(blocking: ["a", "b"])
    let tap = StateTap()
    let aStarted = probe.watch("a.start")
    cancellable = makeSystem(initial: LaneState(request: "a"), effect: asyncEffect(probe)).sink { tap.receive($0) }
    await fulfillment(of: [aStarted], timeout: 1)

    input.send(.setRequest("b"))
    input.send(.setRequest(nil))

    let aDelivered = tap.expect(values: ["a"])
    let bStarted = probe.watch("b.start")
    bStarted.isInverted = true
    await probe.release("a")
    await fulfillment(of: [aDelivered], timeout: 1)
    await fulfillment(of: [bStarted], timeout: Self.window)
    XCTAssertEqual(probe.log, ["a.start", "a.end"])
  }

  func test_teardown_drops_the_waiting_value() async {
    let probe = EffectProbe(blocking: ["a", "b"])
    let aStarted = probe.watch("a.start")
    cancellable = makeSystem(initial: LaneState(request: "a"), effect: asyncEffect(probe)).sink { _ in }
    await fulfillment(of: [aStarted], timeout: 1)

    input.send(.setRequest("b"))
    cancellable?.cancel()
    cancellable = nil

    let bStarted = probe.watch("b.start")
    bStarted.isInverted = true
    await probe.release("a")
    await fulfillment(of: [bStarted], timeout: Self.window)
    XCTAssertFalse(probe.log.contains("b.start"))
  }

  func test_teardown_cancels_the_running_effect() async {
    let probe = EffectProbe(blocking: ["a"])
    let sawCancellation = LockedArray<Bool>()
    let aStarted = probe.watch("a.start")
    let aChecked = expectation(description: "a checked for cancellation")
    cancellable = makeSystem(
      initial: LaneState(request: "a"),
      effect: OnChangeConflated<LaneState, LaneEvent, String>(of: \.request) { request async in
        await probe.run(request)
        sawCancellation.append(Task.isCancelled)
        aChecked.fulfill()
        return .response(request)
      }
    ).sink { _ in }
    await fulfillment(of: [aStarted], timeout: 1)

    cancellable?.cancel()
    cancellable = nil
    await probe.release("a")
    await fulfillment(of: [aChecked], timeout: 1)
    XCTAssertEqual(sawCancellation.values, [true])
  }

  func test_effects_that_end_synchronously_run_every_value_in_order() {
    var states: [LaneState] = []
    cancellable = makeSystem(
      initial: LaneState(request: "a"),
      effect: OnChangeConflated<LaneState, LaneEvent, String>(of: \.request) { request in
        Just(LaneEvent.response(request))
      }
    ).sink { states.append($0) }

    input.send(.setRequest("b"))
    input.send(.setRequest("c"))

    XCTAssertEqual(states.last?.values, ["a", "b", "c"])
  }

  /// The run that ends inside `sink` must not replace the subscription of the run it started.
  /// "b" ends at once and sends `setRequest("c")`, so "c" starts inside the "b" run.
  func test_an_effect_that_ends_synchronously_keeps_the_next_running_effect_alive() async {
    let probe = EffectProbe(blocking: ["a", "c"])
    let tap = StateTap()
    let aStarted = probe.watch("a.start")
    let cStarted = probe.watch("c.start")
    cancellable = makeSystem(
      initial: LaneState(request: "a"),
      effect: OnChangeConflated<LaneState, LaneEvent, String>(of: \.request) { request -> AnyPublisher<LaneEvent, Never> in
        if request == "b" {
          return Just(LaneEvent.setRequest("c")).eraseToAnyPublisher()
        }
        return TaskPublisher {
          await probe.run(request)
          return LaneEvent.response(request)
        }
        .eraseToAnyPublisher()
      }
    ).sink { tap.receive($0) }
    await fulfillment(of: [aStarted], timeout: 1)

    input.send(.setRequest("b"))
    await probe.release("a")
    await fulfillment(of: [cStarted], timeout: 1)

    let cDelivered = tap.expect(values: ["a", "c"])
    await probe.release("c")
    await fulfillment(of: [cDelivered], timeout: 1)
  }

  // MARK: Helpers

  private func asyncEffect(_ probe: EffectProbe) -> OnChangeConflated<LaneState, LaneEvent, String> {
    OnChangeConflated(of: \.request) { request async in
      await probe.run(request)
      return .response(request)
    }
  }

  private func makeSystem<Effect: StateMachine>(
    initial: LaneState,
    effect: Effect
  ) -> AnyPublisher<LaneState, Never> where Effect.State == LaneState, Effect.Event == LaneEvent {
    let input = self.input
    return Publishers.system(
      initial: initial,
      machine: Machine<LaneState, LaneEvent> {
        Reducer { (state: inout LaneState, event: LaneEvent) in
          switch event {
          case let .setRequest(request):
            state.request = request
          case let .response(value):
            state.values.append(value)
          case .ping:
            break
          }
        }

        Feedback<LaneState, LaneEvent>.custom { _, output in
          input.enqueue(to: output)
        }

        effect
      }
    )
  }
}
