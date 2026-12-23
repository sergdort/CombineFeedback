/// Generates `Suspending<Name>` for the protocol `<Name>`: a wrapper that lets other effects run
/// before and after each `async` call.
///
/// ```swift
/// @Suspending
/// protocol Books: Sendable {
///   func save(_ book: Book) async throws
/// }
///
/// // In a test:
/// let books: any Books = SuspendingBooks(fake)
/// ```
///
/// `checkEffectOrders` in `CombineFeedbackTest` changes the order of effects only where an effect
/// suspends. A mock or a fake that answers at once does not suspend. The wrapper yields before
/// each `async` call, and after it returns or throws. Other members only forward the call.
///
/// The wrapper exists only when the compilation condition `MOCKING` is set, the condition that
/// Mockable uses. It has the access level of the protocol, and it is a `final class` for an
/// `AnyObject` protocol.
///
/// A macro sees only the declaration that it is attached to. So the wrapper does not have the
/// requirements that the protocol inherits from other protocols, and it does not compile when
/// there are some.
@attached(peer, names: prefixed(Suspending))
public macro Suspending() =
  #externalMacro(module: "CombineFeedbackMacrosPlugin", type: "SuspendingMacro")
