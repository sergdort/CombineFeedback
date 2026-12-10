import CombineFeedback
import Foundation
import Synchronization
import Testing

struct SynchronousSideEffectTests {
  @Test func receivesPostReductionStateInOrderBeforeSequentialSendReturns() {
    let calls = LockedArray<Call>()
    let thread = ObjectIdentifier(Thread.current)
    let store = Store(initial: [Int](), machine: Machine {
      Reducer<[Int], Int> { $0.append($1) }
      SideEffect<[Int], Int>(synchronous: { state, event in
        #expect(ObjectIdentifier(Thread.current) == thread)
        calls.append(Call(state: state, event: event))
      })
    })

    #expect(calls.values == [])
    store.send(event: 1)
    #expect(calls.values == [Call(state: [1], event: 1)])
    #expect(store.state == [1])
    store.send(event: 2)
    #expect(calls.values == [Call(state: [1], event: 1), Call(state: [1, 2], event: 2)])
    #expect(store.state == [1, 2])
  }

  @Test func reentrantSendIsQueuedUntilCurrentEffectReturns() {
    let calls = LockedArray<Call>()
    let trace = LockedArray<String>()
    let target = WeakStore()
    let store = Store(initial: [Int](), machine: Machine {
      Reducer<[Int], Int> { $0.append($1) }
      SideEffect<[Int], Int>(synchronous: { state, event in
        trace.append("begin \(event)")
        calls.append(Call(state: state, event: event))
        if event == 1 {
          target.store?.send(event: 2)
          #expect(calls.values == [Call(state: [1], event: 1)])
          #expect(target.store?.state == [1])
          trace.append("nested send returned")
        }
        trace.append("end \(event)")
      })
    })
    target.store = store

    store.send(event: 1)

    #expect(trace.values == ["begin 1", "nested send returned", "end 1", "begin 2", "end 2"])
    #expect(calls.values == [Call(state: [1], event: 1), Call(state: [1, 2], event: 2)])
    #expect(store.state == [1, 2])
  }

  @Test func unlabeledAsyncInitializerStillRuns() async {
    let (stream, continuation) = AsyncStream<Call>.makeStream()
    let store = Store(initial: [Int](), machine: Machine {
      Reducer<[Int], Int> { $0.append($1) }
      SideEffect<[Int], Int> { state, event in
        await record(Call(state: state, event: event), to: continuation)
      }
    })
    store.send(event: 1)
    var iterator = stream.makeAsyncIterator()
    let call = await iterator.next()
    #expect(call == Call(state: [1], event: 1))
    withExtendedLifetime(store) {}
    continuation.finish()
  }
}

private struct Call: Equatable, Sendable {
  let state: [Int]
  let event: Int
}

private func record(_ call: Call, to continuation: AsyncStream<Call>.Continuation) async {
  continuation.yield(call)
}

/// A weak reference to the store, so the effect can send to the store that owns it without a
/// retain cycle.
private final class WeakStore: Sendable {
  private struct Reference: Sendable {
    weak var store: Store<[Int], Int>?
  }

  private let reference = Mutex(Reference())

  var store: Store<[Int], Int>? {
    get { reference.withLock { $0.store } }
    set { reference.withLock { $0.store = newValue } }
  }
}
