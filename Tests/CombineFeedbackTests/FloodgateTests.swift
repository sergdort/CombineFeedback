@testable import CombineFeedback
import Foundation
import Synchronization
import Testing

/// The queue and the drain of the loop: what the end of the loop refuses, and what threads
/// that send at the same time can rely on.
///
/// The two tests with threads have real parallelism as their subject. They join the threads
/// and then check an invariant. They never wait for time to pass.
@Suite struct FloodgateTests {
  @Test func anEndedLoopReducesNoLaterEvent() {
    let gate = countingGate()
    gate.send(1)

    gate.end()
    gate.send(1)

    #expect(gate.state == 1)
  }

  @Test func anEndedLoopEndsANewObserverAtOnceAndGivesItNoState() {
    let gate = countingGate()
    gate.end()

    let states = LockedArray<Int>()
    let ends = LockedCounter()
    let observation = gate.observe(onState: states.append, onEnd: { _ = ends.increment() })

    #expect(states.values == [])
    #expect(ends.value == 1)
    withExtendedLifetime(observation) {}
  }

  @Test func theEndOfTheLoopEndsItsObserversOnce() {
    let gate = countingGate()
    let ends = LockedCounter()
    let observation = gate.observe(onState: { _ in }, onEnd: { _ = ends.increment() })

    gate.end()
    gate.end()

    #expect(ends.value == 1)
    withExtendedLifetime(observation) {}
  }

  /// The reducer of the first event sends a second event and then ends the loop. The second
  /// event waits in the queue at that moment, so the end must drop it.
  @Test func theEndOfTheLoopDropsTheEventsThatWaitInTheQueue() {
    let reduced = LockedArray<Int>()
    let box = Protected<Floodgate<Int, Int>?>(nil)
    let gate = Floodgate<Int, Int>(
      state: 0,
      reducer: Reducer { _, event in
        reduced.append(event)
        guard event == 1, let gate = box.withLock({ $0 }) else { return }
        gate.send(2)
        gate.end()
      },
      feedbacks: [],
      executor: nil
    )
    box.withLock { $0 = gate }

    gate.send(1)

    #expect(reduced.values == [1])
    box.withLock { $0 = nil }
  }

  /// Two threads send one event each at the same time, many times. A thread that cannot take
  /// the drain leaves its event in the queue. The thread that holds the drain must see that
  /// event even when it was added after the last look at the queue: when both sends have
  /// returned, both events are reduced.
  ///
  /// The race needs a window of a few instructions, so one round rarely meets it. Without
  /// the second look at the queue, one round in some thousands loses an event (measured: the
  /// first loss came between round 2000 and round 18000 in six runs).
  @Test func twoThreadsThatSendAtTheSameTimeLoseNoEvent() {
    let gate = countingGate()
    for round in 1 ... 100_000 {
      DispatchQueue.concurrentPerform(iterations: 2) { _ in gate.send(1) }
      guard gate.state == round * 2 else {
        Issue.record("round \(round): \(gate.state) of \(round * 2) events are reduced after both sends returned")
        return
      }
    }
  }

  /// Threads send while another thread ends the loop. The command that a thread reduces at
  /// the moment of the end can finish, so at most one reduction ends after `end()` returned.
  /// After that the loop reduces nothing.
  @Test func theEndOfTheLoopStopsTheReductionsOfThreadsThatStillSend() {
    for round in 1 ... 200 {
      let hasEnded = Atomic(false)
      let reductions = Atomic(0)
      let lateReductions = Atomic(0)
      let gate = Floodgate<Int, Int>(
        state: 0,
        reducer: Reducer { state, event in
          state += event
          reductions.add(1, ordering: .sequentiallyConsistent)
          if hasEnded.load(ordering: .sequentiallyConsistent) {
            lateReductions.add(1, ordering: .sequentiallyConsistent)
          }
        },
        feedbacks: [],
        executor: nil
      )

      DispatchQueue.concurrentPerform(iterations: 4) { thread in
        guard thread == 0 else {
          for _ in 0 ..< 500 { gate.send(1) }
          return
        }
        // The loop ends in the middle of the sends, not before the first and not after the last.
        while reductions.load(ordering: .sequentiallyConsistent) < 100 {}
        gate.end()
        hasEnded.store(true, ordering: .sequentiallyConsistent)
      }

      let total = gate.state
      gate.send(1)
      guard lateReductions.load(ordering: .sequentiallyConsistent) <= 1, total < 1500, gate.state == total else {
        Issue.record(
          """
          round \(round): \(lateReductions.load(ordering: .sequentiallyConsistent)) reductions ended after the end, \
          \(total) of 1500 events were reduced, and the state is \(gate.state) after one more send
          """
        )
        return
      }
    }
  }

  private func countingGate() -> Floodgate<Int, Int> {
    Floodgate(state: 0, reducer: Reducer { state, event in state += event }, feedbacks: [], executor: nil)
  }
}
