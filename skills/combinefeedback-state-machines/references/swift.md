# CombineFeedback State Machines: Swift Reference

Load this file for Swift (iOS) work. `SKILL.md` explains each concept. This file shows
the Swift code for it. Headings match the headings in `SKILL.md`.

## Primitives

Swift names for the primitives in the `SKILL.md` table: `StateMachine`, `Reducer`,
`OnChange`, `OnEvent`, `OnChangeConflated`, `OnEventMerged`, `OnEventOnMain`, `SideEffect`, `OnStoreStart`, `Scope`, and `IfLet`.
A reducer is usually `(inout State, Event) -> Void`.

## Make Impossible States Unrepresentable

Use sum types for mutually exclusive lifecycle modes:

```swift
enum State {
  case idle
  case fetching(Params)
  case success(Success)
  case failure(ErrorState)
}
```

Use product types for facts that can coexist:

```swift
struct State {
  var query: String
  var selectedFilter: Filter
  var results: Fetch<SearchResults, SearchRequest>.State
}
```

Derive request state from the mode that owns it:

```swift
extension Fetch.State {
  var request: Params? {
    guard case let .fetching(params) = self else { return nil }
    return params
  }
}
```

## Prefer Reusable Machines For Recurring Lifecycle Behavior

Inject dependencies through the machine initializer:

```swift
struct Fetch<Success, Params>: StateMachine {
  let fetch: (Params) async throws -> Success
}
```

## Compose Child Machines Explicitly

Expose child state and child events so `Scope` can route them:

```swift
struct MoviesScreen: StateMachine {
  struct State {
    var movies: Fetch<MoviePage, Page>.State
    var selectedMovieID: Movie.ID?
  }

  enum Event {
    case movies(Fetch<MoviePage, Page>.Event)
    case movieTapped(Movie.ID)
  }
}
```

## Execution Order

Inline in the drain, before an idle store's `send` returns:

| Form | Example |
| --- | --- |
| `SideEffect(synchronous:)` | `SideEffect(synchronous: { state, event in player.stop() })` |
| `OnChange` or `OnEvent` with a closure that returns an `Event` | `OnChange(of: \.command) { command in run(command); return .commandIssued }` |
| `OnEventOnMain`, when the main thread reduces the event | `OnEventOnMain(\.pickerTapped) { state, _, send in showPicker { send(.picked($0)) } }` |

Later, from a `Task`: every `async` closure form, the `AsyncSequence` forms, and
`SideEffect` with an `async` closure. A new value of an `OnChange` projection cancels the
task it started, but a result already emitted is still reduced, so tag results with
the request identity.

`Store(initial:machine:)` drains on the thread that calls `send`. A machine whose
effects call `@MainActor` code must receive every event on the main actor. A callback
from another thread sends from that thread, and its effects run there too. `OnEventOnMain` is
the exception: its effect always runs on the main actor.

## Canonical Concept: Fetch

This is conceptual Swift-like pseudo-code, not a drop-in generic implementation.

```swift
struct Fetch<Success, Params>: StateMachine where Params: Equatable {
  let fetch: (Params) async throws -> Success

  enum State {
    case idle
    case fetching(Params)
    case success(Success)
    case failure(ErrorState)

    var request: Params? {
      guard case let .fetching(params) = self else { return nil }
      return params
    }
  }

  enum Event {
    case fetch(Params)
    case cancel
    case response(Result<Success, ErrorState>)
  }

  var body: some StateMachine<State, Event> {
    Reducer { state, event in
      switch event {
      case let .fetch(params):
        state = .fetching(params)

      case .cancel:
        state = .idle

      case let .response(.success(value)):
        state = .success(value)

      case let .response(.failure(error)):
        state = .failure(error)
      }
    }

    OnChange(of: \.request) { params in
      do {
        return .response(.success(try await fetch(params)))
      } catch {
        return .response(.failure(ErrorState(error)))
      }
    }
  }
}
```
