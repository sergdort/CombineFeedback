import CasePaths
import CombineFeedback
import CombineFeedbackTest
import Foundation
import Observation
import Testing

@Suite
@MainActor
struct StoreBindingTests {
  @Test
  func aSendFromTheMainThreadUpdatesTheValueBeforeItReturns() {
    let store = Store(initial: Form(), machine: form)
    @StoreBinding<Form, FormEvent> var state: Form
    _state = StoreBinding(store)

    $state.send(.setName("a"))
    #expect(state.name == "a")

    store.send(event: .setName("ab"))
    #expect(state.name == "ab")
  }

  @Test
  func aBindingSetterUpdatesItsGetterAtOnce() {
    let binding = StoreBinding(Store(initial: Form(), machine: form))
    let name = binding.binding(for: \.name, event: FormEvent.setName)

    name.wrappedValue = "a"

    #expect(name.wrappedValue == "a")
  }

  @Test
  func aSendFromAnotherThreadUpdatesTheValueOnTheMainThread() async {
    let store = Store(initial: Form(), machine: form)
    let binding = StoreBinding(store)

    let changedOnMainThread = await withCheckedContinuation { continuation in
      withObservationTracking {
        _ = binding.wrappedValue
      } onChange: {
        continuation.resume(returning: Thread.isMainThread)
      }
      DispatchQueue.global().async { store.send(event: .setName("a")) }
    }

    #expect(changedOnMainThread)
    #expect(binding.wrappedValue.name == "a")
  }

  @Test
  func aLateStateFromAnotherThreadDoesNotReplaceANewerOne() async {
    let store = Store(initial: Form(), machine: form)
    let binding = StoreBinding(store)

    // The send ends before this call returns; its update waits in the main queue.
    sendFromABackgroundThread(.setName("old"), to: store)
    #expect(binding.wrappedValue.name == "")

    binding.send(.setName("new"))
    #expect(binding.wrappedValue.name == "new")

    // The main queue is serial: this block runs after the update that waits.
    await withCheckedContinuation { continuation in
      DispatchQueue.main.async { continuation.resume() }
    }
    #expect(binding.wrappedValue.name == "new")
  }

  /// The update from another thread runs outside the drain. The observer of the value sends in
  /// the middle of that update: the newer state must not be overwritten by the older one.
  @Test
  func aSendFromAnObserverOfTheValueDuringALateUpdateKeepsTheNewestState() async {
    let store = Store(initial: Form(), machine: form)
    let binding = StoreBinding(store)
    withObservationTracking {
      _ = binding.wrappedValue
    } onChange: {
      store.send(event: .setAge(2))
    }

    sendFromABackgroundThread(.setName("a"), to: store)
    await withCheckedContinuation { continuation in
      DispatchQueue.main.async { continuation.resume() }
    }

    #expect(store.state == Form(name: "a", age: 2))
    #expect(binding.wrappedValue == store.state)
  }

  @Test
  func aDuplicateStateDoesNotNotifyTheView() {
    let store = Store(initial: Form(), machine: form)
    let binding = StoreBinding(store, removeDuplicates: { $0.name == $1.name })
    let changes = LockedCounter()
    withObservationTracking {
      _ = binding.wrappedValue
    } onChange: {
      _ = changes.increment()
    }

    binding.send(.setAge(1))
    #expect(changes.value == 0)
    #expect(binding.wrappedValue.age == 0)

    binding.send(.setName("a"))
    #expect(changes.value == 1)
    #expect(binding.wrappedValue == Form(name: "a", age: 1))
  }

  @Test
  func aScopedBindingSendsParentEventsAndReadsItsPart() {
    let binding = StoreBinding(Store(initial: Form(), machine: form))
    let name: StoreBinding<String, String> = binding.scoped(to: { $0.name }, event: FormEvent.setName)

    name.send("a")

    #expect(name.wrappedValue == "a")
    #expect(binding.wrappedValue.name == "a")
  }

  // The next tests pin the rule that a state reduced on the main thread reaches the value inline:
  // a follow-up event that the drain makes must not wait for a turn of the main queue. The effect
  // executor is never run, so only work inside the drain can make these states.

  @Test
  func aSynchronousOnChangeFollowUpEventUpdatesTheValueBeforeSendReturns() {
    let store = Store(
      initial: Form(),
      machine: Machine<Form, FormEvent> {
        form
        OnChange(of: \.name) { name in .setGreeting("Hello, \(name)") }
      },
      effects: TestEffectExecutor()
    )
    let binding = StoreBinding(store)

    binding.send(.setName("a"))

    #expect(binding.wrappedValue == Form(name: "a", greeting: "Hello, a"))
  }

