# CombineFeedback State Machines: Kotlin Reference

Load this file for Kotlin (Android) work. `SKILL.md` explains each concept. This file
shows the Kotlin code for it. Headings match the headings in `SKILL.md`.

The Kotlin port is not in this repository. It lives in the Oratio app repository as the
Gradle module `android/core/feedback`, package
`com.sergdort.combinefeedback`. It ports the Swift library. When code and this file
disagree, the code is right. To port a Swift machine, read `translation.md` in this
folder first.

## Primitives

Import from `com.sergdort.combinefeedback`: `StateMachine`, `machine`, `MachineBuilder`,
`Reducer`, `Lens`, `Prism`, `Store`.

A machine is a class that implements `StateMachine<State, Event>`. Its `body` is built
with `machine<State, Event> { ... }`. The builder has these functions:

| Function | Use |
|---|---|
| `reduce { state, event -> newState }` | Pure transition. Returns the new state. |
| `onChange(of = { state -> value }) { value -> ... }` | Effect that follows derived state. Runs with `null` too. |
| `onEvent<Event.X> { x -> ... }` | Effect for one event type. |
| `sideEffect { state, event -> }` | Synchronous work that emits nothing. |
| `sideEffectAsync { state, event -> }` | Suspending work that emits nothing. Must not block: the body can start inline in the drain. Use `withContext(Dispatchers.IO)` for blocking work. |
| `onStoreStart { ... }` | Effect that runs once, when the store starts. |
| `scope(state = Lens, event = Prism) { child }` | Route a child machine. |
| `include(machine)` | Add a machine with the same state and event types. |

The event type parameter is `E : Any`. An event is never `null`, because the Floodgate
uses `null` for an empty queue. Make an event a sealed type with `data object` cases.

Effect bodies have the type `suspend FlowCollector<E>.(V) -> Unit`. Call `emit(event)` to
send an event into the loop.

`body` must be a getter, not an initialized property. See "Body Is A Getter" in
`translation.md`.

## Make Impossible States Unrepresentable

Use a sealed interface for mutually exclusive lifecycle modes. This is the plain form:

```kotlin
sealed interface FetchState {
  data object Idle : FetchState
  data class Fetching(val params: Page) : FetchState
  data class Success(val value: MoviePage) : FetchState
  data class Failure(val error: ErrorState) : FetchState
}
```

Use a data class for facts that can coexist:

```kotlin
data class SearchState(
  val query: String,
  val selectedFilter: Filter,
  val results: Fetch.State<SearchResults, SearchRequest>,
)
```

Derive request state from the mode that owns it. The extension below belongs to the
generic `Fetch.State` in "Canonical Concept: Fetch":

```kotlin
/** The request is derived from the mode that owns it. */
val <Params> Fetch.State<*, Params>.request: Params?
  get() = (this as? Fetch.State.Fetching<Params>)?.params
```

## Prefer Reusable Machines For Recurring Lifecycle Behavior

Inject dependencies through the constructor. An effect function is a `suspend` function
type:

```kotlin
class Fetch<Value, Params : Any>(
  private val fetch: suspend (Params) -> Value,
) : StateMachine<Fetch.State<Value, Params>, Fetch.Event<Value, Params>>
```

## Compose Child Machines Explicitly

Expose child state and child events so `scope` can route them. `scope` takes a `Lens` for
the state and a `Prism` for the event:

```kotlin
class MoviesScreen(
  fetchPage: suspend (Page) -> MoviePage,
) : StateMachine<MoviesScreen.State, MoviesScreen.Event> {
  data class State(
    val movies: Fetch.State<MoviePage, Page> = Fetch.State.Idle,
    val selectedMovieId: Int? = null,
  )

  sealed interface Event {
    data class Movies(val event: Fetch.Event<MoviePage, Page>) : Event
    data class MovieTapped(val id: Int) : Event
  }

  private val fetch = Fetch(fetchPage)

  override val body
    get() = machine<State, Event> {
      reduce { state, event ->
        when (event) {
          is Event.MovieTapped -> state.copy(selectedMovieId = event.id)
          is Event.Movies -> state // the child machine handles it
        }
      }
      scope(
        state = Lens(get = { it.movies }, set = { state, movies -> state.copy(movies = movies) }),
        event = Prism(
          extract = { (it as? Event.Movies)?.event },
          embed = { Event.Movies(it) },
        ),
      ) { fetch }
    }
}
```

`Lens(get, set)` reads and writes the child state. `Prism(extract, embed)` finds the child
event in a parent event and wraps a child event into a parent event.

## Canonical Concept: Fetch

This code compiles against `core/feedback`. It differs from the Swift version in three
ways:

- A `Result` event becomes two events, `Succeeded` and `Failed`.
- `ErrorState` is an app type. Define it in the app.
- `onChange` also runs with `null`, so the body checks for `null`.

```kotlin
data class ErrorState(val message: String)

class Fetch<Value, Params : Any>(
  private val fetch: suspend (Params) -> Value,
) : StateMachine<Fetch.State<Value, Params>, Fetch.Event<Value, Params>> {
  sealed interface State<out Value, out Params> {
    data object Idle : State<Nothing, Nothing>
    data class Fetching<out Params>(val params: Params) : State<Nothing, Params>
    data class Success<out Value>(val value: Value) : State<Value, Nothing>
    data class Failure(val error: ErrorState) : State<Nothing, Nothing>
  }

  sealed interface Event<out Value, out Params> {
    data class Fetch<out Params>(val params: Params) : Event<Nothing, Params>
    data object Cancel : Event<Nothing, Nothing>
    data class Succeeded<out Value>(val value: Value) : Event<Value, Nothing>
    data class Failed(val error: ErrorState) : Event<Nothing, Nothing>
  }

  override val body
    get() = machine<State<Value, Params>, Event<Value, Params>> {
      reduce { state, event ->
        when (event) {
          is Event.Fetch -> State.Fetching(event.params)
          Event.Cancel -> State.Idle
          is Event.Succeeded -> State.Success(event.value)
          is Event.Failed -> State.Failure(event.error)
        }
      }

      onChange(of = { it.request }) { params ->
        if (params != null) {
          try {
            emit(Event.Succeeded(fetch(params)))
          } catch (error: CancellationException) {
            throw error
          } catch (error: Exception) {
            emit(Event.Failed(ErrorState(error.message ?: "Unknown error")))
          }
        }
      }
    }
}
```

`CancellationException` comes from `kotlinx.coroutines`. Rethrow it before you catch
`Exception`. Otherwise a cancelled effect emits a `Failed` event.

`State` and `Event` use `out` type parameters so that `Idle` and `Cancel` fit every
`Fetch<Value, Params>`. The `request` extension is in "Make Impossible States
Unrepresentable".
