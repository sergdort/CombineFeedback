import Foundation
import SwiftUI

/// The state of a store, for a SwiftUI view. The view updates when the state changes.
///
/// ```swift
/// struct CounterView: View {
///   @StoreBinding<Counter.State, Counter.Event> private var state: Counter.State
///
///   init(store: Store<Counter.State, Counter.Event>) {
///     _state = StoreBinding(store)
///   }
/// }
/// ```
///
/// A send from the main thread updates the value before `send` returns. A state that another
/// thread reduces reaches the value on the main thread, a moment later.
@propertyWrapper
@MainActor
public struct StoreBinding<State: Sendable, Event: Sendable>: DynamicProperty {
  private let subscription: StoreBindingSubscription<State>
  private let store: Store<State, Event>

  public var wrappedValue: State {
    subscription.state
  }

  public var projectedValue: StoreBinding<State, Event> {
    self
  }

  public init(
    _ store: Store<State, Event>,
    removeDuplicates isDuplicate: @escaping @Sendable (State, State) -> Bool
  ) {
    self.store = store
    self.subscription = StoreBindingSubscription(store: store, removeDuplicates: isDuplicate)
  }

  public func send(_ event: Event) {
    store.send(event: event)
  }

  public func binding<Value>(
    for keyPath: KeyPath<State, Value>,
    event: @escaping (Value) -> Event
  ) -> Binding<Value> {
    Binding(
      get: {
        self.wrappedValue[keyPath: keyPath]
      },
      set: {
        self.send(event($0))
      }
    )
  }

  public func binding<Value>(
    for keyPath: KeyPath<State, Value>,
    event: Event
  ) -> Binding<Value> {
    Binding(
      get: {
        self.wrappedValue[keyPath: keyPath]
      },
      set: { _ in
        self.send(event)
      }
    )
  }

  public func action(for event: Event) -> () -> Void {
    {
      self.send(event)
    }
  }

  public func scoped<ScopedState: Sendable, ScopedEvent: Sendable>(
    to value: @Sendable @escaping (State) -> ScopedState,
    event: @Sendable @escaping (ScopedEvent) -> Event,
    removeDuplicates isDuplicate: @escaping @Sendable (ScopedState, ScopedState) -> Bool
  ) -> StoreBinding<ScopedState, ScopedEvent> {
    StoreBinding<ScopedState, ScopedEvent>(
      store.scope(getValue: value, event: event),
      removeDuplicates: isDuplicate
    )
  }
}

public extension StoreBinding where State: Equatable {
  init(_ store: Store<State, Event>) {
    self.init(store, removeDuplicates: { $0 == $1 })
  }
}

public extension StoreBinding {
  func scoped<ScopedState: Sendable, ScopedEvent: Sendable>(
    to value: @Sendable @escaping (State) -> ScopedState,
    event: @Sendable @escaping (ScopedEvent) -> Event
  ) -> StoreBinding<ScopedState, ScopedEvent> where ScopedState: Equatable {
    scoped(to: value, event: event, removeDuplicates: { $0 == $1 })
  }
}

/// Holds the state that SwiftUI reads, and keeps it equal to the store's state.
@Observable
@MainActor
private final class StoreBindingSubscription<State: Sendable> {
  private(set) var state: State
  @ObservationIgnored
  private var observation: StoreObservation?
  @ObservationIgnored
  private var isApplying = false

  init<Event>(
    store: Store<State, Event>,
    removeDuplicates isDuplicate: @escaping @Sendable (State, State) -> Bool
  ) {
    state = store.state
    // The newest state that the main thread did not apply yet. A block that arrives late finds
    // nothing here, so it cannot put an older state over a newer one.
    let pending = Protected<State?>(nil)
    let apply: @MainActor @Sendable (StoreBindingSubscription?) -> Void = { subscription in
      // A set of `state` calls the observers of the value, and one of them can send. That send
      // reaches `apply` again. It only leaves its state in `pending`: the loop below takes it,
      // so the older state that is being set cannot overwrite it.
      guard let subscription, !subscription.isApplying else { return }
      subscription.isApplying = true
      defer { subscription.isApplying = false }
      while let newest = pending.withLock({ $0.take() }) {
        if !isDuplicate(subscription.state, newest) { subscription.state = newest }
      }
    }
    observation = store.observe { [weak self] state in
      pending.withLock { $0 = state }
      if Thread.isMainThread {
        // A send from the main thread: SwiftUI must see the new state before `send` returns,
        // or a text field shows the old text for one frame.
        MainActor.assumeIsolated { apply(self) }
      } else {
        DispatchQueue.main.async { apply(self) }
      }
    }
  }
}
