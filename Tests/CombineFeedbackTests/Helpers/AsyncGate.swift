actor AsyncGate {
  private var continuations: [CheckedContinuation<Void, Never>] = []
  private var isOpen = false

  func wait() async {
    if isOpen {
      return
    }

    await withCheckedContinuation { continuation in
      if isOpen {
        continuation.resume()
      } else {
        continuations.append(continuation)
      }
    }
  }

  func open() {
    isOpen = true
    let continuations = self.continuations
    self.continuations = []

    for continuation in continuations {
      continuation.resume()
    }
  }
}
