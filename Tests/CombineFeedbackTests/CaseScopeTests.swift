import CasePaths
import CombineFeedback
import CombineFeedbackTest
import Testing

/// `Scope` on a case of an enum, below a `Scope` on the enum field of the parent. This is the
/// shape of a wizard: the parent holds the `page` and a `draft`, each page is a child machine,
/// and the parent reduces the raw events of the pages to fill the draft.
///
/// ```
/// Onboarding                                   reduces .show, and the raw events of the pages
/// └── Scope(state: \.page, event: \.self)      WritableKeyPath scope: the enum is always there
///     └── Pages                                StateMachine<Page, OnboardingEvent>
///         ├── Scope(state: \.hello, event: \.hello)        CaseKeyPath scope
///         └── Scope(state: \.narrator, event: \.narrator)  CaseKeyPath scope
/// ```
///
/// The tests pin four rules:
/// 1. The effects of a page are cancelled when the enum leaves its case.
/// 2. They start again from scratch when the enum comes back.
/// 3. An event of a page that is not current never reaches that page. The parent still reduces it.
/// 4. The nested form routes events and state between the parent and the current page.
@MainActor
@Suite struct CaseScopeTests {
  // MARK: Leaving a case

  /// The effects ignore the cancellation and wait for the test. So the log shows the moment of
  /// the cancel: when `send` returns, not when the effect ends.
  @Test func leavingTheCaseCancelsTheLanesOfThePageBeforeSendReturns() {
    let probes = NarratorProbes()
    let store = makeStore(page: .narrator(NarratorState(query: "q")), probes: probes)
    store.send(.narrator(.preview("p")))
    store.runCurrent()
    #expect(probes.queries.log == ["a.start"])
    #expect(probes.previews.log == ["a.start"])
    #expect(probes.observations.values.count == 1)
    #expect(probes.observation(0)?.hasTerminated == false)

    store.send(.show(.intent))
    #expect(probes.queries.log == ["a.start", "a.cancel"], "the OnChange lane")
    #expect(probes.previews.log == ["a.start", "a.cancel"], "the OnEvent lane")

    // The observation ends when its cancelled task takes its next turn.
    store.runCurrent()
    #expect(probes.observation(0)?.hasTerminated == true, "the observation")
    #expect(store.state.page == .intent)
  }

  // MARK: Returning to a case

  @Test func returningToTheCaseStartsTheLanesOfThePageAgainFromScratch() {
    let probes = NarratorProbes()
    let store = makeStore(page: .narrator(NarratorState(query: "q")), probes: probes)
    store.send(.narrator(.preview("p")))
    store.runCurrent()
    store.send(.show(.book))
    store.runCurrent()

    // The same query as before: a lane that kept its last value would not run again.
    store.send(.show(.narrator(NarratorState(query: "q"))))
    store.runCurrent()
    #expect(probes.queries.log == ["a.start", "a.cancel", "b.start"], "the OnChange lane")
    #expect(probes.observations.values.count == 2, "the observation")
    #expect(probes.observation(0)?.hasTerminated == true)
    #expect(probes.observation(1)?.hasTerminated == false)

    store.send(.narrator(.preview("p")))
    store.runCurrent()
    #expect(probes.previews.log == ["a.start", "a.cancel", "b.start"], "the OnEvent lane")
  }

  /// The effects of the first visit ignore the cancellation and answer after the page came back.
  /// Their events belong to the first visit, so the new page must not get them.
  @Test func theEffectsOfTheFirstVisitNeverAnswerTheSecondVisit() {
    let probes = NarratorProbes()
    let store = makeStore(page: .narrator(NarratorState(query: "q")), probes: probes)
    store.send(.narrator(.preview("p")))
    store.runCurrent()
    store.send(.show(.book))
    store.send(.show(.narrator(NarratorState(query: "q"))))
    store.send(.narrator(.preview("p")))
    store.runCurrent()

    probes.queries.finish("a")
    probes.previews.finish("a")
    store.runCurrent()
    #expect(probes.queries.log == ["a.start", "a.cancel", "b.start", "a.end"])
    #expect(store.state.page[case: \.narrator]?.results == [])
    #expect(store.state.page[case: \.narrator]?.previews == [])
    #expect(store.state.draft.lastPreview == nil, "the parent does not hear the old run either")

    probes.queries.finish("b")
    probes.previews.finish("b")
    store.runCurrent()
    #expect(store.state.page[case: \.narrator]?.results == ["q"])
    #expect(store.state.page[case: \.narrator]?.previews == ["p"])
    #expect(store.state.draft.lastPreview == "p")
  }

