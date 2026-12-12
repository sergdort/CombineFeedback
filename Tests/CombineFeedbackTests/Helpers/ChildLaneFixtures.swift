import CasePaths
import CombineFeedback

/// A parent whose child comes and goes. The child is the lane fixture, so a lane inside the
/// `IfLet` starts when the child opens and is cancelled when it closes.
struct LaneParentState: Equatable, Sendable {
  var child: LaneState?
}

@CasePathable
enum LaneParentEvent: Equatable, Sendable {
  case open(LaneState)
  case close
  case child(LaneEvent)
}

/// Opens and closes the child, and runs `effect` while the child exists.
func parentMachine<Effect: StateMachine>(
  _ effect: Effect
) -> Machine<LaneParentState, LaneParentEvent> where Effect.State == LaneState, Effect.Event == LaneEvent {
  Machine {
    Reducer<LaneParentState, LaneParentEvent> { state, event in
      switch event {
      case let .open(child): state.child = child
      case .close: state.child = nil
      case .child: break
      }
    }
    IfLet(state: \.child, event: \.child) {
      laneReducer
      effect
    }
  }
}
