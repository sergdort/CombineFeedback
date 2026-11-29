# Port A Swift Machine To Kotlin

Load this file when you port a CombineFeedback machine from Swift to Kotlin, or review a
port. It lists the rules for each Swift construct. The Kotlin library is
`android/core/feedback` (package `com.sergdort.combinefeedback`). The testing skill
`combinefeedback-state-machine-testing` links here for the test rules.

The examples use `DocumentImportMachine`, a Swift machine in
`ios/Projects/Features/Reader/Library/DocumentImportMachine.swift`. They are shortened.
Another full port is `AppMessagesMachine.kt` in
`android/core/feedback-test/src/test/kotlin/com/sergdort/combinefeedback/test/`. Its Swift
original is `ios/Projects/Features/AppMessages/AppMessagesMachine.swift`.

Keep the behavior equal to Swift. Write a deliberate difference in the KDoc of the code
that differs.

## Mapping Table

| Swift | Kotlin |
|---|---|
| `struct Machine: StateMachine` with `var body: some StateMachine<State, Event>` | `class Machine : StateMachine<State, Event>` with `override val body get() = machine<State, Event> { ... }` |
| `Reducer { state, event in ... }` with `inout State` | `reduce { state, event -> newState }` over immutable data classes |
| `OnChange(of: \.x) { x in return .event }` | `onChange(of = { it.x }) { x -> emit(Event) }` |
| `OnEvent(\.x) { x in ... }` | `onEvent<Event.X> { x -> ... }` |
| `SideEffect(synchronous:)` | `sideEffect { state, event -> }` |
| `SideEffect { state, event async in }` | `sideEffectAsync { state, event -> }` |
| `Feedback.custom` | None. Not supported yet. Report it. |
| `Scope(state: \.child, event: \.child)` | `scope(state = Lens(...), event = Prism(...)) { child }` |
| `IfLet` | None. Not supported yet. Model the optional child another way (for example a sum type) and report it. |
| `@CasePathable enum Event` | `sealed interface Event` |
| `drainsOnMainThread` (test gate) | None. See "Testing". |

## State Is Immutable

A Swift reducer has the type `(inout State, Event) -> Void` and changes the state in
place. A Kotlin reducer has the type `(S, E) -> S`. It returns the new state. State types
are immutable data classes: use `val` and `copy`.

```kotlin
data class State(
  val stage: Stage = Stage.Idle,
  val alert: Alert? = null,
  val pendingFiles: PersistentList<String> = persistentListOf(),
  val attempt: Int = 0,
)
```

### Collections

Use the `Persistent` types from `kotlinx-collections-immutable` for state collections:
`PersistentList`, `PersistentSet`, `PersistentMap`. Do not use `MutableList` in state.

Update them with `+` and `-`. Import `kotlinx.collections.immutable.plus` and
`kotlinx.collections.immutable.minus`.

```kotlin
val added = state.pendingFiles + url // Swift: pendingFiles.append(url)
val removed = state.pendingFiles - url // Swift: pendingFiles.remove(url)
val next = state.pendingFiles.removeAt(0) // Swift: pendingFiles.removeFirst()
```

A persistent collection never changes. `add`, `remove`, and `removeAt` return a new
collection. Never discard that result. This line does nothing:

```kotlin
state.pendingFiles.add(url) // wrong: the result is dropped
```

Add the dependency to the module that holds the state. `kotlinx-collections-immutable` is
not yet in `android/gradle/libs.versions.toml`. Add it there first.

## Statement Order

A Swift reducer runs statements in order and may change state before a guard. Keep that
order. Use a local `next` value for the state so far. A guard after a change returns
`next`, not the original `state`.

Swift (`.importTapped` clears `alert` before the guard):

```swift
case .importTapped:
    state.alert = nil
    guard state.flow == .idle else { return }
    state.flow = .picking
```

Kotlin:

