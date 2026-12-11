import CasePaths
import CombineFeedback
import CombineFeedbackTest
import Darwin
import XCTest

/// A lane must not keep a run that ended or was replaced. A kept run changes no behaviour, so
/// these tests read the memory of the process instead. They are XCTest tests because XCTest runs
/// one test at a time: no other test allocates while the loop runs.
@MainActor
final class LaneMemoryTests: XCTestCase {
  func test_a_merged_lane_does_not_keep_the_runs_that_ended() async {
    await assertTheLaneKeepsNoRun(
      OnEventMerged<LaneState, LaneEvent, String?>(\.setRequest) { _ async in .ping }
    )
  }

  func test_a_latest_lane_does_not_keep_the_runs_it_replaced() async {
    await assertTheLaneKeepsNoRun(
      OnEvent<LaneState, LaneEvent, String?>(\.setRequest) { _ async in .ping }
    )
  }

  func test_a_conflated_lane_does_not_keep_the_runs_that_ended() async {
    await assertTheLaneKeepsNoRun(
      OnChangeConflated<LaneState, LaneEvent, String?>(of: \.request) { _ async in .ping }
    )
  }

  /// Runs `runs` effects to the end, one after the other. A lane that kept each run would grow
  /// by more than 64 bytes per run (the run, its token and its lock), which is far above the
  /// limit of 16 bytes per run.
  private func assertTheLaneKeepsNoRun(
    _ effect: some StateMachine<LaneState, LaneEvent>,
    file: StaticString = #filePath,
    line: UInt = #line
  ) async {
    let store = TestStore(initial: LaneState(), machine: Machine { laneReducer; effect })
    func run(_ count: Int) async {
      for index in 0 ..< count {
        store.send(.setRequest("\(index % 2)"))
        await store.runCurrent()
      }
    }
    await run(1000) // Lets the queues and the buffers reach their steady size.
    let runs = 20000
    let before = bytesInUse()
    await run(runs)
    let growth = bytesInUse() - before

    XCTAssertLessThan(growth, runs * 16, "bytes kept after \(runs) runs", file: file, line: line)
  }

  private func bytesInUse() -> Int {
    var statistics = malloc_statistics_t()
    malloc_zone_statistics(nil, &statistics)
    return statistics.size_in_use
  }
}
