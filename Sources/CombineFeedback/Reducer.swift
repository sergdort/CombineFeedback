import CasePaths

public struct Reducer<State: Sendable, Event: Sendable>: Sendable {
  public let reduce: @Sendable (inout State, Event) -> Void

  public init(reduce: @escaping @Sendable (inout State, Event) -> Void) {
    self.reduce = reduce
  }

  public func callAsFunction(_ state: inout State, _ event: Event) {
    self.reduce(&state, event)
  }

  public static func combine(_ reducers: Reducer...) -> Reducer {
    combine(reducers)
  }

  public static func combine(_ reducers: [Reducer]) -> Reducer {
    return .init { state, event in
      for reducer in reducers {
        reducer(&state, event)
      }
    }
  }

  public func logging(
    printer: @escaping @Sendable (String) -> Void = { print($0) }
  ) -> Reducer {
    return .init { state, event in
      self(&state, event)
      printer("Action: \(event)")
      printer("Value:")
      var dumpedNewValue = ""
      dump(state, to: &dumpedNewValue)
      printer(dumpedNewValue)
      printer("---")
    }
  }
}

extension Reducer {
  /// Runs the reducer on a part of a parent state, for the events of one parent case.
  func scoped<ParentState: Sendable, ParentEvent: Sendable>(
    state: WritableKeyPath<ParentState, State> & Sendable,
    event: AnyCasePath<ParentEvent, Event>
  ) -> Reducer<ParentState, ParentEvent> {
    Reducer<ParentState, ParentEvent> { parentState, parentEvent in
      guard let childEvent = event.extract(from: parentEvent) else { return }
      self(&parentState[keyPath: state], childEvent)
    }
  }

  /// Runs the reducer while the parent state is in one case.
  func scoped<ParentState: Sendable, ParentEvent: Sendable>(
    state: AnyCasePath<ParentState, State>,
    event: AnyCasePath<ParentEvent, Event>
  ) -> Reducer<ParentState, ParentEvent> {
    Reducer<ParentState, ParentEvent> { parentState, parentEvent in
      guard let childEvent = event.extract(from: parentEvent) else { return }
      guard var childState = state.extract(from: parentState) else { return }
      self(&childState, childEvent)
      parentState = state.embed(childState)
    }
  }

  /// Runs the reducer while an optional part of the parent state exists.
  func scoped<ParentState: Sendable, ParentEvent: Sendable>(
    optionalState state: WritableKeyPath<ParentState, State?> & Sendable,
    event: AnyCasePath<ParentEvent, Event>
  ) -> Reducer<ParentState, ParentEvent> {
    Reducer<ParentState, ParentEvent> { parentState, parentEvent in
      guard let childEvent = event.extract(from: parentEvent) else { return }
      guard var childState = parentState[keyPath: state] else { return }
      self(&childState, childEvent)
      parentState[keyPath: state] = childState
    }
  }
}

extension Reducer: StateMachine {
  public typealias Body = Never

  public func _resolve() -> ResolvedMachine<State, Event> {
    ResolvedMachine(reducer: self, feedbacks: [])
  }
}
