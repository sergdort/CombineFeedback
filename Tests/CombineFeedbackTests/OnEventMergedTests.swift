import CasePaths
import Combine
@testable import CombineFeedback
import XCTest

/// The contract of `OnEventMerged`: every matching event runs its effect, the effects run at the
/// same time, none is cancelled, and every output is delivered. Tearing the system down cancels
/// the running effects.
@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
final class OnEventMergedTests: XCTestCase {
  private let input = PassthroughSubject<LaneEvent, Never>()
  private var cancellable: AnyCancellable?

  override func tearDown() {
    cancellable?.cancel()
    cancellable = nil
    super.tearDown()
  }

  func test_every_event_runs_while_the_first_effect_is_still_running_and_every_output_arrives() async {
    let probe = EffectProbe(blocking: ["a", "b", "c"])
    let tap = StateTap()
    let started = probe.watch("a.start", "b.start", "c.start")
    started.expectedFulfillmentCount = 3
    cancellable = makeSystem(effect: asyncEffect(probe)).sink { tap.receive($0) }

    input.send(.setRequest("a"))
    input.send(.setRequest("b"))
    input.send(.setRequest("c"))
    await fulfillment(of: [started], timeout: 1)

    // Release in the order b, c, a, so the order of the outputs is known.
    let b = tap.expect(values: ["b"])
    await probe.release("b")
    await fulfillment(of: [b], timeout: 1)

    let bAndC = tap.expect(values: ["b", "c"])
    await probe.release("c")
    await fulfillment(of: [bAndC], timeout: 1)

    let all = tap.expect(values: ["b", "c", "a"])
    await probe.release("a")
    await fulfillment(of: [all], timeout: 1)
  }

  func test_teardown_cancels_the_running_effects() async {
    let probe = EffectProbe(blocking: ["a", "b"])
    let sawCancellation = LockedArray<Bool>()
    let started = probe.watch("a.start", "b.start")
    started.expectedFulfillmentCount = 2
    let checked = expectation(description: "both effects checked for cancellation")
    checked.expectedFulfillmentCount = 2
    cancellable = makeSystem(
      effect: OnEventMerged<LaneState, LaneEvent, String?>(\.setRequest) { request async in
        let name = request ?? "nil"
        await probe.run(name)
        sawCancellation.append(Task.isCancelled)
        checked.fulfill()
        return .response(name)
      }
    ).sink { _ in }
    input.send(.setRequest("a"))
    input.send(.setRequest("b"))
    await fulfillment(of: [started], timeout: 1)

    cancellable?.cancel()
    cancellable = nil
    await probe.release("a")
    await probe.release("b")
    await fulfillment(of: [checked], timeout: 1)
    XCTAssertEqual(sawCancellation.values, [true, true])
  }

  // MARK: Helpers

  private func asyncEffect(_ probe: EffectProbe) -> OnEventMerged<LaneState, LaneEvent, String?> {
    OnEventMerged(\.setRequest) { request async in
      let name = request ?? "nil"
      await probe.run(name)
      return .response(name)
    }
  }

  private func makeSystem<Effect: StateMachine>(
    effect: Effect
  ) -> AnyPublisher<LaneState, Never> where Effect.State == LaneState, Effect.Event == LaneEvent {
    let input = self.input
    return Publishers.system(
      initial: LaneState(),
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