  // MARK: Events of a page that is not current

  @Test func anEventOfAnotherPageNeverReachesThePage() {
    let probes = NarratorProbes()
    let store = makeStore(page: .book, probes: probes)

    store.send(.narrator(.voiceSelected("v")))
    store.send(.narrator(.preview("p")))
    store.runCurrent()

    #expect(probes.reduced.values == [], "the reducer of the page")
    #expect(probes.previews.log == [], "the OnEvent lane of the page")
    #expect(probes.queries.log == [])
    #expect(probes.observations.values.isEmpty)
    #expect(store.state.page == .book, "the page is not built from the event")
  }

  /// A dropped event is gone. It is not kept for the page, so the page does not replay it.
  @Test func aDroppedEventIsNotReplayedWhenThePageComes() {
    let probes = NarratorProbes()
    let store = makeStore(page: .book, probes: probes)
    store.send(.narrator(.voiceSelected("v")))
    store.send(.narrator(.preview("p")))

    store.send(.show(.narrator(NarratorState())))
    store.runCurrent()

    #expect(store.state.page[case: \.narrator] == NarratorState())
    #expect(probes.previews.log == [])
    #expect(probes.reduced.values == [], "even `.show` does not reach the page: it is no page event")
  }

  /// The behavior that the onboarding code must know: the drop happens in the scope of the page,
  /// not in the parent. The reducer of the parent runs for every event, so it fills the draft
  /// from an event of a page that is not current. A parent that must ignore such an event checks
  /// `state.page` itself.
  @Test func theParentStillReducesAnEventThatThePageDropped() {
    let probes = NarratorProbes()
    let store = makeStore(page: .hello(HelloState()), probes: probes)

    store.send(.narrator(.voiceSelected("v")))

    #expect(probes.reduced.values == [], "the page dropped the event")
    #expect(store.state.draft.voice == "v", "the parent reduced it")
    #expect(store.state.page == .hello(HelloState()), "the current page is unchanged")
  }

  // MARK: The nested form

  @Test func theNestedScopeRoutesEventsAndStateBetweenTheParentAndTheCurrentPage() {
    let probes = NarratorProbes()
    let store = makeStore(page: .hello(HelloState()), probes: probes)

    // A page event: the page changes its state, and the parent reduces the same raw event.
    store.send(.hello(.nameEntered("Ann")))
    #expect(store.state.page == .hello(HelloState(name: "Ann")))
    #expect(store.state.draft.name == "Ann")

    // The parent changes the case. The new page starts with its own state.
    store.send(.show(.narrator(NarratorState())))
    store.send(.narrator(.voiceSelected("v")))
    #expect(store.state.page[case: \.narrator]?.voice == "v")
    #expect(store.state.draft.voice == "v")

    // An effect of the page makes an event. The page and the parent both reduce it.
    store.send(.narrator(.preview("p")))
    store.runCurrent()
    probes.previews.finish("a")
    store.runCurrent()
    #expect(store.state.page[case: \.narrator]?.previews == ["p"])
    #expect(store.state.draft.lastPreview == "p")

    // An observation of the page makes events for the page.
    probes.observation(0)?.yield(.observed("tick"))
    store.runCurrent()
    #expect(store.state.page[case: \.narrator]?.observed == ["tick"])
  }
}

// MARK: - Fixtures

private struct OnboardingState: Equatable, Sendable {
  var page: Page
  var draft = Draft()
}

private struct Draft: Equatable, Sendable {
  var name: String?
  var voice: String?
  var lastPreview: String?
}

@CasePathable
private enum Page: Equatable, Sendable {
  case hello(HelloState)
  case intent
  case narrator(NarratorState)
  case book
}

