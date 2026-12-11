import CasePaths
import CombineFeedback
import CombineFeedbackTest
import Testing

/// A lane cancels a run inside the drain: when `send` returns, the task of a replaced run, of a
/// run in a closed child, and of a run in a released store is already cancelled.
@MainActor
@Suite struct LaneCancellationTests {
  /// The debounce of a search field. Without a synchronous cancel, the replaced run wakes from
  /// its sleep before it sees the cancellation, and calls the API for a stale query.
  @Test func aReplacedDebounceNeverCallsTheAPI() async {
    let clock = ManualClock()
    let apiCalls = LockedArray<String>()
    let store = TestStore(
      initial: LaneState(),
      machine: Machine<LaneState, LaneEvent> {
        laneReducer
        OnChange<LaneState, LaneEvent, String>(of: \.request) { query async in
          do {
            try await clock.sleep(for: .milliseconds(300))
            try Task.checkCancellation()
            apiCalls.append(query)
            return .response(query)
          } catch {
            return .ping
          }
        }
      }
    )

    store.send(.setRequest("s"))
    await store.runCurrent()
    store.send(.setRequest("sw"))
    // The sleep of "s" is due now. The sleep of "sw" starts in the next `runCurrent()`.
    clock.advance(by: .milliseconds(300))
    await store.runCurrent()
    clock.advance(by: .milliseconds(300))
    await store.runCurrent()

    #expect(apiCalls.values == ["sw"])
    #expect(store.state.values == ["sw"])
  }

  @Test func aNewValueCancelsTheRunningEffectBeforeSendReturns() async {
    let probe = EffectProbe()
    let store = TestStore(
      initial: LaneState(),
      machine: Machine<LaneState, LaneEvent> {
        laneReducer
        OnChange<LaneState, LaneEvent, String>(of: \.request) { request async in
          await probe.run(request)
          return .response(request)
        }
      }
    )
    store.send(.setRequest("a"))
    await store.runCurrent()

    store.send(.setRequest("b"))
    #expect(probe.log == ["a.start", "a.cancel"])

    await store.runCurrent()
    #expect(probe.log == ["a.start", "a.cancel", "b.start"])
  }

  @Test func aNilValueCancelsTheRunningEffectBeforeSendReturns() async {
    let probe = EffectProbe()
    let store = TestStore(
      initial: LaneState(request: "a"),
      machine: Machine<LaneState, LaneEvent> {
        laneReducer
        OnChange<LaneState, LaneEvent, String>(of: \.request) { request async in
          await probe.run(request)
          return .response(request)
        }
      }
    )
    await store.runCurrent()

    store.send(.setRequest(nil))
    #expect(probe.log == ["a.start", "a.cancel"])
  }

  @Test func closingAChildCancelsItsMergedEffectsBeforeSendReturns() async {
    let probe = EffectProbe()
    let store = TestStore(
      initial: LaneParentState(child: LaneState()),
      machine: parentMachine(
        OnEventMerged<LaneState, LaneEvent, String?>(\.setRequest) { request async in
          await probe.run(request ?? "nil")
          return .response(request ?? "nil")
        }
      )
    )
    store.send(.child(.setRequest("a")))
    store.send(.child(.setRequest("b")))
    await store.runCurrent()

    store.send(.close)
    #expect(probe.log == ["a.start", "b.start", "a.cancel", "b.cancel"])
  }

  @Test func closingAChildCancelsItsConflatedEffectBeforeSendReturns() async {
    let probe = EffectProbe()
    let store = TestStore(
      initial: LaneParentState(child: LaneState(request: "a")),
      machine: parentMachine(
        OnChangeConflated<LaneState, LaneEvent, String>(of: \.request) { request async in
          await probe.run(request)
          return .response(request)
        }
      )
    )
    await store.runCurrent()

    store.send(.close)
    #expect(probe.log == ["a.start", "a.cancel"])
  }

  /// The effects ignore the cancellation and answer after the child closed and opened again.
  /// Their events belong to the first child, so the second child must not get them.
  @Test func aClosedChildDropsTheEventsOfItsMergedEffects() async {
    let probe = EffectProbe()
    let store = TestStore(
      initial: LaneParentState(child: LaneState()),
      machine: parentMachine(
        OnEventMerged<LaneState, LaneEvent, String?>(\.setRequest) { request async in
          await probe.run(request ?? "nil")
          return .response(request ?? "nil")
        }
      )
    )
    store.send(.child(.setRequest("a")))
    await store.runCurrent()

    store.send(.close)
    store.send(.open(LaneState()))
    probe.finish("a")
    await store.runCurrent()

    #expect(probe.log == ["a.start", "a.cancel", "a.end"])
    #expect(store.state.child?.values == [])
  }

