import CasePaths
@testable import CombineFeedback
import CombineFeedbackTest
import Synchronization
import Testing

/// Runs random scenarios against a real store and against a small model of each lane policy,
/// and compares the two after every operation: which effects started, which were cancelled,
/// and which of their events reached the reducer.
///
/// Each seed fixes the scenario and the order in which the executor runs the ready tasks. A
/// failure prints the seed and the operations, so `failure(of:seed:)` repeats it.
@Suite struct LaneModelTests {
  @Test func aLatestLaneBehavesLikeItsModel() {
    check(.latest)
  }

  @Test func aMergedLaneBehavesLikeItsModel() {
    check(.merged)
  }

  @Test func aConflatedLaneBehavesLikeItsModel() {
    check(.conflated)
  }

  private func check(_ policy: LanePolicy, seeds: Range<UInt64> = 0 ..< 3000) {
    for seed in seeds {
      if let failure = failure(of: policy, seed: seed) {
        Issue.record("seed \(seed), \(policy) lane: \(failure)")
        return
      }
    }
  }
}

/// The three lane policies that the model covers.
private enum LanePolicy {
  case latest
  case merged
  case conflated
}

/// Returns what differs between the store and the model in the scenario of `seed`.
private func failure(of policy: LanePolicy, seed: UInt64) -> String? {
  weak var executor: TestEffectExecutor?
  let failure: String? = {
    let scenario = Scenario(policy: policy, seed: seed)
    executor = scenario.executor
    return scenario.run()
  }()
  if let failure { return failure }
  return executor == nil ? nil : "the executor is alive after the store was released and every effect ended"
}

// MARK: - The machine

private struct Item: Equatable, Sendable {
  /// Also the name of the run that the item starts.
  let id: Int
  /// The effect of the item ends when its task is cancelled. Otherwise it ignores the cancel.
  let stopsOnCancel: Bool
}

private struct ModelState: Sendable {
  var request: Item?
  var child: ChildState?
}

private struct ChildState: Sendable {
  var request: Item?
}

@CasePathable
private enum ModelEvent: Sendable {
  case set(Item?)
  case output(run: Int, value: Int)
  case open(Item?)
  case close
  case child(ChildEvent)
  case ping
}

@CasePathable
private enum ChildEvent: Sendable {
  case set(Item?)
  case output(run: Int, value: Int)
}

/// Puts one lane in a machine. The public feedbacks give each policy another effect form; the
/// model needs the same form for all three.
private struct LaneMachine<State: Sendable, Event: Sendable>: StateMachine {
  typealias Body = Never

  let feedback: Feedback<State, Event>

  func _resolve() -> ResolvedMachine<State, Event> {
    ResolvedMachine(reducer: Reducer { _, _ in }, feedbacks: [feedback])
  }
}

/// A root lane and the same lane in a child that opens and closes.
private func machine(_ policy: LanePolicy, world: World) -> Machine<ModelState, ModelEvent> {
  Machine {
    Reducer<ModelState, ModelEvent> { state, event in
      switch event {
      case let .set(item): state.request = item
      case let .output(run, value): world.didReduce(value, of: run)
      case let .open(item): if state.child == nil { state.child = ChildState(request: item) }
      case .close: state.child = nil
      // Recorded here, not in the child: the record must show an output that passes the loop
      // after the child is gone.
      case let .child(.output(run, value)): world.didReduce(value, of: run)
      case .child, .ping: break
      }
    }
    LaneMachine<ModelState, ModelEvent>(
      feedback: lane(policy, request: { $0.request }) { item, emit in
        await world.run(item) { emit(.output(run: item.id, value: $0)) }
      }
    )
    IfLet(state: \.child, event: \.child) {
      Reducer<ChildState, ChildEvent> { state, event in
        switch event {
        case let .set(item): state.request = item
        case .output: break
        }
      }
      LaneMachine<ChildState, ChildEvent>(
        feedback: lane(policy, request: { $0.request }) { item, emit in
          await world.run(item) { emit(.output(run: item.id, value: $0)) }
        }
      )
    }
  }
}

/// A lane of `policy` that follows `request`. The merged lane takes no changes, so it takes each
/// new non-nil request as an input: the same inputs that the old lane took from `changes(ofOptional:)`.
private func lane<State: Sendable, Event: Sendable>(
  _ policy: LanePolicy,
  request: @escaping @Sendable (State) -> Item?,
  effect: @escaping @Sendable (Item, @Sendable (Event) -> Void) async -> Void
) -> Feedback<State, Event> {
  let changes = Feedback<State, Event>.changes(ofOptional: request)
  switch policy {
  case .latest:
    return .latest(changes: changes, effect: effect)
  case .conflated:
    return .conflated(changes: changes, effect: effect)
  case .merged:
    return .merged(
      events: {
        let next = changes()
        return { state, event in next(state, event)?.optional }
      },
      effect: effect
    )
  }
}

