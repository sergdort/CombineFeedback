# CombineFeedback State Machine Testing: Kotlin Reference

Load this file for Kotlin (Android) work. `SKILL.md` explains each concept. This file
shows the Kotlin code for it. Headings match the headings in `SKILL.md`.

To port a Swift machine or a Swift test, read
[`translation.md`](../../combinefeedback-state-machines/references/translation.md) too.

The Kotlin port is not in this repository. It lives in the Oratio app repository.
The test store is the Gradle module `android/core/feedback-test`, package
`com.sergdort.combinefeedback.test`. When code and this file disagree, the code is right.

## Verify Before Compile-Ready Code

Add the test module to the test configuration of the module under test:

```kotlin
dependencies {
  testImplementation(project(":core:feedback-test"))
}
```

`core/feedback-test` exposes `core/feedback` and `kotlinx-coroutines-test` as `api`
dependencies. Tests use `kotlin.test` and `runTest`.

Primitives to expect:

- `TestStore(initial, machine, testScope)`: wraps the real `Store` and feedback loop.
  Pass the `TestScope` of `runTest` as `testScope`.
- `store.send(event)`: a normal function, not `suspend`. When it returns, the reducer
  has run and the feedbacks have started.
- `store.wait(timeout = 100.milliseconds) { predicate }`: a `suspend` function. It
  suspends until a state predicate holds, in virtual time. A timeout throws
  `AssertionError`.
- `store.state`: the current state. `store.store` is the underlying `Store`.
- A `Reducer` is a `fun interface`. A reducer exposed in a `companion object` can be
  called directly with `reducer.reduce(state, event)`.

## Two Tiers Of Verification

The examples use this machine. `Movies` exposes its reducer in the `companion object`,
and keeps its fetch dependency in the constructor:

```kotlin
class Movies(
  private val fetch: suspend (Int) -> List<Movie>,
) : StateMachine<Movies.State, Movies.Event> {
  enum class Status { Idle, Loading }

  data class State(
    val status: Status = Status.Idle,
    val page: Int = 0,
    val movies: PersistentList<Movie> = persistentListOf(),
  )

  sealed interface Event {
    data object FetchNext : Event
    data class DidLoad(val movies: List<Movie>) : Event
  }

  override val body
    get() = machine<State, Event> {
      reduce(reducer)
      onChange(of = { if (it.status == Status.Loading) it.page else null }) { page ->
        if (page != null) emit(Event.DidLoad(fetch(page)))
      }
    }

  companion object {
    /** Exposed so Tier 1 tests can call it directly. */
    val reducer = Reducer<State, Event> { state, event ->
      when (event) {
        Event.FetchNext -> state.copy(status = Status.Loading, page = state.page + 1)
        is Event.DidLoad -> state.copy(status = Status.Idle, movies = state.movies + event.movies)
      }
    }
  }
}
```

### Tier 1: Reducer Transition Tests

The reducer is a pure `(S, E) -> S`. Call it directly. No coroutine, no `runTest`:

```kotlin
@Test
fun `didLoad appends and returns to idle`() {
  val state = Movies.State(status = Movies.Status.Loading)
  val next = Movies.reducer.reduce(state, Movies.Event.DidLoad(listOf(Movie(1))))
  assertEquals(Movies.Status.Idle, next.status)
  assertEquals(listOf(Movie(1)), next.movies)
}
```

### Tier 2: TestStore Destination Tests

```kotlin
@Test
fun `fetchNext loads movies`() = runTest {
  val store = TestStore(
    initial = Movies.State(),
    machine = Movies { page -> listOf(Movie(page)) }, // immediate stub
    testScope = this,
  )

  store.send(Movies.Event.FetchNext)
  store.wait { it.status == Movies.Status.Idle && it.movies.isNotEmpty() }

  assertEquals(listOf(Movie(1)), store.state.movies)
}
```

The example injects the double through the constructor. Use another mechanism when the
app resolves dependencies another way.

