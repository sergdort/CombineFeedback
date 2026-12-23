import Synchronization

/// One run of ``checkEffectOrders(_:limit:_:)``: the choices that it must replay, the choices
/// that it took, and the trace of its steps.
///
/// An executor of a search asks it which job to run. A test store tells it what the loop does.
/// It is `Sendable` because a job can become ready on any thread.
final class EffectOrderRecorder: Sendable {
  /// The number of jobs that one run can run. A machine that reaches it does not go idle.
  static let stepLimit = 10_000

  /// The options of one choice point. A replay must offer the same ones.
  struct Choice: Equatable {
    enum Kind {
      /// Send now, or run one of the ready jobs first.
      case send
      /// Run one of the ready jobs.
      case run
    }

    var kind: Kind
    /// The ready jobs, in the order they became ready.
    var jobs: [Int]

    /// The number of options. Option 0 is the default.
    var count: Int {
      kind == .send ? jobs.count + 1 : jobs.count
    }
  }

  /// When a job became ready.
  struct Origin: Sendable {
    /// The number of steps before this moment.
    var step: Int
    /// `true` when step number `step` made the job ready, `false` when the test did it after
    /// that step.
    var isInStep: Bool
  }

  /// Why a step is not the default one.
  enum Reordering: Sendable {
    case overtook(job: Int)
    case ranBeforeSend(any Sendable)
  }

  private struct Step: Sendable {
    enum Action: Sendable {
      case send(any Sendable, store: Int)
      case job(Int, Origin)
      /// Events that the loop reduced outside a send and a job.
      case other
      case failedCheck(String)
    }

    var action: Action
    var reordering: Reordering?
    var events: [any Sendable] = []
  }

  /// What a run did.
  struct Summary {
    var taken: [Int]
    var choices: [Choice]
    var failedCheck: String?
    var isStuck: Bool
    var hasMismatch: Bool
  }

  private struct State {
    var taken: [Int] = []
    var choices: [Choice] = []
    var hasMismatch = false
    var steps: [Step] = []
    var openStep: Int?
    var jobsRun = 0
    var isStuck = false
    var isCleaningUp = false
    var failedCheck: String?
    var storeCount = 0

    mutating func append(_ step: Step) {
      steps.append(step)
    }
  }

  private let script: [Int]
  private let expected: [Choice]
  private let state = Mutex(State())

  /// The run takes the options of `script`, then the default ones. `expected` holds the choice
  /// points that `script` was made for.
  init(script: [Int], expected: [Choice]) {
    self.script = script
    self.expected = expected
  }

  // MARK: - Choices

  /// The option to take at a choice point. A point with one option is not a choice point.
  func choose(_ choice: Choice) -> Int {
    state.withLock { state in
      let position = state.taken.count
      if position < expected.count, expected[position] != choice { state.hasMismatch = true }
      let scripted = position < script.count ? script[position] : 0
      let option = min(scripted, choice.count - 1)
      state.taken.append(option)
      state.choices.append(choice)
      return option
    }
  }

  /// Counts one job. Returns `false` when the run reached the step limit, and from then on.
  func takeStep() -> Bool {
    state.withLock { state in
      if state.jobsRun == Self.stepLimit { state.isStuck = true }
      if state.isStuck { return false }
      state.jobsRun += 1
      return true
    }
  }

  var isStuck: Bool {
    state.withLock { $0.isStuck }
  }

  // MARK: - The trace

  func addStore() -> Int {
    state.withLock { state in
      state.storeCount += 1
      return state.storeCount
    }
  }

  func origin() -> Origin {
    state.withLock { state in
      if let open = state.openStep { return Origin(step: open + 1, isInStep: true) }
      return Origin(step: state.steps.count, isInStep: false)
    }
  }

  /// Returns `false` when a step is open already: a send from inside a job is a part of that job.
  func beginSend(_ event: any Sendable, store: Int) -> Bool {
    state.withLock { state in
      guard state.openStep == nil else { return false }
      state.append(Step(action: .send(event, store: store)))
      state.openStep = state.steps.count - 1
      return true
    }
  }

  var isInStep: Bool {
    state.withLock { $0.openStep != nil }
  }

  func beginJob(_ id: Int, origin: Origin, reordering: Reordering?) {
    state.withLock { state in
      state.append(Step(action: .job(id, origin), reordering: reordering))
      state.openStep = state.steps.count - 1
    }
  }

  func endStep() {
    state.withLock { $0.openStep = nil }
  }

  func didReduce(_ event: any Sendable) {
    state.withLock { state in
      guard !state.isCleaningUp else { return }
      if let open = state.openStep {
        state.steps[open].events.append(event)
      } else if case .other = state.steps.last?.action {
        state.steps[state.steps.count - 1].events.append(event)
      } else {
        state.append(Step(action: .other, events: [event]))
      }
    }
  }

  /// The cleanup of a run is not a part of its trace.
  func beginCleanup() {
    state.withLock { $0.isCleaningUp = true }
  }

  func endCleanup() {
    state.withLock { $0.isCleaningUp = false }
  }

  func failCheck(_ message: String) {
    state.withLock { state in
      if state.failedCheck == nil { state.failedCheck = message }
      state.append(Step(action: .failedCheck(message)))
    }
  }

  // MARK: - The result

  var summary: Summary {
    state.withLock { state in
      Summary(
        taken: state.taken,
        choices: state.choices,
        failedCheck: state.failedCheck,
        isStuck: state.isStuck,
        hasMismatch: state.hasMismatch || state.taken.count < script.count
      )
    }
  }

  /// The steps as text. A long trace keeps its start and its end.
  var trace: String {
    let (steps, storeCount) = state.withLock { ($0.steps, $0.storeCount) }
    var lines = steps.enumerated().map { index, step in
      "  \(index + 1). \(describe(step, storeCount: storeCount))"
    }
    let kept = 40
    if lines.count > 2 * kept {
      lines.replaceSubrange(kept..<lines.count - kept, with: ["  ... \(lines.count - 2 * kept) more steps ..."])
    }
    return lines.isEmpty ? "  (none)" : lines.joined(separator: "\n")
  }

  private func describe(_ step: Step, storeCount: Int) -> String {
    var line: String
    var events = step.events[...]
    switch step.action {
    case let .send(event, store):
      line = "send \(text(event))"
      if storeCount > 1 { line += " to store \(store)" }
      // The first event that the loop reduces in a send is the sent one.
      events = events.dropFirst()
    case let .job(id, origin):
      line = "run effect job #\(id), ready \(origin.isInStep ? "in" : "after") step \(origin.step)"
    case .other:
      line = "the loop reduced events outside a send and an effect job"
    case let .failedCheck(message):
      line = "check failed: \(message)"
    }
    if !events.isEmpty {
      line += " -> events: \(events.map(text).joined(separator: ", "))"
    }
    switch step.reordering {
    case let .overtook(job):
      line += "  [reordered: job #\(job) was ready first]"
    case let .ranBeforeSend(event):
      line += "  [reordered: runs before the send of \(text(event))]"
    case nil:
      break
    }
    return line
  }

  private func text(_ event: any Sendable) -> String {
    let text = String(describing: event)
    return text.count > 200 ? "\(text.prefix(200))..." : text
  }
}