```kotlin
Event.ImportTapped -> {
  val next = state.copy(alert = null)
  // The guard returns `next`. `state` would lose the cleared alert.
  if (next.stage != Stage.Idle) return@reduce next
  next.copy(stage = Stage.Picking)
}
```

The label `@reduce` is the name of the function that takes the lambda. A `return state`
here is a bug: it is a silent behavior change from Swift.

## Helpers

A Swift helper takes `inout State`. A Kotlin helper is an extension function with the type
`State.() -> State`. It returns the new state. A Swift `mutating func` becomes a method that
returns a new value.

Swift:

```swift
private static func start(_ state: inout State, url: URL, source: ImportSource) {
    state.attempt += 1
    state.flow = .preparing(url, source)
}
```

Kotlin:

```kotlin
private fun State.start(url: String): State = copy(attempt = attempt + 1, stage = Stage.Preparing(url))

private fun State.returnToIdle(): State {
  val url = pendingFiles.firstOrNull() ?: return copy(stage = Stage.Idle, attempt = 0)
  return copy(pendingFiles = pendingFiles.removeAt(0)).start(url)
}
```

Use the result of every helper call. `state.start(url)` as a statement does nothing.

## Events And Routing

`@CasePathable` and `OnEvent(\.x)` become a sealed interface and `onEvent<Event.X>`:

```kotlin
sealed interface Event {
  data object ImportTapped : Event
  data class FileReceived(val url: String) : Event
}

onEvent<Event.FileReceived> { received -> emit(Event.MetadataExtracted(Document(received.url))) }
```

`WritableKeyPath` and `CaseKeyPath` in `Scope` become a `Lens` and a `Prism`. The `Lens`
gets and sets the child state. The `Prism` extracts and embeds the child event. See
"Compose Child Machines Explicitly" in `kotlin.md`.

## Effects

An effect in Swift returns an event, or an array of events. A Kotlin effect body has the
type `suspend FlowCollector<E>.(V) -> Unit`. It sends events with `emit`. To send many
events, call `emitAll` with a `Flow`.

```kotlin
onChange(of = { it.preparingUrl }) { url ->
  if (url != null) emit(Event.MetadataExtracted(extractMetadata(url)))
}

onChange(of = { it }) { value -> emitAll(listOf(value, value + 1).asFlow()) }
```

An effect that emits nothing returns without a call to `emit`. An effect that used a
Swift `Result` emits one event per case. See `Fetch` in `kotlin.md`.

Rethrow `CancellationException` before you catch `Exception`. Cancellation is how
`onChange` replaces work.

### Latest Wins Also Drops Events Of A Finished Effect

A newer trigger of `onChange` or `onEvent` discards the previous effect and every event it
has queued but not yet reduced, even if that effect already finished. Example:
`onStoreStart { emit(Tap(1)); emit(Tap(2)) }` with `onEvent<Tap> { emit(Got(it.n)) }` gives
`Tap(1), Tap(2), Got(2)`. Swift's publisher form would also deliver `Got(1)`. Swift's
async-closure form, which the iOS app uses, gives the Kotlin result by its timing. This
is a deliberate difference. A finished effect keeps its queued events while no newer
trigger arrives.

### `sideEffectAsync` Must Not Block

`sideEffectAsync` is a plain `scope.launch`. The scope's dispatcher decides where the body
starts. With an immediate or `Unconfined` dispatcher the body runs inline in the drain, before
`send` returns. Do not block in it. Move blocking work to `withContext(Dispatchers.IO)`.

### Optional Values In `onChange`

A Swift `OnChange(of:)` that returns an optional skips `nil`. The Kotlin `onChange` runs
the body with `null` too. The body must guard:

```kotlin
onChange(of = { it.preparingUrl }) { url ->
  if (url != null) { /* start work */ }
}
```

The run with `null` still cancels the work of the previous value. That is the cancellation
behavior you want.

### Named Effects