## TestStore Workflow

### Substitute Dependencies With Test Doubles

A spy that runs on any thread needs a thread-safe counter:

```kotlin
@Test
fun `fetch is called once`() = runTest {
  val calls = AtomicInteger()
  val store = TestStore(
    initial = Movies.State(),
    machine = Movies { page -> calls.incrementAndGet(); listOf(Movie(page)) },
    testScope = this,
  )

  store.send(Movies.Event.FetchNext)
  store.wait { it.status == Movies.Status.Idle }
  assertEquals(1, calls.get())
}
```

### Ordered Waypoints When Order Is A Requirement

```kotlin
store.send(Movies.Event.FetchNext)
store.wait { it.status == Movies.Status.Loading } // the spinner must appear...
store.wait { it.status == Movies.Status.Idle } // ...before data lands
```

### Time Is Virtual

`runTest` runs `delay` in virtual time. A machine needs no injected clock. `wait` and the
`delay` in an effect use the same virtual clock. `wait` advances it, so a `delay` shorter
than the `wait` timeout needs no manual advance. A duration that a test must change stays a
constructor parameter, like `debounce` here:

```kotlin
class Search(
  private val fetch: suspend (String) -> List<String>,
  private val debounce: Duration = 300.milliseconds,
) : StateMachine<Search.State, Search.Event> {
  data class State(
    val query: String = "",
    val pendingQuery: String? = null,
    val results: List<String> = emptyList(),
  )

  sealed interface Event {
    data class QueryChanged(val query: String) : Event
    data class Loaded(val results: List<String>) : Event
  }

  override val body
    get() = machine<State, Event> {
      reduce { state, event ->
        when (event) {
          is Event.QueryChanged -> state.copy(query = event.query, pendingQuery = event.query)
          is Event.Loaded -> state.copy(pendingQuery = null, results = event.results)
        }
      }
      // A new query cancels the wait of the old one: `delay` is the debounce.
      onChange(of = { it.pendingQuery }) { query ->
        if (query != null) {
          delay(debounce)
          emit(Event.Loaded(fetch(query)))
        }
      }
    }
}
```

Test the debounce window with `advanceTimeBy` and `runCurrent`. Both need
`@OptIn(ExperimentalCoroutinesApi::class)`:

```kotlin
@Test
fun `search waits for the debounce window`() = runTest {
  val store = TestStore(Search.State(), Search({ query -> listOf("result for $query") }), this)

  store.send(Search.Event.QueryChanged("kotlin"))
  advanceTimeBy(299.milliseconds) // just before the window ends
  runCurrent()
  assertTrue(store.state.results.isEmpty())

  store.wait { it.results.isNotEmpty() } // `wait` advances virtual time itself
  assertEquals(listOf("result for kotlin"), store.state.results)
}
```

An effect whose `delay` is longer than the `wait` timeout (100 ms by default) needs a
longer `timeout`. The extra time is virtual, so the test stays fast:

```kotlin
store.wait(timeout = 10.seconds) { it.results.isNotEmpty() }
```

Or call `advanceTimeBy` and `runCurrent`, then assert on `store.state`.

Keep effects on the test scheduler. Do not switch to `Dispatchers.Default` inside an
effect. The virtual clock cannot wait for it.

## Failure Diagnostics

A timeout throws `AssertionError` at the `wait` call. The message has the last state and
the observed trajectory. It is in virtual time:

```text
wait(until) timed out after 100ms (virtual time): predicate never satisfied.
  Last state: State(status=Loading, page=1, movies=[])
  Observed trajectory:
    State(status=Idle, page=0, movies=[])
    State(status=Loading, page=1, movies=[])   <- stuck: the stub never returned?
```

The arrow comment is an example note. `TestStore` does not print it.

A stuck `wait` almost always means one of: the stub never returns, the feedback is wired to
the wrong state or event, or an effect needs more virtual time than the timeout.

Kotlin has no counterpart of the Swift `#expect` compiler bug.
