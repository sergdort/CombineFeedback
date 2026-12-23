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
///
/// In a fake method with a typed error, state the type of the closure:
///
/// ```swift
/// func load(_ id: Int) async throws(MissingBook) -> Book {
///   try await suspending { () async throws(MissingBook) -> Book in
///     guard let book = books[id] else { throw MissingBook() }
///     return book
///   }
/// }
/// ```
public func suspending<T, Failure: Error>(
  isolation: isolated (any Actor)? = #isolation,
  _ work: () async throws(Failure) -> T
) async throws(Failure) -> T {
  await Task.yield()
  do throws(Failure) {
    let value = try await work()
    await Task.yield()
    return value
  } catch {
    await Task.yield()
    throw error
  }
}
