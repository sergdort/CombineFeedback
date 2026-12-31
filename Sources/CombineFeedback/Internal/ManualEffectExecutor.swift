/// An executor that a test drives by hand. The test does not control the main queue, so an effect
/// that would wait for the main queue makes the test depend on timing. The executor reports it.
package protocol ManualEffectExecutor: TaskExecutor {
  /// An `OnEventOnMain` effect had to run, but not on the main thread. The effect does not run.
  func reportMainEffectOffTheMainThread()
}
