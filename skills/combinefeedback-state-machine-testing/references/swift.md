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

- `TestStore(initial:machine:)`: wraps the real `Store` and feedback loop.
- `store.send(_ event:)`: drives the loop exactly as production would.
- `await store.wait(timeout:until:)`: suspends until a state predicate holds;
  default timeout is short (about 100ms) and fails fast at the call site.
- `store.state`: the current state.
- `Reducer` is `public` with `callAsFunction`, so a reducer exposed as a property
  can be invoked directly and synchronously in a test.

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
func test_fetchNext_loads_movies() async {
  let store = TestStore(
    initial: Movies.State(),
    machine: Movies(fetch: { page in [Movie(id: page)] })   // immediate stub
  )

  store.send(.fetchNext)
  await store.wait { $0.status == .idle && !$0.movies.isEmpty }

  XCTAssertEqual(store.state.movies, [Movie(id: 1)])
}
```

The example injects the double through the initializer. Use `@Dependency` or another
mechanism instead when the app resolves dependencies that way.

## TestStore Workflow

### Substitute Dependencies With Test Doubles

```swift
let calls = LockedCount()
let store = TestStore(
  initial: Movies.State(),
  machine: Movies(fetch: { page in calls.increment(); return [Movie(id: page)] })
)

store.send(.fetchNext)
await store.wait { $0.status == .idle }
XCTAssertEqual(calls.value, 1)   // debounced/deduped exactly once
```

### Ordered Waypoints When Order Is A Requirement

```swift
store.send(.fetchNext)
await store.wait { $0.status == .loading }   // the spinner must appear...
await store.wait { $0.status == .idle }      // ...before data lands
```

A read of `store.state` right after `send` also sees a waiting state such as `.loading`.
An answer from another thread that arrives during a `send` waits until the next `send`
or `await`. An answer that arrived before the `send` reduces at its start, as in
production. So when an earlier effect may still answer and change what you check,
`await store.wait` for its result first.
Precedent: `LearnPanelMachineTests.changingTheLanguageAsksTheModelAgainInTheNewLanguage`.

### Time Is The Consumer's Concern

`TestStore` is clock-agnostic. The machine takes a scheduler or clock as a dependency.
In the test, supply a controllable one and advance it **before** you await:

```swift
let scheduler = DispatchQueue.test
let store = TestStore(initial: .init(), machine: Search(fetch: ..., scheduler: scheduler.eraseToAnyScheduler()))

store.send(.queryChanged("swift"))
scheduler.advance(by: .milliseconds(300))          // advance BEFORE awaiting
await store.wait { !$0.results.isEmpty }
```

## Failure Diagnostics

`wait` reports the issue through swift-issue-reporting, so it shows in both XCTest and
Swift Testing. A timeout message looks like this:

```text
wait(until:) timed out after 100ms — predicate never satisfied.
  Last state: Movies.State(status: .loading, movies: [])
  Observed trajectory:
    Movies.State(status: .idle, movies: [])
    Movies.State(status: .loading, movies: [])   ← stuck; the mock never resolved?
```

### Swift 6.4 `#expect` Compiler Bug

**If the trajectory already contains a state that satisfies the predicate**, the
`wait` may be running a different closure. Swift 6.4 (Xcode 27.1 beta) has a
compiler bug ([swiftlang/swift#93626](https://github.com/swiftlang/swift/issues/93626)):
inside a closure, a Swift Testing `#expect` on a member chain
(`#expect(store.state.isVisible)`) expands to its own `{ $0.isVisible }` closure,
and the next closure literal of the same type, such as a `wait` predicate, runs that
body instead of its own. The test fails, or passes for the wrong reason. Nothing in
`TestStore` causes this, so don't change it. Read the value into a local before
asserting:

```swift
await withStore { store in
  await store.wait { $0.entitlement.status == .free }
  let wasVisible = store.state.isPlusEntryVisible   // not #expect(store.state.isPlusEntryVisible)
  provider.publish(.plus)
  await store.wait { $0.entitlement.status == .plus }
  #expect(wasVisible)
  #expect(!store.state.isPlusEntryVisible)
}
```
