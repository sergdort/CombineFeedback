# CombineFeedback

> ⚠️ **Work in progress.** This library is being actively developed and is not yet ready for production or commercial use. The public API is still evolving and may change without notice between versions. It is currently being polished as the sole author's personal project, and breaking changes should be expected until a stable release is announced.

Unidirectional architecture for state machines, in the line of [ReactiveFeedback](https://github.com/Babylonpartners/ReactiveFeedback) and [RxFeedback](https://github.com/kzaher/RxFeedback).

Version 2 does not use Combine. Effects are `async` functions and `AsyncSequence`s that run on Swift structured concurrency. The name stays. See [Migrating to v2](#migrating-to-v2).

Requirements: Swift 6, iOS 18, macOS 15, tvOS 18, watchOS 11.

## Diagram

![](diagrams/ReactiveFeedback.jpg)

## Motivation

Requirements for iOS apps have become huge. Our code has to manage a lot of state e.g. server responses, cached data, UI state, routing etc. Some may say that Reactive Programming can help us a lot but, in the wrong hands, it can do even more harm to your code base.

The goal of this library is to provide a simple and intuitive approach to designing reactive state machines.

## Core Concepts

### State 

`State` is the single source of truth. It represents a state of your system and is usually a plain Swift type. Your state is immutable. The only way to transition from one `State` to another is to emit an `Event`.

### Event

Represents all possible events that can happen in your system which can cause a transition to a new `State`.

### Reducer 

A Reducer is a pure function with a signature of `( inout State, Event) -> Void`. While `Event` represents an action that results in a `State` change, it's actually not what _causes_ the change. An `Event` is just that, a representation of the intention to transition from one state to another. What actually causes the `State` to change, the embodiment of the corresponding `Event`, is a Reducer. A Reducer is the only place where a `State` can be changed.

### Feedback

While `State` represents where the system is at a given time, `Event` represents a state change, and a `Reducer` is the pure function that enacts the event causing the state to change, there is not as of yet any type to decide which event should take place given a particular current state. That's the job of the `Feedback`. It's essentially a "processing engine", listening to changes in the current `State` and emitting the corresponding next events to take place. Feedbacks don't directly mutate states. Instead, they only emit events which then cause states to change in reducers.

Feedbacks are the effect side of the state machine. You do not build a `Feedback` yourself: you use the effect forms `OnChange`, `OnEvent`, `OnChangeConflated`, `OnEventMerged`, `OnEventOnMain`, `OnStoreStart`, and `SideEffect` (see [Effect forms](#effect-forms)).

### StateMachine

A `StateMachine` is the complete behavior of a feature or subsystem. It composes pure transitions and feedback pieces in one ordered body so reducers and effects cannot be accidentally half-wired.

```swift
struct Counter: StateMachine {
    struct State {
        var count = 0
    }

    enum Event {
        case increment
        case decrement
    }

    @StateMachineBuilder<State, Event>
    var body: some StateMachine<State, Event> {
        Reducer { state, event in
            switch event {
            case .increment:
                state.count += 1
            case .decrement:
                state.count -= 1
            }
        }
    }
}
```

Dependencies are plain Swift values captured by the machine, feedback closures, or service objects. CombineFeedback does not require a specific dependency-injection framework.

#### Store

A `Store` runs a machine. It holds the state, reduces events, and runs the effects. The loop ends, and every effect is cancelled, when the last store over it goes away.

| Member | What it does |
| --- | --- |
| `state` | The state after the last reduction. Synchronous. |
| `send(event:)` | Reduces the event on the calling thread before it returns. |
| `observe(_:)` | Calls a listener with the current state, then with every state after each reduction. |
| `states` | An `AsyncSequence` of the current state, then new states. Newest wins. |
| `scope(getValue:event:)` | A store over a part of the state, on the same loop. |

`send(event:)` queues the event in two cases:

- A send from inside the loop (a reducer, a synchronous effect, or a listener). The loop reduces the event after the event it works on, before the outer `send` returns.
- A send while another thread reduces. `send` returns at once, and the other thread reduces the event. The event is not reduced yet when `send` returns.

The loop reduces queued events in the order they were queued.

The thread that reduces also reduces the events that other threads queue while it runs, with no limit. So an effect that emits events very fast can keep a sender, for example the main thread, inside `send`. An effect that emits at a high rate should throttle, conflate, or buffer its output before it emits.

When the last store over the loop goes away, the loop cancels every effect and reduces no later event. One exception: when another thread reduces at that moment, that thread finishes the event it works on, then cancels the effects.

`observe` is synchronous and skips no state. The listener runs inside the loop, on the thread that reduces, before the effects see the state. Keep the returned `StoreObservation`: the listener is called until the observation is cancelled or deallocated.

```swift
let observation = store.observe { state in
    logger.log("\(state)")
}
observation.cancel()
```

`states` is for `async` code. Each iteration gets its own stream. A slow reader gets the newest state and skips the states in between. The sequence does not keep the store alive: an iteration ends when the store goes away.

```swift
for await state in store.states {
    render(state)
}
```

A store is initialized with complete machine behavior:

```swift
let store = Store(initial: Counter.State(), machine: Counter())
```
When we press **+** button we want the `State` of the system to be incremented by `1`. To do that somewhere in our UI we can do:

```swift
Button(action: {
    store.send(event: .increment)
}) {
    return Text("+").font(.largeTitle)
}
```

Also, we can use the `send(event:)` method to initiate side effects. For example, imagine that we are building an infinite list, and we want to trigger the next batch load when a user reaches the end of the list. 

```swift
enum Event {
    case didLoad(Results)
    case didFail(Error)
    case fetchNext
}

struct State {
    var batch: Results
    var movies: [Movie]
    var status: Status
}
enum Status {
    case idle
    case loading
    case failed(Error)
}

struct MoviesView: View {
    typealias State = MoviesViewModel.State
    typealias Event = MoviesViewModel.Event
    @StoreBinding<State, Event> private var state: State

    init(store: Store<State, Event>) {
        self._state = StoreBinding(store)
    }

    var body: some View {
        List {
            ForEach(state.movies.identified(by: \.id)) { movie in
                MovieCell(movie: movie).onAppear {
                // When we reach the end of the list
                // we send `fetchNext` event
                    if self.state.movies.last == movie {
                        self.$state.send(.fetchNext)
                    }
                }
            }
        }
    }
}
```
When we send `.fetchNext` event, it goes to `Reducer`, where we put our system into `.loading` state. That state can derive a request, and `OnChange` observes that request, including the initial state, skips repeated values, and cancels in-flight work when the request changes or becomes `nil`.

`OnChange` and `OnEvent` are latest-wins. A new value or matching event cancels the task of the running effect before `send` returns, drops its output, and starts the new effect. The lane never waits for the old effect to end. Swift task cancellation is cooperative, so an async effect that ignores cancellation can still run beside the new one. Its output never reaches the reducer. When two effects must not use one resource at the same time, serialize them at the resource owner (for example, an actor that owns the engine). Two named lanes cover the other common policies. `OnChangeConflated` runs one effect at a time, never cancels it, and runs only the newest value that arrived meanwhile; use it for work a cancel cannot undo, such as a write. It reads the waiting value only after the loop has reduced the events of the effect that ended, so a projection that depends on the effect's result sees that result. `OnEventMerged` runs the effect of every matching event at once and cancels none; use it for independent commands, such as deletes. Its `where:` form takes a predicate over the state after the reduction and the payload, so a command that the reducer rejected starts no effect. Its `send` form gives the effect the state and a function to send events with, also after the effect returned; use it when something outside the machine reports back later and the effect has to await something first. `OnEventOnMain` is the synchronous, main-actor version of that form; use it to open a screen and to get its result back.

```swift
struct Movies: StateMachine {
    struct State {
        var batch: Results
        var movies: [Movie]
        var status: Status

        var nextPage: Int? {
            status == .loading ? batch.nextPage : nil
        }
    }

    enum Event {
        case didLoad(Results)
        case didFail(Error)
        case fetchNext
        case retry
    }

    let fetchMovies: @Sendable (Int) async throws -> Results

    @StateMachineBuilder<State, Event>
    var body: some StateMachine<State, Event> {
        Reducer { state, event in
            switch event {
            case let .didLoad(batch):
                state.movies += batch.results
                state.status = .idle
                state.batch = batch
            case let .didFail(error):
                state.status = .failed(error)
            case .retry, .fetchNext:
                state.status = .loading
            }
        }

        OnChange(of: \.nextPage) { [fetchMovies] page in
            do {
                return .didLoad(try await fetchMovies(page))
            } catch {
                return .didFail(error)
            }
        }

        SideEffect { [analytics] state, event in
            await analytics.track(event, state: state)
        }
    }
}
```

`SideEffect` runs after the reducer for real events only. It cannot emit events; use it for fire-and-forget async work such as analytics. Later events do not cancel earlier side effects. When the store goes away, its side-effect tasks are cancelled. `SideEffect(synchronous:)` runs a short, nonblocking closure inside the loop instead, in event order.

#### Effect forms

Every effect is an `async` closure or an `AsyncSequence`. An effect cannot throw: catch the error and return an event.

| Form | Runs | Policy |
| --- | --- | --- |
| `OnChange(of:) { value async in event }` | when the projected value changes, the initial value included | latest wins |
| `OnChange(of:) { value in sequence }` | same; every element is an event | latest wins |
| `OnChange(of:) { value in event }` | same; synchronous, inside the loop | none: it cannot be cancelled |
| `OnEvent(\.case) { payload async in event }` | for each matching event | latest wins |
| `OnEvent(\.case) { payload in sequence }` | same; every element is an event | latest wins |
| `OnEvent(\.case) { payload in event }` | same; synchronous, inside the loop | none |
| `OnChangeConflated(of:) { value async in event }` | when the projected value changes | one at a time, newest waiting value |
| `OnEventMerged(\.case) { payload async in event }` | for each matching event | all at once, none cancelled |
| `OnEventMerged(\.case, where: { state, payload in Bool }) { payload async in event }` | for each matching event that the predicate accepts; the predicate reads the state after the reduction | all at once, none cancelled |
| `OnEventMerged(\.case) { payload in sequence }`, also with `where:` | same; every element is an event | all at once, none cancelled |
| `OnEventMerged(\.case) { state, payload, send async in }` | for each matching event; `state` is the state after the reduction | all at once, none cancelled; `send` works after the effect returned |
| `OnEventOnMain(\.case) { state, payload, send in }` | for each matching event; synchronous, on the main actor: inside the loop when the main thread reduces, else a moment later on the main queue | every event, none cancelled; `send` works after the effect returned |
| `OnStoreStart { sequence }` | once, when the feedback starts | runs until it ends or the store goes away |
| `SideEffect { state, event async in }` | after the reducer, for real events | all at once, sends no event |
| `SideEffect(synchronous:) { state, event in }` | same; synchronous, inside the loop | sends no event |

A projection of an optional value (`(State) -> Value?`) runs the effect for non-`nil` values only. `nil` cancels the running effect of `OnChange`.

Rules that hold for every async form:

- A run that is replaced or cancelled before it starts never calls its closure and never builds its sequence.
- The loop drops the events of a replaced or cancelled run: the queued ones and the ones it sends later.
- An effect that ignores cancellation never delays a newer run, and never delays the end of the store.
- Each run is one task that the lane starts and keeps. The lane cancels the task inside the loop: when a new value replaces the run, when the state of an `IfLet` or `Scope` child goes away, and when the store goes away. The cancellation handlers of the effect run before that `send` returns.
- Every run starts with the store's effect executor as its task executor preference, so the effect and its structured child tasks stay on that executor (see [Testing](#testing)).

##### Why lanes don't use swift-async-algorithms

The lanes do the work of `flatMapLatest` (`OnChange`, `OnEvent`), `merge` (`OnEventMerged`), and a conflating buffer (`OnChangeConflated`). They do not use the operators of [swift-async-algorithms](https://github.com/apple/swift-async-algorithms), for three reasons:

- **The operators leave the effect executor.** `merge`, `flatMapLatest`, `debounce`, `combineLatest`, `zip`, and `buffer` each start an unstructured `Task`. An unstructured task does not inherit the task executor preference, so its work runs on the global executor, and `runCurrent()` cannot reach it. The maintainers confirm that the standard library has no API to read the preferred executor ([issue 341](https://github.com/apple/swift-async-algorithms/issues/341), open).
- **`flatMapLatest` leaves tasks running.** In several cancel and failure paths it does not cancel its inner and outer tasks ([issue 461](https://github.com/apple/swift-async-algorithms/issues/461), open).
- **The loop must make the replace decision.** The loop drops the events of a replaced run only when the cancel happens inside the loop, between two reductions. An operator decides in its own task, some time after the event that caused the replace.

Operators that start no task are safe inside an effect: `chain`, `removeDuplicates`, `throttle`, `adjacentPairs`, and `.async`. For `debounce`, sleep on an injected clock inside an `OnChange` effect: the next value cancels the sleep.

Effect closures are `@Sendable`. A closure that you write in a `@MainActor` context does not inherit the main actor: it runs on the effect executor. Mark the closure when it needs the main actor:

```swift
OnChange(of: \.title) { @MainActor title async in
    window.title = title
    return .didShowTitle
}
```

#### Sendable

`State` and `Event` must be `Sendable`. The loop reduces on the thread that sends, and runs effects on the effect executor, so every value and every closure that the loop keeps crosses threads. The compiler checks this:

- `State`, `Event`, the projected `Value` of `OnChange`, and the `Payload` of `OnEvent` are `Sendable`.
- Reducer closures, effect closures, projections, and scope transforms are `@Sendable`. A dependency that a closure captures must be `Sendable`.
- State key paths of `Scope` and `IfLet` are `Sendable`. A key path literal such as `\.child` is.

A `Store` is `Sendable`: read `state`, call `send(event:)`, `observe`, and `scope` from any thread, and hold the store in a `Sendable` type.

```swift
final class ConfigurationController: Sendable {
    let store: Store<Configuration.State, Configuration.Event>
}
```

A struct or enum that is not `public` is `Sendable` without the word when all its parts are. A `public` type must say so. Since `Store` is an open class, a subclass must restate `@unchecked Sendable` and keep its own state safe.

#### OnStoreStart

`OnStoreStart` starts an `AsyncSequence` once when the feedback starts, and forwards its elements as events:

```swift
OnStoreStart {
    service.updates().map(Event.update)
}
```

A finite sequence is one-shot: its end does not start it again after later state updates. When the store goes away, the iteration stops and the events queued by that effect are dropped. When the state of an `IfLet` or a case-based `Scope` goes away and comes back, the child feedback starts again, with a new sequence.

#### Composition

Taking inspiration from [TCA](https://github.com/pointfreeco/swift-composable-architecture), `CombineFeedback` is built with composition in mind while keeping reducers pure and effects in feedbacks.

Use machine-level `Scope` and `IfLet` to compose child behavior:

```swift
struct Parent: StateMachine {
    @StateMachineBuilder<State, Event>
    var body: some StateMachine<State, Event> {
        Reducer { state, event in
            // Parent transitions
        }

        Scope(state: \State.child, event: \.child) {
            Child()
        }

        Scope(state: \.selected, event: \.selected) {
            Selected()
        }

        IfLet(state: \State.details, event: \.details) {
            Details()
        }
    }
}
```

`Scope` in a machine composes child reducers and feedbacks together for stored child state via key paths and enum-case child state via case paths. `Store.scope` projects an already-running parent store for views.

Child events (and enum-case child state) are routed with [CasePaths](https://github.com/pointfreeco/swift-case-paths) case key paths, so the parent `Event` (and any enum `State`) must be annotated with `@CasePathable`:

```swift
@CasePathable
enum Event {
    case child(Child.Event)
    case selected(Selected.Event)
    case details(Details.Event)
}
```

#### StoreBinding

`@StoreBinding` is a SwiftUI property wrapper that observes a `Store` and exposes the latest state as a plain value. Use the projected value to send events, create SwiftUI bindings, and build button actions. It uses the Observation framework, so a view updates only when it reads the state.

A send from the main thread updates the value before `send` returns, so a text field binding never shows old text. A state that another thread reduces reaches the value on the main thread, a moment later.

```swift
struct State  {
    var email = ""
    var password = ""
}
enum Event {
    case signIn
    case emailDidChange(String)
    case passwordDidCange(String)
}
struct SignInView: View {
    @StoreBinding<State, Event> private var state: State

    init(store: Store<State, Event>) {
        self._state = StoreBinding(store)
    }

    var body: some View {
        Form {
            Section {
                TextField("Email", text: $state.binding(for: \.email, event: Event.emailDidChange))
                TextField("Password", text: $state.binding(for: \.password, event: Event.passwordDidCange))
                Button(action: $state.action(for: .signIn)) {
                    Text("Sign In")
                }
                Text(state.email)
            }
        }
    }
}
```

### Testing

`CombineFeedbackTest` provides a `TestStore` for testing state machines by
**destination, not journey**: drive the real loop with dependencies mocked
through the machine's initializer. A test has one shape: `send`, then
`store.runCurrent()`, then read `store.state`.

```swift
import CombineFeedbackTest

@Test
func appearingLoadsMovies() {
    let store = TestStore(
        initial: Movies.State(),
        machine: Movies(fetch: { page in [Movie(id: page)] })
    )

    store.send(.fetchNext)
    #expect(store.state.status == .loading)

    store.runCurrent()
    #expect(store.state.status == .idle)
    #expect(store.state.movies == [Movie(id: 1)])
}
```

A `TestStore` runs its effects on a `TestEffectExecutor`. The executor queues
every step of every effect, and runs the steps only when the test says so.
`runCurrent()` runs all queued steps, the ones they queue included, on the
calling thread. After it returns, the loop is settled, so the test reads the
state at once. No polling and no timeout.

Time is a dependency of the machine. Inject a clock, and in the test advance a
test clock (for example `TestClock`), then call `runCurrent()`:

```swift
store.send(.queryChanged("swift"))
store.runCurrent()                      // the effect starts and sleeps on the clock
await clock.advance(by: .milliseconds(300))   // the sleep ends: the effect is ready
store.runCurrent()                      // the effect runs to its end
#expect(store.state.results == ["swift"])
```

`TestStore` supports only work that stays on the effect executor. It does not
support a `@MainActor` effect, an actor with its own executor, an unstructured
`Task {}`, a callback on a real queue, or real I/O: `runCurrent()` does not wait
for that work, and there is no other way to wait. Keep the contracts of the
machine nonisolated and pass fakes that answer on the calling thread.

`runCurrent()` runs the ready steps in the order they became ready. This is one
order of many: on a real executor, two effects that are ready at the same time
can run in either order. Most tests need only this default. To check a rule that
must hold in every order, for example for two effects that race, pass
`TestEffectExecutor(order: .seeded(seed))` and run many seeds. The library tests
its own lanes this way.

A plain `Store` takes the executor too: `Store(initial:machine:effects:)`. See
[`Sources/CombineFeedbackTest/README.md`](Sources/CombineFeedbackTest/README.md)
for the full guide.

### Example

| Counter | Infinite List | SignIn Form | Traffic Light |
| --- | --- | --- | --- |
|<img src="diagrams/counter.gif" width="250"/> | <img src="diagrams/movies.gif" width="250"/> | <img src="diagrams/signin.png" width="250"/> | <img src="diagrams/traffic_light.gif" width="250"/> 


## Migrating to v2

Version 2 removes Combine. Four things change in your code.

**1. Make `State` and `Event` `Sendable`.** Also the values that effect closures capture. Closures that you pass to the library are `@Sendable`.

**2. Write effects as `async` closures or `AsyncSequence`s.**

| v1 | v2 |
| --- | --- |
| `OnChange(of:) { value in publisher }` | `OnChange(of:) { value async in event }`, or return an `AsyncSequence` for many events |
| `OnEvent(\.case) { payload in publisher }` | `OnEvent(\.case) { payload async in event }`, or return an `AsyncSequence` |
| `OnChangeConflated`, `OnEventMerged` with a publisher | the `async` form |
| `Just(event)` in an effect | return the event from a synchronous closure: `OnChange(of:) { value in event }` |
| `.catch { Just(.didFail($0)) }` | `do`/`catch` in the closure |
| `Feedback.custom { input, output in ... }` | an effect form with the policy that you need. A stream of outside events is `OnStoreStart { sequence }` |
| `publisher.enqueue(to: output)` | removed. Each effect form drops the events of a cancelled run |
| `Publishers.system(initial:machine:)` | `Store(initial:machine:)` |
| a publisher that you have and want to keep | `publisher.values` gives an `AsyncSequence`. It traps on a publisher that ignores demand |

An effect closure no longer inherits the main actor from the place where you write it. Add `@MainActor` to the closure when it needs it (see [Effect forms](#effect-forms)).

**3. Read states with `observe` or `states`.**

| v1 | v2 |
| --- | --- |
| `store.publisher.sink { ... }` | `store.observe { ... }`: synchronous, every state, in order |
| `for await state in store.publisher.values` | `for await state in store.states`: newest wins |
| `store.publisher.assign(to:weakly:)` | `store.observe { [weak object] in ... }` |
| `AnyCancellable` | `StoreObservation`: cancels on `cancel()` and when deallocated |

`store.publisher` delivered on the thread that reduces, and so does `observe`. `observe` calls the listener with the current state first.

`@StoreBinding` keeps its call sites: `@StoreBinding<State, Event> var state` and `_state = StoreBinding(store)` compile as before. `SwitchStoreView` and `CaseLetStoreView` keep their API. The CombineSchedulers dependency is gone.

**4. Replace `TestStore.wait` with `runCurrent()`.** `wait(timeout:until:)` is removed, and so is `TestStore(initial:machine:effects: nil)`.

| v1 | v2 |
| --- | --- |
| `store.send(e)`, then `await store.wait { $0.isLoaded }` | `store.send(e)`, then `store.runCurrent()`, then `#expect(store.state.isLoaded)` |
| two `wait`s in a row for a spinner, then data | `#expect` the spinner right after `send`, then `runCurrent()`, then `#expect` the data |
| advance a scheduler, then `wait` | `runCurrent()`, advance an injected test clock, `runCurrent()` |
| `wait` for a `@MainActor` effect, a real queue, or real I/O | not supported. Keep the effect on the effect executor: nonisolated contracts and fakes that answer on the calling thread |

The CombineFeedbackTest product no longer depends on swift-custom-dump and swift-issue-reporting.

### References

[Automata theory](https://en.wikipedia.org/wiki/Automata_theory)
[TCA](https://github.com/pointfreeco/swift-composable-architecture)
[Finite-state machine](https://en.wikipedia.org/wiki/Finite-state_machine)
[Mealy machine](https://en.wikipedia.org/wiki/Mealy_machine)
