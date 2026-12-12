import CasePaths
import CombineFeedback

// MARK: - Fixtures

/// The reducer of the lane tests: it stores the request and appends each response.
let laneReducer = Reducer<LaneState, LaneEvent> { state, event in
  switch event {
  case let .setRequest(request):
    state.request = request
  case let .response(value):
    state.values.append(value)
  case .ping:
    break
  }
}

struct LaneState: Equatable, Sendable {
  var request: String?
  var values: [String] = []
}

@CasePathable
enum LaneEvent: Equatable, Sendable {
  case setRequest(String?)
  case response(String)
  case ping
}

/// A sequence that runs one probe effect when it is iterated, then ends.
/// Creating the sequence has no side effect.
struct ProbeSequence: AsyncSequence, Sendable {
  typealias Element = LaneEvent
  typealias Failure = Never

  let probe: EffectProbe
  let name: String

  func makeAsyncIterator() -> Iterator {
    Iterator(probe: probe, name: name)
  }

  struct Iterator: AsyncIteratorProtocol {
    let probe: EffectProbe
    let name: String
    private var isDone = false

    init(probe: EffectProbe, name: String) {
      self.probe = probe
      self.name = name
    }

    mutating func next() async -> LaneEvent? {
      guard !isDone else { return nil }
      isDone = true
      await probe.run(name)
      return .response(name)
    }
  }
}