A Swift machine often names each effect as a property, such as `importEffect`. In Kotlin,
write each one as a private extension function on `MachineBuilder<State, Event>`. Call it
from the builder block:

```kotlin
private fun MachineBuilder<State, Event>.metadataExtractionEffect() {
  onChange(of = { it.preparingUrl }) { url ->
    if (url != null) emit(Event.MetadataExtracted(extractMetadata(url)))
  }
}

override val body
  get() = machine<State, Event> {
    reduce { state, event -> /* ... */ state }
    metadataExtractionEffect()
  }
```

## Body Is A Getter

Write `body` as a getter:

```kotlin
override val body
  get() = machine<State, Event> { /* ... */ }
```

Do not write `override val body = machine<State, Event> { ... }`. An initialized property
runs the builder when the object is built. The builder captures constructor properties and
properties declared below `body`. A property declared below `body` is still `null` at that
time, so the machine captures an uninitialized value. A getter builds the machine when the
store reads it, after the object is complete.

## Reads From The UI

UI code must read state synchronously. Use `Store.value` for the current state and
`Store.observe` for changes. `observe` calls the listener synchronously and returns an
`AutoCloseable`:

```kotlin
val store = Store(initial, machine, scope)
val subscription: AutoCloseable = store.observe { state -> render(state) }
val current = store.value
subscription.close()
```

- Do not use `collectAsState` on `Store.state` (a `StateFlow`) for a text field. It
  delivers the value after the UI has already read the old one. Use the synchronous read.
- Never call `store.send` during composition. Send from an event handler or an effect.

A Compose bridge for `Store` does not exist yet. Until it does, keep UI code to these
rules and do not invent a binding.

## Time

Swift machines take a scheduler or clock as a dependency, so a test can advance it. A
Kotlin effect uses `delay`, and a test runs it in virtual time with `runTest`. Do not
port the injected clock. Keep a duration as a constructor parameter when the test needs a
different value. See "Time" in `combinefeedback-state-machine-testing/references/kotlin.md`.

## Testing

`TestStore` in `android/core/feedback-test` ports the Swift `TestStore`:

- It runs the feedbacks in `TestScope.backgroundScope`. Effects run on the test scheduler.
- `wait` runs in virtual time and matches the recorded trajectory, like Swift.
- Swift `drainsOnMainThread` has no Kotlin counterpart. Kotlin does not move reduction to
  one thread. Do not switch to `Dispatchers.Default` inside an effect: the virtual clock
  cannot wait for it.

`core/feedback` never refers to `Dispatchers.Main`. The caller passes the `CoroutineScope`
to `Store`.

## Store Lifetime

Cancelling the store's scope replaces Swift's `Floodgate.cancel()`. The scope must have a
`Job`: `Store` throws `IllegalArgumentException` without one. From the moment of
`scope.cancel()`, `send` and effect emissions are ignored, sync side effects do not run, and
no effect starts. This holds even while a child coroutine still winds down (the Job
completes only after its children).

`emit` inside an effect throws `CancellationException` when the effect's coroutine is
cancelled, like `Flow`'s `emit`. An effect that ends by cancellation loses the events it
queued but the loop has not reduced. An effect that completes normally keeps them.

Swift reducers cannot throw. In Kotlin a reducer, an `observe` listener, or a synchronous
`sideEffect` must not throw. The exception reaches the caller of `send`, and the store
gives no guarantee afterwards. Catch errors inside an effect and emit a failure event.

## Check Before You Finish

- [ ] Every Swift statement order is kept. A guard after a change returns `next`.
- [ ] No result of `add`, `remove`, `removeAt`, or a helper is discarded.
- [ ] Every `onChange` body guards for `null` when the value is optional.
- [ ] `CancellationException` is rethrown before `catch (error: Exception)`.
- [ ] `body` is a getter.
- [ ] A construct with no Kotlin counterpart (`IfLet`, `Feedback.custom`, `drainsOnMainThread`) is reported,
  not invented.
