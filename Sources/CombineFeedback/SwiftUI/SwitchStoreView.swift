import SwiftUI

/// A view that can switch over a store of enum state and handle each case.
///
/// An application may model parts of its state with enums. For example, app state may differ if a
/// user is logged-in or not:
///
/// ```swift
/// enum AppState {
///   case loggedIn(LoggedInState)
///   case loggedOut(LoggedOutState)
/// }
/// ```
/// Gives compile time guaranties that all cases of the enum State can be handled
///```swift
/// SwitchStoreView(store: store) { state in
///   switch state {
///     case .loggedIn:
///       CaseLetStoreView(state: /AppState.loggedIn, action: Event.loggedIn) { store in
///         LoggedInView(store: store)
///       }
///     case .loggedOut:
///       CaseLetStoreView(state: /AppState.loggedOut, action: AppState.loggedOut) { store in
///         SignInView(store: store)
///       }
///   }
/// }
public struct SwitchStoreView<State: Sendable, Event: Sendable, Content>: View where Content: View {
  private let store: Store<State, Event>
  @StoreBinding<State, Event> private var state: State
  private let content: (State) -> Content

  public init(
    store: Store<State, Event>,
    removeDuplicates: @escaping @Sendable (State, State) -> Bool,
    @ViewBuilder content: @escaping (State) -> Content
  ) {
    self.store = store
    self._state = StoreBinding(store, removeDuplicates: removeDuplicates)
    self.content = content
  }

  public var body: some View {
    content(state)
      .environment(StoreReference(store: self.store))
  }
}

extension SwitchStoreView where State: Equatable {
  public init(
    store: Store<State, Event>,
    @ViewBuilder content: @escaping (State) -> Content
  ) {
    self.init(store: store, removeDuplicates: { $0 == $1 }, content: content)
  }
}

/// Implementation is taken and adapted from the TCA
/// A convenient view helper that lets you match cases of the ``SwitchStoreView`` state
public struct CaseLetStoreView<
  GlobalState: Sendable,
  GlobalEvent: Sendable,
  LocalState: Sendable,
  LocalEvent: Sendable,
  Content: View
>: View {
  @Environment(StoreReference<GlobalState, GlobalEvent>.self) private var store
  public let toLocalState: @Sendable (GlobalState) -> LocalState?
  public let fromLocalEvent: @Sendable (LocalEvent) -> GlobalEvent
  public let content: (Store<LocalState, LocalEvent>) -> Content

  public init(
    state toLocalState: @Sendable @escaping (GlobalState) -> LocalState?,
    action fromLocalEvent: @Sendable @escaping (LocalEvent) -> GlobalEvent,
    @ViewBuilder then content: @escaping (Store<LocalState, LocalEvent>) -> Content
  ) {
    self.toLocalState = toLocalState
    self.fromLocalEvent = fromLocalEvent
    self.content = content
  }

  public var body: some View {
    IfLetStoreView(
      store: self.store.wrappedValue
        .scope(
          getValue: toLocalState,
          event: fromLocalEvent
        ),
      then: self.content
    )
  }
}

/// Carries the store of a ``SwitchStoreView`` through the environment. The environment takes an
/// `Observable` object; the store never changes, so the object has nothing to observe.
private final class StoreReference<State: Sendable, Event: Sendable>: Observable {
  let wrappedValue: Store<State, Event>

  init(store: Store<State, Event>) {
    self.wrappedValue = store
  }
}
