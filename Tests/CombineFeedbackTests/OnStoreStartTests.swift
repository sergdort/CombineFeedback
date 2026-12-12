import CombineFeedback
import CombineFeedbackTest
import Foundation
import XCTest

final class OnStoreStartTests: XCTestCase {
  func test_onStoreStart_subscribes_once_for_store_lifetime() async {
    let source = ControlledAsyncSequence<OnStoreStartEvent>()
    let factoryCalls = LockedCounter()
    var store: Store<OnStoreStartState, OnStoreStartEvent>? = Store(
      initial: OnStoreStartState(),
      machine: makeMachine(source: source, factoryCalls: factoryCalls)
    )
    let (states, observation) = recordStates(of: store)
    await source.waitForIterator()
    var iterator = states.makeAsyncIterator()
    let initialState = await iterator.next()

    XCTAssertEqual(initialState, OnStoreStartState())
    XCTAssertEqual(factoryCalls.value, 1)
    XCTAssertEqual(source.numberOfIterators, 1)

    source.yield(.append("first"))
    let firstState = await iterator.next()
    XCTAssertEqual(firstState, OnStoreStartState(values: ["first"]))

    source.yield(.append("second"))
    let secondState = await iterator.next()
    XCTAssertEqual(secondState, OnStoreStartState(values: ["first", "second"]))
    XCTAssertEqual(factoryCalls.value, 1)
    XCTAssertEqual(source.numberOfIterators, 1)

    store = nil
    await source.waitForTermination()
    observation?.cancel()
  }

  func test_onStoreStart_forwards_sequence_events() async {
    let source = ControlledAsyncSequence<OnStoreStartEvent>()
    var store: Store<OnStoreStartState, OnStoreStartEvent>? = Store(
      initial: OnStoreStartState(),
      machine: makeMachine(source: source)
    )
    let (states, observation) = recordStates(of: store)
    await source.waitForIterator()
    var iterator = states.makeAsyncIterator()
    _ = await iterator.next()

    source.yield(.append("forwarded"))
    let forwardedState = await iterator.next()
    XCTAssertEqual(forwardedState, OnStoreStartState(values: ["forwarded"]))

    store = nil
    await source.waitForTermination()
    observation?.cancel()
  }

  func test_onStoreStart_accepts_raw_asyncStream() async {
    let stream = AsyncStream<OnStoreStartEvent>.makeStream()
    var store: Store<OnStoreStartState, OnStoreStartEvent>? = Store(
      initial: OnStoreStartState(),
      machine: Machine {
        makeReducer(blockControl: nil, reducedValues: nil)
        OnStoreStart<OnStoreStartState, OnStoreStartEvent, AsyncStream<OnStoreStartEvent>> {
          stream.stream
        }
      }
    )
    let (states, observation) = recordStates(of: store)
    var iterator = states.makeAsyncIterator()
    _ = await iterator.next()

    stream.continuation.yield(.append("raw stream"))
    let stateAfterRawEvent = await iterator.next()
    XCTAssertEqual(stateAfterRawEvent, OnStoreStartState(values: ["raw stream"]))

    stream.continuation.finish()
    store = nil
    observation?.cancel()
  }

  func test_onStoreStart_does_not_restart_after_finite_sequence_finishes() async {
    let source = ControlledAsyncSequence<OnStoreStartEvent>()
    let factoryCalls = LockedCounter()
    var store: Store<OnStoreStartState, OnStoreStartEvent>? = Store(
      initial: OnStoreStartState(),
      machine: makeMachine(source: source, factoryCalls: factoryCalls)
    )
    let (states, observation) = recordStates(of: store)
    await source.waitForIterator()
    var iterator = states.makeAsyncIterator()
    _ = await iterator.next()

    source.yield(.append("finite"))
    source.finish()
    let finiteState = await iterator.next()
    XCTAssertEqual(finiteState, OnStoreStartState(values: ["finite"]))
    await source.waitForTermination()

    // A real state event arrives after the sequence ended.
    store?.send(event: .append("after termination"))
    let stateAfterTermination = await iterator.next()
    XCTAssertEqual(
      stateAfterTermination,
      OnStoreStartState(values: ["finite", "after termination"])
    )
    XCTAssertEqual(factoryCalls.value, 1)
    XCTAssertEqual(source.numberOfIterators, 1)

    store = nil
    observation?.cancel()
  }

  func test_onStoreStart_store_cancellation_drops_queued_events() async {
    let source = ControlledAsyncSequence<OnStoreStartEvent>()
    let input = ControlledAsyncSequence<OnStoreStartEvent>()
    let blockControl = BlockingControl()
    let reducedValues = LockedArray<String>()
    var store: Store<OnStoreStartState, OnStoreStartEvent>? = Store(
      initial: OnStoreStartState(),
      machine: makeMachine(
        source: source,
        input: input,
        blockControl: blockControl,
        reducedValues: reducedValues
      )
    )

    await source.waitForIterator()
    await input.waitForIterator()

    // An effect sends `.block`, so no thread that holds the store is inside the reducer and
    // `store = nil` below can end the store while the reducer is still blocked.
    input.yield(.block)
    blockControl.waitUntilStarted()

    // The first sequence output reaches the Floodgate while the `.block` reduction holds the
    // drain, so it is queued and the send returns. `next()` call 2 can only begin after that
    // output has returned to the sequence iterator.
    source.yield(.append("queued"))
    source.yield(.append("also queued"))
    await source.waitForNextCall(2)

    // The release ends the queue at once: the two queued outputs are dropped. The lanes are
    // cancelled inside the drain, so the sequence ends after the blocked reduction returns.
    withExtendedLifetime(store) {}
    store = nil
    blockControl.unblock()
    blockControl.waitUntilFinished()
    await source.waitForTermination()

    XCTAssertEqual(reducedValues.values, ["block"])
  }

