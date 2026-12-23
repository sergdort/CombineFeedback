/// Runs `work`, and lets other effects run before and after it. Use it in a handwritten fake.
///
/// ```swift
/// func save(_ book: Book) async throws {
///   await suspending { books.append(book) }
/// }
/// ```
///
/// A real dependency suspends its caller. A fake that answers at once does not, so two effects
/// cannot take turns, and ``checkEffectOrders(_:limit:_:)`` can miss a race. `suspending`
/// yields before `work`, and after it returns or throws.
public func suspending<T>(
  isolation: isolated (any Actor)? = #isolation,
  _ work: () async throws -> T
) async rethrows -> T {
  await Task.yield()
  do {
    let value = try await work()
    await Task.yield()
    return value
  } catch {
    await Task.yield()
    throw error
  }
}
