import CombineFeedback
import CombineFeedbackTest
import Foundation
import XCTest

// A fetch + pagination + retry machine mirroring the Example `Movies` machine,
// inlined so these tests run under `swift test` without the Xcode app target.
private struct Fetcher: StateMachine {
  let fetch: @Sendable (Int) async throws -> [Int]

  struct State: Equatable {
    var items: [Int] = []
    var page: Int = 0
    var status: Status = .idle

    enum Status: Equatable {
      case idle
      case loading
      case failed(String)
    }

    // The fetch feedback is driven entirely off this derived value.
    var nextPage: Int? {
      status == .loading ? page + 1 : nil
    }
  }

  enum Event {
    case fetchNext
    case retry
    case didLoad([Int])
    case didFail(String)
  }

  @StateMachineBuilder<State, Event>
  var body: some StateMachine<State, Event> {
    reducer
    feedback
  }

  var reducer: Reducer<State, Event> {
    Reducer { state, event in
      switch event {
      case .fetchNext:
        state.status = .loading
      case .retry:
        state.status = .loading
      case let .didLoad(items):
        state.items += items
        state.page += 1
        state.status = .idle
      case let .didFail(message):
        state.status = .failed(message)
      }
    }
  }

  var feedback: OnChange<State, Event, Int> {
    OnChange(of: \.nextPage) { page async in
      do {
        return .didLoad(try await fetch(page))
      } catch {
        return .didFail("\(error)")
      }
    }
  }
}

// A search that waits on an injected clock before it answers. A new query replaces the wait.
private struct Search: StateMachine {
  let clock: any Clock<Duration>

  struct State: Equatable {
    var query = ""
    var searched: [String] = []
  }

  enum Event {
    case setQuery(String)
    case didSearch(String)
  }

  @StateMachineBuilder<State, Event>
  var body: some StateMachine<State, Event> {
    Reducer<State, Event> { state, event in
      switch event {
      case let .setQuery(query): state.query = query
      case let .didSearch(query): state.searched.append(query)
      }
    }
    OnChange(of: { $0.query.isEmpty ? nil : $0.query }) { [clock] (query: String) async in
      try? await clock.sleep(for: .milliseconds(300))
      return Event.didSearch(query)
    }
  }
}

@MainActor
final class TestStoreTests: XCTestCase {
  func test_fetchNext_reaches_loaded() async {
    let store = TestStore(
      initial: Fetcher.State(),
      machine: Fetcher(fetch: { page in [page * 10, page * 10 + 1] })
    )

    store.send(.fetchNext)
    await store.runCurrent()

    XCTAssertEqual(store.state, Fetcher.State(items: [10, 11], page: 1, status: .idle))
  }

  func test_pagination_two_pages_in_order() async {
    let store = TestStore(
      initial: Fetcher.State(),
      machine: Fetcher(fetch: { page in [page * 10] })
    )

    store.send(.fetchNext)
    await store.runCurrent()
    XCTAssertEqual(store.state, Fetcher.State(items: [10], page: 1, status: .idle))

    store.send(.fetchNext)
    await store.runCurrent()
    XCTAssertEqual(store.state, Fetcher.State(items: [10, 20], page: 2, status: .idle))
  }

  // A state that the loop leaves when the effect answers (the spinner) is the state between
  // `send` and `runCurrent()`. The effect does not run before `runCurrent()`, so the test
  // reads the spinner with no race.
  func test_a_waiting_state_is_readable_between_send_and_runCurrent() async {
    let store = TestStore(
      initial: Fetcher.State(),
      machine: Fetcher(fetch: { page in [page * 10] })
    )

    store.send(.fetchNext)
    XCTAssertEqual(store.state, Fetcher.State(status: .loading))

    await store.runCurrent()
    XCTAssertEqual(store.state, Fetcher.State(items: [10], page: 1, status: .idle))
  }

  func test_retry_after_failure_reaches_loaded() async {
    let shouldFail = LockedFlag(true)
    let store = TestStore(
      initial: Fetcher.State(),
      machine: Fetcher(fetch: { page in
        if shouldFail.swap(false) {
          throw FetchFailure()
        }
        return [page * 10]
      })
    )

    store.send(.fetchNext)
    await store.runCurrent()
    XCTAssertEqual(store.state, Fetcher.State(status: .failed("FetchFailure()")))

    store.send(.retry)
    await store.runCurrent()
    XCTAssertEqual(store.state, Fetcher.State(items: [10], page: 1, status: .idle))
  }

  // Time is a dependency: the test advances the clock, then runs the effects.
  func test_a_clock_sleep_ends_after_the_test_advances_the_clock_and_runs_the_effects() async {
    let clock = ManualClock()
    let store = TestStore(initial: Search.State(), machine: Search(clock: clock))

    store.send(.setQuery("s"))
    await store.runCurrent()  // The effect starts and sleeps.
    store.send(.setQuery("sw"))
    await store.runCurrent()

    clock.advance(by: .milliseconds(299))
    await store.runCurrent()
    XCTAssertEqual(store.state.searched, [])

    clock.advance(by: .milliseconds(1))
    XCTAssertEqual(store.state.searched, [], "the clock only makes the effect ready")
    await store.runCurrent()
    XCTAssertEqual(store.state.searched, ["sw"])
  }
}

private struct FetchFailure: Error {}

private final class LockedFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Bool
  init(_ value: Bool) { self.value = value }
  /// Returns the current value and stores `next`.
  func swap(_ next: Bool) -> Bool {
    lock.lock(); defer { lock.unlock() }
    let old = value
    value = next
    return old
  }
}