// MARK: - The effects

/// The effects of a scenario. An effect does what the scenario posts to it: it emits a value,
/// or it ends. The world records what really happened.
private final class World: Sendable {
  enum Command: Equatable {
    case emit(Int)
    case finish
  }

  struct Record: Equatable {
    var started: Set<Int> = []
    var cancelled: Set<Int> = []
    var reduced: [Int: [Int]] = [:]
  }

  private struct Mailbox {
    var commands: [Command] = []
    var waiter: CheckedContinuation<Command, Never>?
  }

  private struct State {
    var record = Record()
    var mailboxes: [Int: Mailbox] = [:]
  }

  private let state = Mutex(State())

  var record: Record {
    state.withLock { $0.record }
  }

  func didReduce(_ value: Int, of run: Int) {
    state.withLock { $0.record.reduced[run, default: []].append(value) }
  }

  func post(_ command: Command, to run: Int) {
    let waiter: CheckedContinuation<Command, Never>? = state.withLock { state in
      if let waiter = state.mailboxes[run, default: Mailbox()].waiter.take() { return waiter }
      state.mailboxes[run, default: Mailbox()].commands.append(command)
      return nil
    }
    waiter?.resume(returning: command)
  }

  /// The body of every effect. The wait for a command ignores the cancellation, so the
  /// scenario decides when a cancelled effect emits and when it ends.
  func run(_ item: Item, emit: (Int) -> Void) async {
    state.withLock { _ = $0.record.started.insert(item.id) }
    await withTaskCancellationHandler {
      while case let .emit(value) = await nextCommand(for: item.id) { emit(value) }
    } onCancel: {
      state.withLock { _ = $0.record.cancelled.insert(item.id) }
      if item.stopsOnCancel { post(.finish, to: item.id) }
    }
  }

  private func nextCommand(for run: Int) async -> Command {
    await withCheckedContinuation { continuation in
      let command: Command? = state.withLock { state in
        if state.mailboxes[run, default: Mailbox()].commands.isEmpty {
          state.mailboxes[run, default: Mailbox()].waiter = continuation
          return nil
        }
        return state.mailboxes[run, default: Mailbox()].commands.removeFirst()
      }
      if let command { continuation.resume(returning: command) }
    }
  }
}

// MARK: - The model

/// What a lane of each policy must do, written without tasks, tokens, or locks.
///
/// The model keeps the queue of the loop itself, so it also follows a drain that queues
/// events while it runs.
private struct Model {
  struct Run {
    let lane: Int
    let stopsOnCancel: Bool
    var isStarted = false
    var isEnded = false
    /// The lane cancelled the run. Its later events are stale.
    var isCancelled = false
    var commands: [World.Command] = []
  }

  struct Lane {
    /// The runs that a cancel of the lane reaches. A conflated lane has at most one.
    var runs: [Int] = []
    var waiting: Item?
    var isClosed = false
  }

  enum Queued {
    case event(ModelEvent)
    case output(run: Int, value: Int)
    /// A conflated run ended. The lane queues this behind the outputs of the run, so it reads
    /// the waiting item after the loop reduced them.
    case finished(run: Int)
  }

  let policy: LanePolicy
  var expected = World.Record()
  var runs: [Int: Run] = [:]
  /// The root lane, then one lane for each time the child opened.
  var lanes = [Lane()]
  var child: Int?
  var queue: [Queued] = []
  var isAlive = true

  /// The runs that wait for a command.
  var idleRuns: [Int] {
    runs.filter { $0.value.isStarted && !$0.value.isEnded && !$0.value.commands.contains(.finish) }.keys.sorted()
  }

  /// Runs every ready task: a new run starts its effect, and a run with commands obeys them.
  mutating func runExecutor() {
    var ready = runs.keys.sorted()
    while !ready.isEmpty {
      let id = ready.removeFirst()
      guard var run = runs[id], !run.isEnded else { continue }
      if !run.isStarted {
        // A run that is cancelled before its task runs never calls its effect.
        if run.isCancelled {
          run.isEnded = true
        } else {
          run.isStarted = true
          expected.started.insert(id)
        }
      }
      for command in run.commands where !run.isEnded {
        switch command {
        case let .emit(value): queue.append(.output(run: id, value: value))
        case .finish: run.isEnded = true
        }
      }
      run.commands = []
      runs[id] = run
      if run.isEnded, policy == .conflated { queue.append(.finished(run: id)) }
    }
  }