  func test_onStoreStart_cancel_after_next_returns_still_terminates_the_sequence() {
    // Producers such as AsyncStream learn that an observer is gone only when a
    // cancelled task calls next(). This sequence cancels the observing task
    // after next() returns a value, which is the window where cancellation
    // used to end the loop without telling the producer.
    let effects = TestEffectExecutor()
    let source = ControlledAsyncSequence<OnStoreStartEvent>()
    let reducedValues = LockedArray<String>()
    let store = Store<OnStoreStartState, OnStoreStartEvent>(
      initial: OnStoreStartState(),
      machine: Machine {
        makeReducer(blockControl: nil, reducedValues: reducedValues)
        OnStoreStart<
          OnStoreStartState,
          OnStoreStartEvent,
          CancelsObserverAfterEachValue<ControlledAsyncSequence<OnStoreStartEvent>.Sequence>
        > {
          CancelsObserverAfterEachValue(base: source.sequence)
        }
      },
      effects: effects
    )
    effects.runCurrent()
    XCTAssertFalse(source.hasTerminated)

    source.yield(.append("after cancel"))
    effects.runCurrent()

    XCTAssertTrue(source.hasTerminated, "the cancelled task called next() again")
    // The task cancelled itself. The lane did not cancel the run, so its event is not stale.
    XCTAssertEqual(reducedValues.values, ["after cancel"])
    withExtendedLifetime(store) {}
  }
}

/// Cancels the task that iterates it after each value it returns, so a test can
/// place cancellation between `next()` and the loop body without timing.
private struct CancelsObserverAfterEachValue<Base: AsyncSequence & Sendable>: AsyncSequence, Sendable
where Base.Failure == Never {
  typealias Element = Base.Element
  typealias Failure = Never

  let base: Base

  func makeAsyncIterator() -> Iterator {
    Iterator(base: base.makeAsyncIterator())
  }

  struct Iterator: AsyncIteratorProtocol {
    var base: Base.AsyncIterator

    mutating func next() async -> Element? {
      let value = await base.next(isolation: nil)
      if value != nil {
        withUnsafeCurrentTask { $0?.cancel() }
      }
      return value
    }
  }
}

private func makeMachine(
  source: ControlledAsyncSequence<OnStoreStartEvent>,
  factoryCalls: LockedCounter? = nil,
  input: ControlledAsyncSequence<OnStoreStartEvent> = ControlledAsyncSequence(),
  blockControl: BlockingControl? = nil,
  reducedValues: LockedArray<String>? = nil
) -> Machine<OnStoreStartState, OnStoreStartEvent> {
  Machine {
    makeReducer(blockControl: blockControl, reducedValues: reducedValues)
    OnStoreStart<
      OnStoreStartState,
      OnStoreStartEvent,
      ControlledAsyncSequence<OnStoreStartEvent>.Sequence
    > {
      input.sequence
    }
    OnStoreStart<
      OnStoreStartState,
      OnStoreStartEvent,
      ControlledAsyncSequence<OnStoreStartEvent>.Sequence
    > {
      if let factoryCalls {
        _ = factoryCalls.increment()
      }
      return source.sequence
    }
  }
}

private func makeReducer(
  blockControl: BlockingControl?,
  reducedValues: LockedArray<String>?
) -> Reducer<OnStoreStartState, OnStoreStartEvent> {
  Reducer { state, event in
    switch event {
    case let .append(value):
      state.values.append(value)
      reducedValues?.append(value)
    case .block:
      blockControl?.block()
      state.values.append("block")
      reducedValues?.append("block")
      blockControl?.markFinished()
    }
  }
}

/// Returns every state of `store` in order, starting with the current state. The stream has
/// no limit, so a slow reader loses no state. `Store.states` keeps only the newest state.
private func recordStates(
  of store: Store<OnStoreStartState, OnStoreStartEvent>?
) -> (AsyncStream<OnStoreStartState>, StoreObservation?) {
  let (stream, continuation) = AsyncStream<OnStoreStartState>.makeStream()
  let observation = store?.observe { continuation.yield($0) }
  return (stream, observation)
}

private final class BlockingControl: @unchecked Sendable {
  private let started = DispatchSemaphore(value: 0)
  private let release = DispatchSemaphore(value: 0)
  private let finished = DispatchSemaphore(value: 0)

  func block() {
    started.signal()
    release.wait()
  }

  func waitUntilStarted() {
    started.wait()
  }

  func unblock() {
    release.signal()
  }

  func markFinished() {
    finished.signal()
  }

  func waitUntilFinished() {
    finished.wait()
  }
}

private struct OnStoreStartState: Equatable, Sendable {
  var values: [String] = []
}

private enum OnStoreStartEvent: Sendable {
  case append(String)
  case block
}
