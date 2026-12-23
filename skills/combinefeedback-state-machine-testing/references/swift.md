# CombineFeedback State Machine Testing: Swift Reference

Load this file for Swift (iOS) work. `SKILL.md` explains each concept. This file shows
the Swift code for it. Headings match the headings in `SKILL.md`.

## Verify Before Compile-Ready Code

The destination-testing API ships in a separate product, `CombineFeedbackTest`, which the
test target must depend on:

```swift
.testTarget(
  name: "MyFeatureTests",
  dependencies: [
    "MyFeature",
    .product(name: "CombineFeedbackTest", package: "CombineFeedback"),
  ]
)
```

Primitives to expect:

- `TestStore(initial:machine:)`: wraps the real `Store` and feedback loop. Its effects
  run on a `TestEffectExecutor`, only inside `runCurrent()`.
- `store.send(_ event:)`: drives the loop exactly as production would. It reduces the
  event and queues the effects; it does not run them.
- `store.runCurrent()`: runs every ready effect until each one waits again, and
  reduces every event they sent.
- `store.state`: the current state.
- `checkEffectOrders(.reorderings(upTo: 2)) { run in }`: runs the body once for each
  effect order. Pass `run.effects` to each `TestStore`, and check with `run.check`.
- `suspending { }`: lets other effects run before and after the work of a fake.
- `@Suspending`: from the separate product `CombineFeedbackMacros`.
- `Reducer` is `public` with `callAsFunction`, so a reducer exposed as a property
  can be invoked directly and synchronously in a test.

There is no `wait`, no timeout, and no predicate to wait for.

## Two Tiers Of Verification

### Tier 1: Reducer Transition Tests

The reducer is a pure `(inout State, Event) -> Void`. Expose it as a `static`/`var`
property and drive it directly:

```swift
func test_didLoad_appends_and_returns_to_idle() {
  var state = Movies.State(status: .loading)
  Movies.reducer(&state, .didLoad([Movie(id: 1)]))   // exposed as a property
  XCTAssertEqual(state.status, .idle)
  XCTAssertEqual(state.movies, [Movie(id: 1)])
}
```

### Tier 2: TestStore Destination Tests

```swift
@Test
func fetchNextLoadsMovies() {
  let store = TestStore(
    initial: Movies.State(),
    machine: Movies(fetch: { page in [Movie(id: page)] })   // immediate stub
  )

  store.send(.fetchNext)
  store.runCurrent()

  #expect(store.state.status == .idle)
  #expect(store.state.movies == [Movie(id: 1)])
}
```

The example injects the double through the initializer. Use `@Dependency` or another
mechanism instead when the app resolves dependencies that way.

## Effect Order Checks

### How To Write One

```swift
@Test
func deletedBookStaysDeleted() throws {
  try checkEffectOrders(.reorderings(upTo: 2)) { run in
    let books = BooksFake(books: ["Dune"])        // new data for each run
    let store = TestStore(
      initial: Shelf.State(),
      machine: Shelf(books: books),
      effects: run.effects
    )

    store.send(.delete("Dune"))
    store.send(.refresh)
    store.runCurrent()

    try run.check(!store.state.titles.contains("Dune"), "a deleted book is shown")
  }
}
```

For a Mockable mock, put `@Suspending` next to `@Mockable` on the protocol, and pass
`SuspendingBooks(mock)` to the machine. The target of the protocol depends on
`CombineFeedbackMacros` and defines `MOCKING` in debug builds.

`suspending` does not keep a typed error. In a fake method with `throws(Failure)`, call
`await Task.yield()` before and after the work, also after it throws.

### Fake Parity

```swift
// Copies `DatabaseBooks`: `delete` of an unknown title does nothing, and `all`
// returns the titles in the order in which they were added.
final class BooksFake: Books {
  private let books: OSAllocatedUnfairLock<[String]>

  init(books: [String]) {
    self.books = OSAllocatedUnfairLock(initialState: books)
  }

  func delete(_ title: String) async {
    await suspending { books.withLock { $0.removeAll { $0 == title } } }
  }

  func all() async -> [String] {
    await suspending { books.withLock { $0 } }
  }
}

// One contract, run against both implementations.
func checkBooksContract(_ books: any Books) async {
  await books.delete("Emma")
  #expect(await books.all() == ["Dune"])
}

@Test
func fakeKeepsTheContract() async {
  await checkBooksContract(BooksFake(books: ["Dune"]))
}

@Test
func databaseKeepsTheContract() async throws {
  await checkBooksContract(try DatabaseBooks.inMemory(books: ["Dune"]))
}
```

## TestStore Workflow

### runCurrent Rules

```swift
let gate = AsyncGate()                         // a fake holds the effect here
let store = TestStore(initial: .init(), machine: Movies(fetch: { page in
  await gate.wait()
  return [Movie(id: page)]
}))

store.send(.fetchNext)
store.runCurrent()                       // the effect runs until the gate
#expect(store.state.status == .loading)

await gate.open()                              // only makes the effect ready
store.runCurrent()                       // the effect runs to its end
#expect(store.state.status == .idle)
```

Type fakes as `@Sendable` closures or `Sendable` classes. A closure literal written in a
`@MainActor` test inherits `@MainActor` unless its parameter type is `@Sendable`, and an
effect that calls it leaves the test executor.

### Substitute Dependencies With Test Doubles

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

### Ordered Waypoints When Order Is A Requirement

A waiting state such as `.loading` is the state between `send` and `runCurrent()`. The
effect has not run yet, so the read has no race:

```swift
store.send(.fetchNext)
#expect(store.state.status == .loading)   // the spinner must appear...

store.runCurrent()
#expect(store.state.status == .idle)      // ...before data lands
```

### Time

The machine takes a clock as a dependency. In the test, supply a test clock. Call
`runCurrent()` first, so the effect starts and sleeps on the clock. Then advance the
clock and call `runCurrent()` again:

```swift
let clock = TestClock()
let store = TestStore(initial: .init(), machine: Search(fetch: ..., clock: clock))

store.send(.queryChanged("swift"))
store.runCurrent()                       // the effect sleeps on the clock
#expect(store.state.results.isEmpty)

await clock.advance(by: .milliseconds(300))    // the sleep ends: the effect is ready
store.runCurrent()
#expect(store.state.results == ["swift"])
```

### What TestStore Does Not Support

`runCurrent()` does not wait for work that leaves the effect executor, and `TestStore`
has no other way to wait:

- a `@MainActor` effect, or an effect that calls a `@MainActor` closure;
- an actor with its own executor;
- an unstructured `Task {}` or `Task.detached` (it does not inherit the executor);
- a callback on a real queue, a timer, or real I/O.

Put that work behind a nonisolated, `async` contract of the machine, and pass a fake that
answers on the calling thread.

## Failure Diagnostics

`runCurrent()` never waits, so a wrong state fails the assertion at once. Check
`store.effects.pendingJobCount`: when it is 0 and the state did not change, the effect
never started, waits for a gate or a clock the test did not move, or left the executor.
To see every state, record them: `store.store.observe { states.append($0) }`.