  /// Runs the ready tasks and handles the queue until nothing is ready, like `runCurrent()` on
  /// a store that no other thread drains: a run that a finished run starts runs in the same call.
  mutating func runCurrent() {
    repeat {
      runExecutor()
      drain()
    } while runs.values.contains { !$0.isEnded && (!$0.isStarted || !$0.commands.isEmpty) }
  }

  /// Handles the queue in order, like the drain.
  mutating func drain() {
    while !queue.isEmpty {
      switch queue.removeFirst() {
      case let .event(event):
        reduce(event)
      case let .output(id, value):
        guard isAlive, let run = runs[id], !run.isCancelled, !lanes[run.lane].isClosed else { continue }
        expected.reduced[id, default: []].append(value)
      case let .finished(id):
        // A lane that was cancelled, or that runs another run now, ignores a run that ended.
        guard let run = runs[id], !lanes[run.lane].isClosed, lanes[run.lane].runs == [id] else { continue }
        lanes[run.lane].runs = []
        if let item = lanes[run.lane].waiting.take() { start(item, in: run.lane) }
      }
    }
  }

  mutating func release() {
    isAlive = false
    for lane in lanes.indices where !lanes[lane].isClosed { close(lane) }
  }

  private mutating func reduce(_ event: ModelEvent) {
    switch event {
    case let .set(item):
      receive(item, in: 0)
    case let .open(item):
      guard child == nil else { return }
      lanes.append(Lane())
      child = lanes.count - 1
      receive(item, in: lanes.count - 1)
    case .close:
      guard let lane = child else { return }
      close(lane)
      child = nil
    case let .child(.set(item)):
      guard let lane = child else { return }
      receive(item, in: lane)
    case .child(.output), .output, .ping:
      break
    }
  }

  private mutating func receive(_ item: Item?, in lane: Int) {
    switch policy {
    case .latest:
      cancelRuns(of: lane)
      if let item { start(item, in: lane) }
    case .merged:
      if let item { start(item, in: lane) }
    case .conflated:
      if lanes[lane].runs.isEmpty {
        if let item { start(item, in: lane) }
      } else {
        lanes[lane].waiting = item
      }
    }
  }

  private mutating func start(_ item: Item, in lane: Int) {
    runs[item.id] = Run(lane: lane, stopsOnCancel: item.stopsOnCancel)
    lanes[lane].runs.append(item.id)
  }

  private mutating func close(_ lane: Int) {
    lanes[lane].isClosed = true
    cancelRuns(of: lane)
  }

  private mutating func cancelRuns(of lane: Int) {
    for id in lanes[lane].runs {
      guard var run = runs[id] else { continue }
      run.isCancelled = true
      if run.isStarted, !run.isEnded {
        expected.cancelled.insert(id)
        if run.stopsOnCancel { run.commands.append(.finish) }
      }
      runs[id] = run
    }
    lanes[lane].runs = []
  }
}

// MARK: - The scenario

private enum Step: Sendable {
  case send(ModelEvent)
  case runExecutor
}

private enum Operation {
  case send(ModelEvent)
  /// Does the steps inside the drain of one event. The events of the steps wait in the queue
  /// until the steps are done, behind the events that the effects send in `runExecutor`.
  case inDrain([Step])
  case post(World.Command, run: Int)
  case runCurrent
  case release
}

private final class Scenario {
  let executor: TestEffectExecutor
  private let world = World()
  private let steps = Protected<[Step]>([])
  private var store: Store<ModelState, ModelEvent>?
  private var observation: StoreObservation?
  private var model: Model
  private var random: SplitMix64
  private var nextID = 0
  private var history: [Operation] = []

  init(policy: LanePolicy, seed: UInt64) {
    // Every fourth seed keeps the order of production code that runs on one thread.
    executor = TestEffectExecutor(order: seed % 4 == 0 ? .fifo : .seeded(seed))
    model = Model(policy: policy)
    random = SplitMix64(state: seed)
    let store = Store(initial: ModelState(), machine: machine(policy, world: world), effects: executor)
    self.store = store
    // An observer runs inside the drain, after the reduction and before the lanes get the state.
    observation = store.observe { [weak store, executor, steps] _ in
      let steps = steps.withLock { steps in
        defer { steps = [] }
        return steps
      }
      for step in steps {
        switch step {
        case let .send(event): store?.send(event: event)
        case .runExecutor: executor.runCurrent()
        }
      }
    }
  }

  /// Returns the first difference between the store and the model.
  func run() -> String? {
    for _ in 0 ..< 40 {
      if let failure = perform(nextOperation()) { return failure }
    }
    // The end: release the store and end every effect, so nothing keeps the executor.
    if model.isAlive, let failure = perform(.release) { return failure }
    for run in model.idleRuns {
      if let failure = perform(.post(.finish, run: run)) { return failure }
    }
    return perform(.runCurrent)
  }