  @Test func aClosedChildDropsTheEventOfItsConflatedEffectAndItsWaitingValue() async {
    let probe = EffectProbe()
    let store = TestStore(
      initial: LaneParentState(child: LaneState(request: "a")),
      machine: parentMachine(
        OnChangeConflated<LaneState, LaneEvent, String>(of: \.request) { request async in
          await probe.run(request)
          return .response(request)
        }
      )
    )
    await store.runCurrent()
    store.send(.child(.setRequest("b")))

    store.send(.close)
    store.send(.open(LaneState()))
    probe.finish("a")
    await store.runCurrent()

    #expect(probe.log == ["a.start", "a.cancel", "a.end"], "the waiting value must never run")
    #expect(store.state.child?.values == [])
  }

  /// A conflated lane that was cancelled while a value waited must not stay busy: the child that
  /// opens next runs its own values.
  // MARK: An effect that ends before its lane is cancelled

  @Test func aClosedChildDropsTheQueuedEventOfALatestEffectThatHasEnded() async {
    let probe = EffectProbe()
    let store = TestStore(
      initial: LaneParentState(child: LaneState(request: "a")),
      machine: parentMachine(
        OnChange<LaneState, LaneEvent, String>(of: \.request) { request async in
          await probe.run(request)
          return .response(request)
        }
      )
    )
    await store.runCurrent()

    closeAndOpenTheChildWhileTheEffectEnds("a", of: store, probe: probe)

    #expect(probe.log == ["a.start", "a.end"])
    #expect(store.state.child?.values == [])
  }

  @Test func aClosedChildDropsTheQueuedEventOfAMergedEffectThatHasEnded() async {
    let probe = EffectProbe()
    let store = TestStore(
      initial: LaneParentState(child: LaneState()),
      machine: parentMachine(
        OnEventMerged<LaneState, LaneEvent, String?>(\.setRequest) { request async in
          await probe.run(request ?? "nil")
          return .response(request ?? "nil")
        }
      )
    )
    store.send(.child(.setRequest("a")))
    await store.runCurrent()

    closeAndOpenTheChildWhileTheEffectEnds("a", of: store, probe: probe)

    #expect(probe.log == ["a.start", "a.end"])
    #expect(store.state.child?.values == [])
  }

  @Test func aClosedChildDropsTheQueuedEventOfAConflatedEffectThatHasEnded() async {
    let probe = EffectProbe()
    let store = TestStore(
      initial: LaneParentState(child: LaneState(request: "a")),
      machine: parentMachine(
        OnChangeConflated<LaneState, LaneEvent, String>(of: \.request) { request async in
          await probe.run(request)
          return .response(request)
        }
      )
    )
    await store.runCurrent()

    closeAndOpenTheChildWhileTheEffectEnds("a", of: store, probe: probe)

    #expect(probe.log == ["a.start", "a.end"])
    #expect(store.state.child?.values == [])
  }

  /// Makes the queue of the loop hold `close`, `open`, then the event of the effect `name`.
  ///
  /// A listener runs inside the loop. It queues `close` and `open`, then runs the effect to its
  /// end, so the event of the effect is queued behind them. When the loop closes the child, the
  /// run is not in its lane any more: only the lane itself can drop the event. The new child
  /// would take the event, because it has the same event type.
  private func closeAndOpenTheChildWhileTheEffectEnds(
    _ name: String,
    of store: TestStore<LaneParentState, LaneParentEvent>,
    probe: EffectProbe
  ) {
    let inner = store.store
    let effects = store.effects
    let calls = LockedCounter()
    probe.finish(name)

    let observation = inner.observe { _ in
      guard calls.increment() == 1 else { return }
      inner.send(event: .close)
      inner.send(event: .open(LaneState()))
      effects.runCurrent()
    }
    observation.cancel()
  }

  @Test func aConflatedLaneRunsAgainAfterItWasCancelledWhileAValueWaited() async {
    let probe = EffectProbe()
    let store = TestStore(
      initial: LaneParentState(child: LaneState(request: "a")),
      machine: parentMachine(
        OnChangeConflated<LaneState, LaneEvent, String>(of: \.request) { request async in
          await probe.run(request)
          return .response(request)
        }
      )
    )
    await store.runCurrent()
    store.send(.child(.setRequest("b")))
    store.send(.close)
    await store.runCurrent()

    store.send(.open(LaneState(request: "c")))
    await store.runCurrent()
    probe.finish("c")
    store.send(.child(.setRequest("d")))
    await store.runCurrent()
    probe.finish("d")
    await store.runCurrent()

    #expect(probe.log == ["a.start", "a.cancel", "c.start", "c.end", "d.start", "d.end"])
    #expect(store.state.child?.values == ["c", "d"])
  }

  @Test func releasingTheStoreCancelsEveryRunningEffectBeforeTheReleaseReturns() async {
    let probe = EffectProbe()
    var store: TestStore<LaneState, LaneEvent>? = TestStore(
      initial: LaneState(),
      machine: Machine<LaneState, LaneEvent> {
        laneReducer
        OnEventMerged<LaneState, LaneEvent, String?>(\.setRequest) { request async in
          await probe.run(request ?? "nil")
          return .response(request ?? "nil")
        }
      }
    )
    store?.send(.setRequest("a"))
    store?.send(.setRequest("b"))
    await store?.runCurrent()

    store = nil
    #expect(probe.log == ["a.start", "b.start", "a.cancel", "b.cancel"])
  }
}
