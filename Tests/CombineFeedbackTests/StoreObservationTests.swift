import CombineFeedback
import Testing

@Suite
struct StoreObservationTests {
  // MARK: observe

  @Test
  func observeDeliversTheCurrentStateThenEveryStateBeforeSendReturns() {
    let store = Store(initial: 0, machine: counter)
    let log = LockedArray<Int>()

    let observation = store.observe { log.append($0) }
    #expect(log.values == [0])

    store.send(event: .add(1))
    #expect(log.values == [0, 1])

    store.send(event: .add(0))
    store.send(event: .add(2))
    #expect(log.values == [0, 1, 1, 3])
    observation.cancel()
  }

  @Test
  func observeQueuesASendFromTheListenerAndReducesItInOrder() {
    let store = Store(initial: 0, machine: counter)
    let log = LockedArray<String>()

    let observation = store.observe { [weak store] state in
      log.append("enter \(state)")
      if state == 1 { store?.send(event: .add(10)) }
      log.append("leave \(state)")
    }
    store.send(event: .add(1))

    #expect(log.values == ["enter 0", "leave 0", "enter 1", "leave 1", "enter 11", "leave 11"])
    observation.cancel()
  }

  @Test
  func observeDeliversEachStateBeforeTheEffectsSeeIt() {
    let log = LockedArray<String>()
    let store = Store(
      initial: 0,
      machine: Machine<Int, CounterEvent> {
        counter
        SideEffect(synchronous: { state, _ in log.append("effect \(state)") })
      }
    )

    let observation = store.observe { log.append("listener \($0)") }
    store.send(event: .add(1))

    #expect(log.values == ["listener 0", "listener 1", "effect 1"])
    observation.cancel()
  }

  @Test
  func cancelStopsDelivery() {
    let store = Store(initial: 0, machine: counter)
    let log = LockedArray<Int>()
    let observation = store.observe { log.append($0) }

    observation.cancel()
    store.send(event: .add(1))
    observation.cancel()

    #expect(log.values == [0])
  }

  @Test
  func droppingTheObservationStopsDelivery() {
    let store = Store(initial: 0, machine: counter)
    let log = LockedArray<Int>()
    var observation: StoreObservation? = store.observe { log.append($0) }
    store.send(event: .add(1))

    observation = nil
    store.send(event: .add(1))

    #expect(observation == nil)
    #expect(log.values == [0, 1])
  }

  @Test
  func aListenerCanCancelItsOwnObservation() {
    let store = Store(initial: 0, machine: counter)
    let log = LockedArray<Int>()
    let observation = LockedArray<StoreObservation>()
    observation.append(
      store.observe { state in
        log.append(state)
        if state == 1 { observation.values.first?.cancel() }
      }
    )

    store.send(event: .add(1))
    store.send(event: .add(1))

    #expect(log.values == [0, 1])
  }

  @Test
  func observeOnAScopedStoreDeliversTheProjection() {
    let store = Store(initial: 0, machine: counter)
    let scoped: Store<String, Int> = store.scope(getValue: { "value \($0)" }, event: CounterEvent.add)
    let log = LockedArray<String>()

    let observation = scoped.observe { log.append($0) }
    scoped.send(event: 2)

    #expect(log.values == ["value 0", "value 2"])
    observation.cancel()
  }

  // MARK: states

  @Test
  func statesStartsWithTheCurrentStateThenDeliversNewStates() async {
    let store = Store(initial: 0, machine: counter)
    store.send(event: .add(5))
    var states = store.states.makeAsyncIterator()

    #expect(await states.next(isolation: #isolation) == 5)

    store.send(event: .add(1))
    #expect(await states.next(isolation: #isolation) == 6)
  }

  @Test
  func statesKeepsOnlyTheNewestStateForASlowReader() async {
    let store = Store(initial: 0, machine: counter)
    var states = store.states.makeAsyncIterator()

    store.send(event: .add(1))
    store.send(event: .add(1))
    store.send(event: .add(1))
    #expect(await states.next(isolation: #isolation) == 3)

    store.send(event: .add(1))
    #expect(await states.next(isolation: #isolation) == 4)
  }

  @Test
  func eachIterationOfStatesGetsItsOwnStream() async {
    let store = Store(initial: 0, machine: counter)
    let states = store.states
    var first = states.makeAsyncIterator()
    #expect(await first.next(isolation: #isolation) == 0)

    store.send(event: .add(1))
    var second = states.makeAsyncIterator()

    #expect(await first.next(isolation: #isolation) == 1)
    #expect(await second.next(isolation: #isolation) == 1)
  }

  @Test
  func statesEndsWhenTheStoreIsDropped() async {
    var store: Store<Int, CounterEvent>? = Store(initial: 0, machine: counter)
    var states = store.unsafelyUnwrapped.states.makeAsyncIterator()
    #expect(await states.next(isolation: #isolation) == 0)

    store = nil

    #expect(store == nil)
    #expect(await states.next(isolation: #isolation) == nil)
  }

  @Test
  func statesOfADroppedStoreEndsAtOnce() async {
    var store: Store<Int, CounterEvent>? = Store(initial: 0, machine: counter)
    let states = store.unsafelyUnwrapped.states
    store = nil
    var iterator = states.makeAsyncIterator()

    #expect(store == nil)
    #expect(await iterator.next(isolation: #isolation) == nil)
  }

  @Test
  func droppingTheIteratorStopsTheObservation() async {
    let store = Store(initial: 0, machine: counter)
    let projected = LockedArray<Int>()
    let scoped = store.scope(getValue: { state -> Int in
      projected.append(state)
      return state
    })

    do {
      var states = scoped.states.makeAsyncIterator()
      #expect(await states.next(isolation: #isolation) == 0)
    }
    store.send(event: .add(1))

    #expect(projected.values == [0])
  }
}

private enum CounterEvent: Sendable {
  case add(Int)
}

private let counter = Reducer<Int, CounterEvent> { state, event in
  switch event {
  case let .add(value): state += value
  }
}
