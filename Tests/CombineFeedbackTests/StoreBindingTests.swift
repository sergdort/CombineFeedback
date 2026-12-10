import CombineFeedback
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

    // The background send ends before `sync` returns; its update waits in the main queue.
    DispatchQueue.global().sync { store.send(event: .setName("old")) }
    binding.send(.setName("new"))
    #expect(binding.wrappedValue.name == "new")

    // The main queue is serial: this block runs after the update that waits.
    await withCheckedContinuation { continuation in
      DispatchQueue.main.async { continuation.resume() }
    }
    #expect(binding.wrappedValue.name == "new")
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
}

private struct Form: Equatable, Sendable {
  var name = ""
  var age = 0
}

private enum FormEvent: Sendable {
  case setName(String)
  case setAge(Int)
}

private let form = Reducer<Form, FormEvent> { state, event in
  switch event {
  case let .setName(name): state.name = name
  case let .setAge(age): state.age = age
  }
}
