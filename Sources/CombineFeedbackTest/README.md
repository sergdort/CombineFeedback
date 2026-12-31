# CombineFeedbackTest

Testing for CombineFeedback state machines.

`CombineFeedbackTest` drives the **real** `Store` and feedback loop, with
dependencies replaced through your machine's initializer. A test has one shape:

```swift
store.send(.fetchNext)          // 1. send an event
store.runCurrent()        // 2. run the effects
#expect(store.state.movies == [Movie(id: 1)])   // 3. read the state
```

There is no polling, no timeout, and no predicate to wait for. The test decides
when effects run, so the state it reads is always the same.

## Philosophy: test the destination, not the journey

A `TestStore` test answers one question: *given these events, did the system
arrive at the state the user would see, and did it call the dependencies it
should have?*

- **Destination, not journey.** You assert the states that are real product
  requirements (a spinner appears, then data loads), not every intermediate
  transition. Tests stay readable and survive refactors of *how* the machine
  gets there.
- **Side effects are asserted by your mocks.** Inject stubs/spies through the
  machine's initializer and assert on them (e.g. "fetch was called once").
- **Real loop, high fidelity.** The reducer *and* the feedbacks run, so a test
  catches mis-wired feedbacks (wrong key path, wrong event), not just reducer
  logic.

## Setup

Add the product to your test target:

```swift
.testTarget(
  name: "MyFeatureTests",
  dependencies: [
    "MyFeature",
    .product(name: "CombineFeedbackTest", package: "CombineFeedback"),
  ]
)
```

## API

```swift
let store = TestStore(initial: State, machine: SomeMachine)

store.send(_ event: Event)      // reduce the event, queue its effects
store.runCurrent()        // run every ready effect until each one waits
store.state                     // the current state
store.effects                   // the TestEffectExecutor that runs the effects
store.store                     // the production Store, for example to scope it

TestEffectExecutor()                     // runs the ready effects in the order they became ready
TestEffectExecutor(order: .seeded(42))   // runs them in a random order that repeats for the seed
```

- **Effects run only in `runCurrent()`.** A `TestStore` owns a `TestEffectExecutor`, a
  serial, manual executor. `send` reduces the event and queues the effects it starts; it
  does not run them. `runCurrent()` runs every ready effect until each one waits again
  (on a gate, a clock sleep, a stream) and reduces every event they sent. Effects that
  those events start run too. After it returns, a plain `#expect(store.state ...)` is safe.
- **`send` is synchronous.** `TestStore` reduces an event on the thread that sends it, like
  a production `Store`. When `send` returns, the loop has reduced the event and started its
  feedbacks. Events that synchronous feedbacks send have also reduced. No event reduces
  between two lines of synchronous test code.
- **A gate release, a clock advance, or an `AsyncStream` yield only makes a task ready.**
  Call `runCurrent()` after each one to run it.
- **`runCurrent()` is synchronous.** It never waits for other executors.
- **A cancel is synchronous.** When an event replaces an effect, removes a child, or the
  test releases the store, the effect's task is cancelled and its cancellation handlers
  have run when `send` returns. The cancelled effect itself runs to its end in the next
  `runCurrent()`.
- **A released `TestStore` leaves nothing behind.** When the test releases the test store,
  it runs the cancelled effects to their end. A test that uses a `TestEffectExecutor` with
  a plain `Store` calls `runCurrent()` once more after it releases the store.

## Job order

`runCurrent()` runs the ready jobs first in, first out. This shows one order only. Two
effects that are ready at the same time run in the other order on a real executor.

Most tests need only the default. A test of a rule that must hold in every order can run
many seeds:

```swift
for seed in 0 ..< 1000 {
  let store = TestStore(
    initial: Search.State(),
    machine: Search(fetch: fetch),
    effects: TestEffectExecutor(order: .seeded(UInt64(seed)))
  )
  // ... send, runCurrent, then check a rule that holds in every order.
  // Put the seed in the failure message: the same seed gives the same order.
}
```

## What `TestStore` does not support

`TestStore` supports only work that stays on its effect executor. It has no way to
wait for work that leaves the executor, so a test of such work cannot be
deterministic:

| Work | Why it leaves the executor | What to do |
|---|---|---|
| A `@MainActor` effect, or an effect that calls a `@MainActor` closure | The main actor has its own executor, and the test holds it | Keep machine contracts nonisolated and `async`. The caller that needs the main actor marks its own closure `@MainActor` in production; the test passes a nonisolated fake |
| An actor with a custom executor | The same | Inject it behind a protocol and pass a fake |
| An unstructured `Task {}` or `Task.detached` inside an effect or a dependency | It does not inherit the effect executor (SE-0417) | Do the work in the effect itself, or in a structured child task |
| A callback on a real queue, a timer, real I/O | Another thread answers at an unknown time | Inject the dependency and pass a fake that answers on the calling thread |

Closures that you write in a `@MainActor` test inherit `@MainActor` unless the
parameter type is `@Sendable`. Make fakes nonisolated: a `Sendable` class with a
lock, or `@Sendable` closures.

## A worked example

A fetch + pagination machine, with `fetch` mocked through the initializer:

```swift
struct Movies: StateMachine {
  let fetch: @Sendable (Int) async throws -> [Movie]
  // ... State (idle / loading / loaded), Event, reducer, OnChange(of: \.nextPage) ...
}

@Test
func appearingLoadsMovies() {
  let store = TestStore(
    initial: Movies.State(),
    machine: Movies(fetch: { page in [Movie(id: page)] })   // immediate mock
  )

  store.send(.fetchNext)
  store.runCurrent()

  #expect(store.state.status == .idle)
  #expect(store.state.movies == [Movie(id: 1)])
}
```

The framework needs no `State: Equatable`. You will often want it for your own
assertions.

## Three ways to test

### 1. Destination: assert the end state

```swift
store.send(.fetchNext)
store.runCurrent()
#expect(store.state.movies == [Movie(id: 1)])
```

### 2. Waiting states: read the state between `send` and `runCurrent()`

A state that the machine leaves when an effect answers (a spinner) is the state
right after `send`. The effect has not run yet, so the read has no race:

```swift
store.send(.fetchNext)
#expect(store.state.status == .loading)   // the spinner must appear...

store.runCurrent()
#expect(store.state.status == .idle)      // ...before data lands
```

To hold an effect in the middle of its work, give the fake a gate. Release the
gate, then call `runCurrent()`.

### 3. Asserting side effects

The framework asserts *state*; your injected mock asserts *calls*:

```swift
let calls = LockedCount()
let store = TestStore(
  initial: Movies.State(),
  machine: Movies(fetch: { page in calls.increment(); return [Movie(id: page)] })
)

store.send(.fetchNext)
store.runCurrent()
#expect(calls.value == 1)   // fetched exactly once
```

## Time and clocks

Time is a dependency of the machine. For debounce, throttle, and polling, inject
a clock through the machine's initializer. In the test, pass a test clock (for
example `TestClock` from swift-clocks), advance it, then call `runCurrent()`:

```swift
let clock = TestClock()
let store = TestStore(initial: Search.State(), machine: Search(fetch: ..., clock: clock))

store.send(.queryChanged("sw"))
store.runCurrent()                        // the effect starts and sleeps on the clock
#expect(store.state.results.isEmpty)

await clock.advance(by: .milliseconds(300))     // the sleep ends: the effect is ready
store.runCurrent()                        // the effect runs to its end
#expect(store.state.results == ["swift"])
```

> **Order matters:** call `runCurrent()` before you advance the clock. An effect
> that has not started has not asked the clock to sleep, so the advance does not
> reach it.

## When a test fails

`runCurrent()` never waits, so a wrong state shows as a failed assertion at once.
The usual causes:

- The feedback observes the wrong state or event, so the effect never starts.
- The effect waits for something the test did not provide: a gate that is not
  released, a clock that is not advanced, a stream that did not yield.
- The effect left the executor (see "What `TestStore` does not support").
  `store.effects.pendingJobCount` is 0, but the state did not change.

## Notes

- `TestStore` is not tied to any actor, and it is not `Sendable`: use it from one place.
  It drives the production `Store`, so anything that stays on the effect executor in
  production can be tested here. A machine whose synchronous effects need the main thread
  (for example `MainActor.assumeIsolated` in a synchronous `SideEffect`) must be tested
  from a `@MainActor` test. The same holds for `OnEventOnMain`, and the test store
  checks it: when the test sends from another thread, the effect does not run and the test
  fails with a message.
- To record every state, add a listener: `store.store.observe { states.append($0) }`.