  @Test
  func aSynchronousOnEventFollowUpEventUpdatesTheValueBeforeSendReturns() {
    let store = Store(
      initial: Form(),
      machine: Machine<Form, FormEvent> {
        form
        OnEvent(\.setName) { name in .setGreeting("Hello, \(name)") }
      },
      effects: TestEffectExecutor()
    )
    let binding = StoreBinding(store)

    binding.send(.setName("a"))

    #expect(binding.wrappedValue == Form(name: "a", greeting: "Hello, a"))
  }

  @Test
  func aSendFromAListenerInsideTheDrainUpdatesTheValueWithNoQueueHop() {
    let store = Store(initial: Form(), machine: form, effects: TestEffectExecutor())
    let binding = StoreBinding(store)
    let changedOnMainThread = LockedArray<Bool>()
    withObservationTracking {
      _ = binding.wrappedValue
    } onChange: {
      changedOnMainThread.append(Thread.isMainThread)
    }
    // The store calls the observers in the order they were added, so the binding receives each
    // state before this listener does.
    let shownInsideTheDrain = LockedArray<Form>()
    let observation = store.observe { state in
      MainActor.assumeIsolated { shownInsideTheDrain.append(binding.wrappedValue) }
      if state == Form(name: "a") { store.send(event: .setAge(1)) }
    }

    binding.send(.setName("a"))

    // This function has no suspension point, so the main queue did not run a block.
    #expect(binding.wrappedValue == Form(name: "a", age: 1))
    #expect(changedOnMainThread.values == [true])
    #expect(shownInsideTheDrain.values == [Form(), Form(name: "a"), Form(name: "a", age: 1)])
    observation.cancel()
  }

  @Test
  func aChainOfRecursiveEventsEndsOnTheLastStateAndNoStateArrivesLater() async {
    let store = Store(
      initial: Walk(),
      machine: Machine<Walk, WalkEvent> {
        walk
        OnEvent(\.advance) { step in step < 3 ? .advance(step + 1) : .finish }
      },
      effects: TestEffectExecutor()
    )
    let binding = StoreBinding(store)
    // Added after the binding, so the binding receives each state first.
    let shownInsideTheDrain = LockedArray<Walk>()
    let observation = store.observe { _ in
      MainActor.assumeIsolated { shownInsideTheDrain.append(binding.wrappedValue) }
    }

    binding.send(.advance(1))

    // No suspension point up to here: every state of the chain arrived inside `send`.
    let last = Walk(step: 3, isFinished: true)
    #expect(binding.wrappedValue == last)
    #expect(
      shownInsideTheDrain.values == [Walk(), Walk(step: 1), Walk(step: 2), Walk(step: 3), last]
    )

    let lateChanges = LockedCounter()
    withObservationTracking {
      _ = binding.wrappedValue
    } onChange: {
      _ = lateChanges.increment()
    }
    // The main queue is serial: a block that a state of the chain had queued runs before this one.
    await withCheckedContinuation { continuation in
      DispatchQueue.main.async { continuation.resume() }
    }
    #expect(lateChanges.value == 0)
    #expect(binding.wrappedValue == last)
    observation.cancel()
  }
}

/// Runs the send on a real background thread (`DispatchQueue.global().sync` would run it on the
/// calling thread) and joins the thread. Not async, because `DispatchGroup.wait()` is not
/// available in an async context.
private func sendFromABackgroundThread<State: Sendable, Event: Sendable>(
  _ event: Event,
  to store: Store<State, Event>
) {
  let sent = DispatchGroup()
  sent.enter()
  Thread.detachNewThread {
    #expect(!Thread.isMainThread)
    store.send(event: event)
    sent.leave()
  }
  sent.wait()
}

private struct Form: Equatable, Sendable {
  var name = ""
  var age = 0
  var greeting = ""
}

@CasePathable
private enum FormEvent: Sendable {
  case setName(String)
  case setAge(Int)
  case setGreeting(String)
}

private let form = Reducer<Form, FormEvent> { state, event in
  switch event {
  case let .setName(name): state.name = name
  case let .setAge(age): state.age = age
  case let .setGreeting(greeting): state.greeting = greeting
  }
}

private struct Walk: Equatable, Sendable {
  var step = 0
  var isFinished = false
}

@CasePathable
private enum WalkEvent: Sendable {
  case advance(Int)
  case finish
}

private let walk = Reducer<Walk, WalkEvent> { state, event in
  switch event {
  case let .advance(step): state.step = step
  case .finish: state.isFinished = true
  }
}