@CasePathable
private enum OnboardingEvent: Equatable, Sendable {
  case show(Page)
  case hello(HelloEvent)
  case narrator(NarratorEvent)
}

private struct HelloState: Equatable, Sendable {
  var name: String?
}

@CasePathable
private enum HelloEvent: Equatable, Sendable {
  case nameEntered(String)
}

private struct NarratorState: Equatable, Sendable {
  var voice: String?
  var query: String?
  var results: [String] = []
  var previews: [String] = []
  var observed: [String] = []
}

@CasePathable
private enum NarratorEvent: Equatable, Sendable {
  case voiceSelected(String)
  case queried(String)
  case preview(String)
  case previewed(String)
  case observed(String)
}

/// What the narrator page does, as the test sees it. Each probe names its runs "a", "b" in the
/// order of the calls.
private final class NarratorProbes: Sendable {
  let queries = EffectProbe()
  let previews = EffectProbe()
  let reduced = LockedArray<String>()
  /// One sequence for each start of the observation.
  let observations = LockedArray<ControlledAsyncSequence<NarratorEvent>>()

  /// The sequence of the start `index`, or `nil` when the observation did not start so often.
  func observation(_ index: Int) -> ControlledAsyncSequence<NarratorEvent>? {
    observations.values.indices.contains(index) ? observations.values[index] : nil
  }
}

private struct Onboarding: StateMachine {
  let probes: NarratorProbes

  @StateMachineBuilder<OnboardingState, OnboardingEvent>
  var body: some StateMachine<OnboardingState, OnboardingEvent> {
    Reducer<OnboardingState, OnboardingEvent> { state, event in
      switch event {
      case let .show(page): state.page = page
      case let .hello(.nameEntered(name)): state.draft.name = name
      case let .narrator(.voiceSelected(voice)): state.draft.voice = voice
      case let .narrator(.previewed(preview)): state.draft.lastPreview = preview
      case .narrator: break
      }
    }
    Scope(state: \.page, event: \.self) {
      Pages(probes: probes)
    }
  }
}

private struct Pages: StateMachine {
  let probes: NarratorProbes

  @StateMachineBuilder<Page, OnboardingEvent>
  var body: some StateMachine<Page, OnboardingEvent> {
    Scope(state: \.hello, event: \.hello) {
      HelloPage()
    }
    Scope(state: \.narrator, event: \.narrator) {
      NarratorPage(probes: probes)
    }
  }
}

private struct HelloPage: StateMachine {
  @StateMachineBuilder<HelloState, HelloEvent>
  var body: some StateMachine<HelloState, HelloEvent> {
    Reducer<HelloState, HelloEvent> { state, event in
      switch event {
      case let .nameEntered(name): state.name = name
      }
    }
  }
}

private struct NarratorPage: StateMachine {
  let probes: NarratorProbes

  @StateMachineBuilder<NarratorState, NarratorEvent>
  var body: some StateMachine<NarratorState, NarratorEvent> {
    Reducer<NarratorState, NarratorEvent> { [reduced = probes.reduced] state, event in
      reduced.append("\(event)")
      switch event {
      case let .voiceSelected(voice): state.voice = voice
      case let .queried(result): state.results.append(result)
      case let .previewed(preview): state.previews.append(preview)
      case let .observed(tick): state.observed.append(tick)
      case .preview: break
      }
    }
    OnChange<NarratorState, NarratorEvent, String>(of: \.query) { [queries = probes.queries] query async in
      _ = await queries.runNext()
      return .queried(query)
    }
    OnEvent<NarratorState, NarratorEvent, String>(\.preview) { [previews = probes.previews] preview async in
      _ = await previews.runNext()
      return .previewed(preview)
    }
    OnStoreStart<NarratorState, NarratorEvent, ControlledAsyncSequence<NarratorEvent>.Sequence> { [observations = probes.observations] in
      let source = ControlledAsyncSequence<NarratorEvent>()
      observations.append(source)
      return source.sequence
    }
  }
}

private func makeStore(
  page: Page,
  probes: NarratorProbes
) -> TestStore<OnboardingState, OnboardingEvent> {
  TestStore(initial: OnboardingState(page: page), machine: Onboarding(probes: probes))
}
