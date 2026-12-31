import CombineFeedback
import CombineFeedbackTest
import Foundation
import Synchronization
import Testing

/// The contract of `OnEventOnMain`: the effect always runs on the main actor, at once when the main
/// thread reduces the event, and `send` works until the feedback ends.
@MainActor
struct OnEventOnMainTests {
  @Test func onTheMainThreadTheEffectRunsBeforeSendReturnsWithTheStateAfterTheReduction() {
    let screens = Screens()
    let store = makeStore(screens)

    store.send(event: .setRequest("a"))

    #expect(screens.opened == ["a"])
    #expect(screens.states == [store.state])
    #expect(store.state.request == "a")
  }

  @Test func fromAnotherThreadTheEffectRunsOnTheMainThreadLater() async {
    let screens = Screens()
    let store = makeStore(screens)

    sendFromAnotherThread(.setRequest("a"), to: store)
    #expect(screens.opened == [])
    await mainQueueIsDone()

    #expect(screens.opened == ["a"])
    #expect(screens.wereOnMainThread == [true])
  }

  @Test func everyEventRunsItsEffectAndEveryAnswerArrives() {
    let screens = Screens()
    let store = makeStore(screens)
    store.send(event: .setRequest("a"))
    store.send(event: .setRequest("b"))

    screens.answers[1]("b1")
    screens.answers[0]("a1")

    #expect(screens.opened == ["a", "b"])
    #expect(store.state.values == ["b1", "a1"])
  }

  @Test func anAnswerInsideTheEffectIsReducedAfterTheCurrentEvent() {
    let screens = Screens()
    screens.answersAtOnce = true
    let store = makeStore(screens)

    store.send(event: .setRequest("a"))

    #expect(screens.valuesAfterAnswer == [[]], "the loop still works on the first event")
    #expect(store.state.values == ["a"])
  }

  @Test func anEffectThatWaitsForTheMainQueueDoesNotRunAfterTheStoreEnded() async {
    let screens = Screens()
    var store: Store<LaneState, LaneEvent>? = makeStore(screens)

    sendFromAnotherThread(.setRequest("a"), to: store!)
    store = nil
    await mainQueueIsDone()

    #expect(screens.opened == [])
  }

  @Test func aKeptSendDoesNotKeepTheStoreAlive() {
    let screens = Screens()
    var store: Store<LaneState, LaneEvent>? = makeStore(screens)
    let isReleased = { [weak store] in store == nil }
    store?.send(event: .setRequest("a"))

    store = nil

    #expect(isReleased())
    screens.answers[0]("late")
  }

  @Test func anAnswerForAClosedChildDoesNotReachTheNextOne() {
    let screens = Screens()
    let store = Store(initial: LaneParentState(child: LaneState()), machine: parentMachine(effect(screens)))
    store.send(event: .child(.setRequest("a")))
    screens.answers[0]("a1")
    #expect(store.state.child?.values == ["a1"])

    store.send(event: .close)
    store.send(event: .open(LaneState()))
    screens.answers[0]("late")

    #expect(store.state.child == LaneState())
  }

  // MARK: Helpers

  private func makeStore(_ screens: Screens) -> Store<LaneState, LaneEvent> {
    let store = Store(initial: LaneState(), machine: Machine<LaneState, LaneEvent> {
      laneReducer
      effect(screens)
    })
    screens.currentValues = { [weak store] in store?.state.values }
    return store
  }

  private func effect(_ screens: Screens) -> OnEventOnMain<LaneState, LaneEvent, String?> {
    OnEventOnMain(\.setRequest) { state, request, send in
      screens.open(request, state) { send(.response($0)) }
    }
  }

  /// Returns after the loop reduced the event. It blocks the main thread, so the main queue cannot run
  /// the effect before the test looks. The block holds the store weakly, so a test that drops its
  /// store ends it.
  private func sendFromAnotherThread(_ event: LaneEvent, to store: Store<LaneState, LaneEvent>) {
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global().async { [weak store] in
      store?.send(event: event)
      done.signal()
    }
    done.wait()
  }
}

/// The suite is not on the main actor on purpose: it checks that the test store reports this mistake.
struct OnEventOnMainOffTheMainActorTests {
  @Test func theTestFailsAndTheEffectDoesNotRun() async {
    let screens = OpenedCount()
    let store = TestStore(initial: LaneState(), machine: Machine<LaneState, LaneEvent> {
      laneReducer
      OnEventOnMain(\.setRequest) { _, _, _ in screens.add() }
    })

    withKnownIssue {
      store.send(.setRequest("a"))
    } matching: { issue in
      issue.comments.contains { $0.rawValue.contains("Mark the test or its suite `@MainActor`") }
    }
    await mainQueueIsDone()

    #expect(screens.value == 0)
    #expect(store.state.request == "a")
  }
}

private func mainQueueIsDone() async {
  await withCheckedContinuation { continuation in
    DispatchQueue.main.async { continuation.resume() }
  }
}

private final class OpenedCount: Sendable {
  private let count = Mutex(0)
  var value: Int { count.withLock { $0 } }
  func add() { count.withLock { $0 += 1 } }
}

/// Opens screens and keeps the way to answer for each.
@MainActor
private final class Screens {
  var opened: [String?] = []
  var states: [LaneState] = []
  var wereOnMainThread: [Bool] = []
  var answers: [@Sendable (String) -> Void] = []
  var answersAtOnce = false
  var currentValues: () -> [String]? = { nil }
  var valuesAfterAnswer: [[String]?] = []

  func open(_ request: String?, _ state: LaneState, answer: @escaping @Sendable (String) -> Void) {
    opened.append(request)
    states.append(state)
    wereOnMainThread.append(Thread.isMainThread)
    answers.append(answer)
    if answersAtOnce, let request {
      answer(request)
      valuesAfterAnswer.append(currentValues())
    }
  }
}
