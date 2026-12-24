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

try checkEffectOrders(.reorderings(upTo: 2)) { run in ... }   // runs the body once for each effect order
await suspending { ... }                                      // lets other effects run around a fake's work
```

- **Effects run only in `runCurrent()`.** A `TestStore` owns a `TestEffectExecutor`, a
  serial, manual executor. `send` reduces the event and queues the effects it starts; it
  does not run them. `runCurrent()` runs every ready effect until each one waits again
  (on a gate, a clock sleep, a stream) and reduces every event they sent. Effects that
  those events start run too. After it returns, a plain `#expect(store.state ...)` is safe.
  In a [`checkEffectOrders`](#check-effect-orders) run, `send` can also run a ready job
  before it reduces the event.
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

Most tests need only the default. For a rule that must hold in every order, use
[`checkEffectOrders`](#check-effect-orders). A seeded order is a cheaper, random sample:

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

## Check effect orders

`checkEffectOrders` runs one test body again and again, each time with another order of
the effects. It stops at the first order that breaks a rule of the body. The error shows
the sends and the effect jobs of that run, in order.

### When to use it

Use it when two or more effects can be in progress at the same time, and a rule must hold
whichever one finishes first. Examples: a save and a reload, two saves of the same item,
a search for an old query and one for a new query.

Do not use it for an ordinary test. A machine that runs one effect at a time needs only
`TestStore`. It does not fix a flaky test: a test is flaky because something is outside
the control of the test, and the search needs a body that does the same thing each time.

### Example

The editor saves each new title. The rule: the server has the last title.

```swift
import CasePaths
import CombineFeedback

protocol Books: Sendable {
  func save(_ title: String) async
}

struct Editor: StateMachine {
  let books: any Books

  struct State: Sendable {
    var title: String?
  }

  @CasePathable
  enum Event: Sendable {
    case rename(String)
    case saved
  }

  @StateMachineBuilder<State, Event>
  var body: some StateMachine<State, Event> {
    Reducer<State, Event> { state, event in
      if case let .rename(title) = event { state.title = title }
    }
    OnEventMerged(\.rename) { [books] title in
      await books.save(title)
      return .saved
    }
  }
}
```

The test has a fake that keeps the data, and a rule about that data:

```swift
import CombineFeedbackTest
import os
import Testing

final class BooksFake: Books {
  private let books = OSAllocatedUnfairLock(initialState: [String]())

  var saved: [String] { books.withLock { $0 } }

  func save(_ title: String) async {
    await suspending {
      books.withLock { $0.append(title) }
    }
  }
}

@Test
func theServerHasTheLastTitle() throws {
  try checkEffectOrders(.reorderings(upTo: 2)) { run in
    let books = BooksFake()                       // new data for each run
    let store = TestStore(
      initial: Editor.State(),
      machine: Editor(books: books),
      effects: run.effects                        // the search controls this executor
    )

    store.send(.rename("Dune"))
    store.send(.rename("Dune Messiah"))
    store.runCurrent()

    try run.check(books.saved.last == "Dune Messiah", "the server has an old title")
  }
}
```

This test fails. In the order that `TestStore` uses by default, the saves arrive in
order. In another order, the second save arrives first, and the old title wins. The
correction is to save one title at a time:

```swift
OnChangeConflated(of: \.title) { [books] title in
  await books.save(title)
  return .saved
}
```

The test then passes: no run with a budget of two reorderings breaks the rule.

### Use a fake with data, not a fixed answer

A rule about effect order usually needs a fake that keeps data, for example an array
of books that `save` changes and `load` reads. A mock with fixed answers is not enough:
a fixed answer is the same for an old read and for a new read, so the test cannot tell a
stale result from a correct one. When the calls do not depend on each other, a plain stub
is enough.

The fake must also suspend. The search changes the order only where an effect suspends.
A double that answers at once runs "read, then write" as one step, so **the test passes
and misses the race**. There are two ways to add the pauses.

A handwritten fake wraps each piece of work in `suspending`, as `BooksFake` above does.
`suspending` calls `Task.yield()` before and after the work, also after work that throws.

A [Mockable](https://github.com/Kolos65/Mockable) mock gets the pauses from a wrapper.
Put `@Suspending` on the protocol, in the module that declares it:

```swift
import CombineFeedbackMacros
import Mockable

@Mockable
@Suspending
protocol Books: Sendable {
  func save(_ title: String) async
}
```

The macro writes `SuspendingBooks`. In the body of the test, give the mock its data, and
pass the wrapper to the machine:

```swift
let books = OSAllocatedUnfairLock(initialState: [String]())
let mock = MockBooks()
given(mock).save(.any).willProduce { title in
  books.withLock { $0.append(title) }
}
let machine = Editor(books: SuspendingBooks(mock))
// ... send, runCurrent, then:
try run.check(books.withLock { $0.last } == "Dune Messiah", "the server has an old title")
```

The module that declares the protocol depends on the `CombineFeedbackMacros` product.
The wrapper exists only with the compilation condition `MOCKING`, as the mock does:

```swift
.target(
  name: "MyFeature",
  dependencies: [
    .product(name: "CombineFeedbackMacros", package: "CombineFeedback"),
  ],
  swiftSettings: [.define("MOCKING", .when(configuration: .debug))]
)
```

`@Suspending` supports protocols with `async` and synchronous methods, and with `get`
and `get set` properties. It gives an error for actor and `@objc` protocols, static
members, associated types, initializers, subscripts, `async` or throwing properties,
`Self` requirements, and variadic, `@autoclosure`, or parameter pack parameters. A macro
does not see the requirements that a protocol inherits from another protocol, so the
wrapper of such a protocol does not compile.

### What the search does

A **reordering** is one change of the default order: an effect job or a send runs earlier or
later than its turn.

- The first run is the order of an ordinary `TestStore`.
- A run has a choice when `runCurrent()` has two or more jobs that wait. The default is the
  oldest job. The search can run another ready job first. It can also make the oldest job
  wait until no other job is ready. A job that the search makes wait can stay behind any
  number of steps for one reordering.
- A run also has a choice when the test calls `send` while jobs are ready. The default is
  to send the event now. The other choices run a ready job first. The sent event still
  reduces before `send` returns.
- The search does all runs with no reordering first, then all runs with one, and so on. So
  the failure that it reports has the fewest reorderings that the search found.
- Several test stores in one body can use `run.effects`.
- An `async` body works too: `try await checkEffectOrders(...) { run in ... }`.

### The number of reorderings

`.reorderings(upTo: n)` is a search budget. It is not a list of orders. It promises only
this:

- each run is an order that the real loop can produce;
- a larger count includes the orders of a smaller count;
- the same body gives the same runs.

A later version can find more orders for the same count, and the number of runs can change.
Start with `.reorderings(upTo: 2)`: the number of runs grows very fast. `.every` has no
bound. It runs every order of the effect jobs and the sends. For a small body, it can need
fewer runs than a large count.

### A call that is still in flight

`runCurrent()` leaves nothing ready to run. A fake that only suspends with `suspending` has
answered when `runCurrent()` returns. To test what happens while a call is in flight, make
the fake wait on a test clock or a gate. This fake sleeps on a `TestClock` from swift-clocks:

```swift
import Clocks

final class SleepingBooks: Books {
  private let books = OSAllocatedUnfairLock(initialState: [String]())
  let clock = TestClock()

  var saved: [String] { books.withLock { $0 } }

  func save(_ title: String) async {
    try? await clock.sleep(for: .seconds(1))
    books.withLock { $0.append(title) }
  }
}

@Test
func theServerGetsTheTitlesInOrder() async throws {
  try await checkEffectOrders(.reorderings(upTo: 2)) { run in
    let books = SleepingBooks()
    let store = TestStore(
      initial: Editor.State(),
      machine: Editor(books: books),
      effects: run.effects
    )

    store.send(.rename("Draft 1"))
    store.runCurrent()                        // the first save is in flight
    store.send(.rename("Draft 2"))
    store.runCurrent()
    await books.clock.advance(by: .seconds(1))  // the answers are ready, not delivered
    store.send(.rename("Draft 3"))            // the search can deliver an answer first
    for _ in 1...3 {
      store.runCurrent()
      await books.clock.advance(by: .seconds(1))
    }

    try run.check(
      books.saved == books.saved.sorted() && books.saved.last == "Draft 3",
      "the server got the titles in a wrong order"
    )
  }
}
```

With `OnEventMerged`, this test fails: the second save can end before the first one. With
`OnChangeConflated`, it passes.

The search throws an `EffectOrderFailure` when:

- `run.check` fails, also when the body catches the error;
- the body throws an error (the `CancellationError` of a cancelled test passes through);
- it reaches `limit` (10 000 runs by default) and has orders left, so it did not check
  every order;
- the body has one order only, so nothing competes. Usually a double does not suspend:
  use `suspending` or `@Suspending`;
- two runs offer different choices for the same steps, so the body is not deterministic;
- a run does not go idle.

### Limits

- A pass is evidence, not proof, and only for the events and the data of the body. No run
  of the search broke the rule. An order that the search did not run can break it.
- The search checks a rule only where the body calls `run.check`.
- The search changes only the order of effect jobs and sends. It does not choose what a
  fake answers, or how far a test clock advances.
- `TestEffectExecutor` cannot see work that leaves it (see
  [What `TestStore` does not support](#what-teststore-does-not-support)).
- A method that returns a stream and is not `async` gets no pauses, from `suspending` or
  from `@Suspending`. Put the pauses in the stream of the fake.
- In a fake method with `throws(Failure)`, state the type of the closure:
  `suspending { () async throws(Failure) -> Book in ... }`. Without it, Swift infers
  `any Error`.
- A Mockable call without a stub can stop the test process with `fatalError`. No failure
  of the search appears then.
- The body must be deterministic. Make the fakes and the store inside the body, and do
  not use real time.
- A job that the search makes wait has no bound on that wait. So an effect that polls for
  another effect, without a gate or a clock, fails as "did not go idle".
- A job that never suspends, or a synchronous feedback cycle inside `send`, still hangs
  the test.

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
  from a `@MainActor` test.
- To record every state, add a listener: `store.store.observe { states.append($0) }`.
