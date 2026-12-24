import CasePaths
import CombineFeedback
import CombineFeedbackMacros
import CombineFeedbackTest
import Synchronization
import Testing

struct MissingBook: Error, Equatable { var id: Int }

/// Each shape that the macro accepts. The file compiles only when each wrapper does.
@Suspending
protocol Shelf: Sendable {
  typealias ID = Int

  func add(_ title: String) async
  func title(of id: ID) async throws(MissingBook) -> String
  func remove(id: ID) async throws
  func exchange(_ value: inout String, for other: String) async
  func find(in: String, where matches: @Sendable (String) -> Bool) async -> [String]
  func count(_: Int, plus _: Int) async -> Int
  func decode<Value: Sendable & Decodable>() async throws -> Value?
  func map<Value: Sendable>(_ transform: (Int) async throws -> Value) async rethrows -> Value
  func visit(_ body: () throws -> Void) rethrows
  @discardableResult func `repeat`(_ times: Int) -> Int
  func check(_ id: ID) throws(MissingBook) -> Bool
  nonisolated func name() -> String
  var total: Int { get }
  var `default`: String { get set }
  #if DEBUG
    func reset() async
  #endif
}

@Suspending
public protocol Door: AnyObject, Sendable {
  var isOpen: Bool { get set }
  func open() async
}

@Suspending
protocol Window: Swift.AnyObject & Sendable {
  func open() async
}

@Suspending
protocol Counter {
  var count: Int { get set }
  mutating func increment() async
}

@MainActor
@Suspending
protocol Screen: Sendable {
  nonisolated var id: String { get }
  func show() async
}

// MARK: - A wrapper in use

@Suspending
protocol Ledger: Sendable {
  func balance() async -> Int
  func setBalance(_ value: Int) async
  func close() async throws(MissingBook)
}

/// Answers at once, like a mock: nothing else can run during a call.
private final class LedgerFake: Ledger {
  private let value = Mutex(0)

  var stored: Int { value.withLock { $0 } }

  func balance() async -> Int { value.withLock { $0 } }
  func setBalance(_ new: Int) async { value.withLock { $0 = new } }
  func close() async throws(MissingBook) { throw MissingBook(id: 7) }
}

@CasePathable
private enum Deposit: Sendable {
  case add
  case added
}

/// Each deposit reads the balance and writes it back. Two deposits at once can lose one.
private func depositMachine(_ ledger: any Ledger) -> Machine<Int, Deposit> {
  Machine {
    Reducer<Int, Deposit> { count, event in
      if case .add = event { count += 1 }
    }
    OnEventMerged<Int, Deposit, Void>(\.add) { () async -> Deposit in
      await ledger.setBalance(await ledger.balance() + 1)
      return .added
    }
  }
}

@Suite struct SuspendingWrapperTests {
  private func depositTwice(wrapped: Bool) throws {
    try checkEffectOrders(.every) { run in
      let fake = LedgerFake()
      let ledger: any Ledger = wrapped ? SuspendingLedger(fake) : fake
      let store = TestStore(initial: 0, machine: depositMachine(ledger), effects: run.effects)
      store.send(.add)
      store.send(.add)
      store.runCurrent()
      try run.check(fake.stored == 2, "a deposit is lost")
    }
  }

  @Test func theWrapperShowsTheRaceThatAnInstantFakeHides() {
    // The two effects do not suspend, so each one runs as a whole: no order loses a deposit.
    #expect(throws: Never.self) { try depositTwice(wrapped: false) }

    let failure = #expect(throws: EffectOrderFailure.self) { try depositTwice(wrapped: true) }
    #expect(failure?.description.contains("a deposit is lost") == true, "\(failure as Any)")
  }

  /// The number of jobs that a task needs for one call.
  private func jobs(of call: @escaping @Sendable () async -> Void) async -> Int {
    let executor = TestEffectExecutor()
    let task = Task(executorPreference: executor) { await call() }
    let jobs = executor.runCurrent()
    await task.value
    return jobs
  }

  @Test func aCallThatThrowsYieldsAsOftenAsACallThatReturns() async {
    let ledger = SuspendingLedger(LedgerFake())
    let plain = await jobs { _ = await LedgerFake().balance() }
    let returning = await jobs { _ = await ledger.balance() }
    let throwing = await jobs { _ = try? await ledger.close() }

    #expect(returning > plain, "plain: \(plain), wrapped: \(returning)")
    // Without the yield after a throw, this count is smaller.
    #expect(throwing == returning, "returning: \(returning), throwing: \(throwing)")
  }
}