  private func perform(_ operation: Operation) -> String? {
    history.append(operation)
    switch operation {
    case let .send(event):
      model.queue.append(.event(event))
      store?.send(event: event)
    case let .inDrain(steps):
      for step in steps {
        switch step {
        case let .send(event): model.queue.append(.event(event))
        case .runExecutor: model.runExecutor()
        }
      }
      self.steps.withLock { $0 = steps }
      store?.send(event: .ping)
    case let .post(command, run):
      model.runs[run]?.commands.append(command)
      world.post(command, to: run)
    case .runCurrent:
      model.runCurrent()
      executor.runCurrent()
    case .release:
      model.release()
      observation = nil
      store = nil
    }
    model.drain()

    let actual = world.record
    guard actual != model.expected else { return nil }
    return """
    after operation \(history.count) the store and the model differ.
    started:   \(actual.started.sorted()), model \(model.expected.started.sorted())
    cancelled: \(actual.cancelled.sorted()), model \(model.expected.cancelled.sorted())
    reduced:   \(actual.reduced.sorted { $0.key < $1.key }), model \(model.expected.reduced.sorted { $0.key < $1.key })
    operations:
    \(history.map { "  \($0)" }.joined(separator: "\n"))
    """
  }

  private func nextOperation() -> Operation {
    let idle = model.idleRuns
    guard model.isAlive else {
      return idle.isEmpty || chance(1, in: 3) ? .runCurrent : .post(command(), run: pick(idle))
    }
    switch random.next(below: 20) {
    case 0 ..< 4: return .send(.set(item()))
    case 4 ..< 8: return .send(childEvent(isOpen: model.child != nil))
    case 8 ..< 12: return idle.isEmpty ? .runCurrent : .post(command(), run: pick(idle))
    case 12 ..< 16: return .runCurrent
    case 16 ..< 19: return .inDrain((0 ... random.next(below: 4)).map { _ in step() })
    default: return chance(1, in: 4) ? .release : .runCurrent
    }
  }

  private func step() -> Step {
    switch random.next(below: 5) {
    case 0, 1: .runExecutor
    case 2: .send(.set(item()))
    // The step cannot know if the child is open when its event is reduced. Both events of
    // each kind are valid: the reducer ignores an event that does not apply.
    default: .send(childEvent(isOpen: chance(1, in: 2)))
    }
  }

  private func childEvent(isOpen: Bool) -> ModelEvent {
    guard isOpen else { return .open(item()) }
    return chance(1, in: 4) ? .close : .child(.set(item()))
  }

  /// A new item, or `nil` one time in five.
  private func item() -> Item? {
    guard !chance(1, in: 5) else { return nil }
    nextID += 1
    return Item(id: nextID, stopsOnCancel: chance(1, in: 2))
  }

  private func command() -> World.Command {
    nextID += 1
    return chance(2, in: 3) ? .emit(nextID) : .finish
  }

  private func chance(_ count: Int, in total: Int) -> Bool {
    random.next(below: total) < count
  }

  private func pick(_ runs: [Int]) -> Int {
    runs[random.next(below: runs.count)]
  }
}

// MARK: - Failure messages

extension Item: CustomStringConvertible {
  var description: String {
    stopsOnCancel ? "\(id)" : "\(id) ignoring cancel"
  }
}

extension ModelEvent: CustomStringConvertible {
  var description: String {
    switch self {
    case let .set(item): "set(\(item.map(String.init(describing:)) ?? "nil"))"
    case let .output(run, value): "output(\(value) of run \(run))"
    case let .open(item): "open(\(item.map(String.init(describing:)) ?? "nil"))"
    case .close: "close"
    case let .child(.set(item)): "child.set(\(item.map(String.init(describing:)) ?? "nil"))"
    case let .child(.output(run, value)): "child.output(\(value) of run \(run))"
    case .ping: "ping"
    }
  }
}

extension Step: CustomStringConvertible {
  var description: String {
    switch self {
    case let .send(event): "send \(event)"
    case .runExecutor: "runExecutor"
    }
  }
}

extension Operation: CustomStringConvertible {
  var description: String {
    switch self {
    case let .send(event): "send \(event)"
    case let .inDrain(steps): "inDrain \(steps)"
    case let .post(.emit(value), run): "run \(run) emits \(value)"
    case let .post(.finish, run): "run \(run) ends"
    case .runCurrent: "runCurrent"
    case .release: "release the store"
    }
  }
}

/// The generator of the scenarios. Its algorithm is fixed, so a seed gives the same scenario
/// in every Swift version.
private struct SplitMix64 {
  var state: UInt64

  mutating func next(below count: Int) -> Int {
    state &+= 0x9E37_79B9_7F4A_7C15
    var value = state
    value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
    value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
    return Int((value ^ (value >> 31)) % UInt64(count))
  }
}
