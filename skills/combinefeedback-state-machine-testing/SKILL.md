---
name: combinefeedback-state-machine-testing
description: Use whenever writing, changing, or reviewing tests for app logic built with the CombineFeedback library. For designing or refactoring the machines themselves, use the combinefeedback-state-machines skill instead.
metadata:
  short-description: Test CombineFeedback state machines.
---

# Testing CombineFeedback State Machines

Verifying a CombineFeedback machine means proving it honors its transition and
invariant contract and arrives at the states a user would observe, with
dependencies replaced by test doubles.

This skill is for agents helping library consumers; do not assume access to the
CombineFeedback source repository.

If the work is about modeling state, events, reducers, or feedback lifecycles —
not verifying them — defer to the companion skill `combinefeedback-state-machines`.

## Load The Code Reference

This file explains each concept in prose. The Swift code for each concept is in
`references/swift.md`, under the same headings as this file.

## Core Stance: Test The Destination, Not The Journey

A test answers one question: *given these events, did the system arrive at the
state the user would see, and did it call the dependencies it should have?*

- **Destination, not journey.** Assert the states that are real product
  requirements (a spinner appears, then data loads), not every intermediate
  transition. Tests stay readable and survive refactors of *how* the machine
  gets there.
- **Side effects are asserted by test doubles.** Substitute test doubles for
  dependencies using whatever injection approach the app already uses, and assert
  on the calls that are observable effects ("delete was called", "save was never
  called after the failure"). Don't pin call counts on reads. The harness asserts
  *state*; the double asserts *effects*.
- **The contract is the spec.** The design skill produces a transition/invariant
  contract. Tests verify that contract — they are not a transcript of the
  implementation.

## Scope

Do not give UI-binding guidance (SwiftUI or Compose) or generic test-framework
setup under this skill — both are out of scope.

## Verify Before Compile-Ready Code

CombineFeedback APIs may vary by installed version. Before producing
compile-ready tests in a consumer app, confirm the testing facility is available
and inspect its surface. The destination-testing API ships separately from the
library, so the test target must depend on it (the `CombineFeedbackTest`
product).

Primitives to expect:

- `TestStore`: wraps the real `Store` and feedback loop.
- `send`: drives the loop exactly as production would.
- `runCurrent`: runs every ready effect until each one waits again, and reduces
  every event they sent. There is no `wait`, no timeout, and no polling.
- `state`: the current state.
- `checkEffectOrders`: runs a test body again and again, each time with another order
  of the effects (see "Effect Order Checks").
- The reducer can be exposed as a property, so a test can call it directly and
  synchronously.

If version details are uncertain, keep snippets conceptual and confirm the API
against the installed package before presenting them as compile-ready.

## Two Tiers Of Verification

Match the test to the thing being proven. Most machines want both tiers.

### Tier 1 — Reducer Transition Tests (pure, synchronous, exhaustive)

The reducer is pure. When the machine exposes it as a property, call it directly:
no async, no feedback, microsecond tests that can exhaustively cover the transition
table.

Use Tier 1 to pin the **transition table and reducer invariants** from the design
contract. It exercises only the reducer — never the feedback wiring — so it does
not prove effects are connected correctly.

Exposing the reducer as a property is the small encapsulation cost of getting this
tier. If the consumer prefers not to expose it, fold those cases into Tier 2.

### Tier 2 — TestStore Destination Tests (real loop, high fidelity)

`TestStore` drives the real `Store` *and* feedbacks, with the machine's
dependencies replaced by test doubles. This is the only tier that catches
mis-wired feedbacks (wrong state selector, wrong event), which is where most real
bugs live.

The reference examples inject the double through the machine constructor for
brevity. If the app resolves dependencies another way — a dependency container, a
property wrapper, an overridable global — substitute the double through *that*
mechanism instead; the skill is agnostic to how injection happens.

A test has one shape: `send`, then `runCurrent`, then assert on `state`. The test
decides when effects run, so the state it reads is always the same.

## Effect Order Checks

A `TestStore` test shows one order of effects. `checkEffectOrders` runs the same test
body again and again, each time with another order, and stops at the first order that
breaks a rule of the body.

### When To Choose It

Choose it when two or more effects can overlap and change the same state: long calls,
streams, a reload with an edit or a delete. Write one or two such tests for each machine,
for the rules that matter. Use normal `TestStore` tests for all else.

Do not choose it for:

- pure reducer logic, forms, or a machine that runs one effect at a time;
- a flaky test. The search needs a body that does the same thing each time. Find what is
  outside the control of the test first.

### How To Write One

1. State the rule as a condition on the state or on the data of a fake.
2. Make the fake and the `TestStore` inside the body, so that each run starts fresh.
3. Give the store the executor of the run.
4. Send the events, call `runCurrent`, and check the rule with the `check` method of the run.
5. Make each double suspend: wrap the work of a handwritten fake in `suspending`, or use
   the `@Suspending` wrapper for a mock.
6. Start with a small number of reorderings, for example two.

A reordering is one change of the default order: an effect job or a send runs earlier or
later than its turn. A job that the search makes wait can stay behind any number of steps
for one reordering. `.reorderings(upTo:)` is a search budget, not a list of orders: a later
version can find more orders for the same count.

`runCurrent` leaves nothing ready to run. To test a call that is still in flight after it,
make the fake wait on a `TestClock` or a gate. An effect that polls without one of them
fails as "did not go idle", because the search can make the job that it waits for wait.

A rule about effect order usually needs a fake that keeps data, for example an array of
books that `save` changes and `load` reads. A mock with fixed answers cannot tell a
stale result from a correct one. When the calls do not depend on each other, a plain
stub is enough.

A double that answers at once does not suspend. The search then has no order to change
inside it, so the test can pass and miss the race. A method that returns a stream and is
not `async` gets no pauses. A mock call without a stub can stop the test process.

A pass is evidence, not proof, and only for the events and the data of the body.

### Fake Parity

A fake is a second implementation of a dependency. It can drift from the first one.

- Put a handwritten fake next to the production implementation.
- Keep only the behavior that the rule needs.
- Add a comment that names the production behavior that the fake copies.
- Change the fake and the production implementation in the same commit.
- Where practical, run one shared set of contract tests against the fake and against the
  production implementation, for example with an in-memory database. Of these rules,
  only this one detects drift.

Nothing enforces parity automatically. A green order check is only as true as its fake.

## TestStore Workflow

1. Set up the machine with **test doubles** for its dependencies, using the app's
   existing injection approach. Use immediate stubs so the loop settles instantly;
   use spies when you need to assert calls.
2. `send` the event(s) under test. `send` reduces and queues effects; it does not run them.
3. `store.runCurrent()`. It runs every ready effect until each one waits again
   (gate, clock sleep, stream) and reduces every event they sent.
4. Assert on `state` with a plain `#expect`, and on your test double for side effects.
   No polling and no yielding.

### runCurrent Rules

- A gate `release()`, a `TestClock.advance`, and an `AsyncStream` yield only make a task
  ready. Call `runCurrent()` after each one.
- `runCurrent()` is pure: no `Task.yield()`, no main-queue flush. It does not wait for work
  on other executors (a real DB queue, an actor with a custom executor). `TestStore`
  does not support that work (see "What TestStore Does Not Support").
- Machine contracts are nonisolated and `async`, or return streams: navigation closures,
  dependency protocols. A caller that needs the main actor marks its own closure
  `@MainActor`. Implementations that need the main thread hop inside themselves. Test
  fakes are nonisolated (`Sendable` class with a lock, `@Sendable` closures).
- A closure literal written in a `@MainActor` test inherits `@MainActor` unless its
  parameter type is `@Sendable`. An effect that calls it hops to the main actor, which the
  test holds, so `runCurrent()` returns with the effect still pending. Type fakes as
  `@Sendable`.

### Substitute Dependencies With Test Doubles

Establish the doubles up front, however the app injects dependencies. Do not swap
behavior partway through a test. A spy counts calls. Use a thread-safe counter,
because effects may run on another thread.

### Ordered Waypoints When Order Is A Requirement

A waiting state (a spinner) is the state between `send` and `runCurrent`: the effect
has not run yet. Assert it right after `send`, then call `runCurrent` and assert the
result. To stop an effect in the middle of its work, give the fake a gate. Pin only
the states that are genuine requirements ("a spinner must show before data");
unnamed intermediate states stay invisible and refactorable.

### Time

For debounce, throttle, and polling, the test must control time.
The machine takes a clock as a dependency. In the test, supply a test clock (for
example `TestClock`). Call `runCurrent` first, so the effect starts and sleeps on the
clock. Then advance the clock, and call `runCurrent` again to run the effect.

### What TestStore Does Not Support

`TestStore` supports only work that stays on its effect executor. `runCurrent` does
not wait for work that leaves it, and there is no other way to wait:

- a `@MainActor` effect, or an effect that calls a `@MainActor` closure;
- an actor with its own executor;
- an unstructured task (it does not inherit the executor);
- a callback on a real queue, a timer, or real I/O.

Do not test that work through `TestStore`. Put it behind a nonisolated, `async`
contract of the machine and pass a fake that answers on the calling thread.

## What To Test

- **Destinations that are product requirements.** The states a user observes:
  loaded data, empty state, error surfaced, form enabled/disabled.
- **Invariants from the design contract.** E.g. "work exists only when
  `State.request` is non-nil", "success and failure are mutually exclusive".
- **Dependency interactions that are effects.** Writes, deletes, purchases, and
  navigation are called with the right arguments, and *not* called when they
  shouldn't be. Count calls only when the count is the behaviour (debounce
  coalesced, single-flight).
- **Feedback wiring (Tier 2 only).** Entering a state starts the effect; leaving
  it cancels/replaces the effect.

## What Not To Test

- **Every intermediate transition** that is not itself a requirement. That
  couples the test to the implementation path and breaks on refactor.
- **Feedback internals or scheduling mechanics.** Assert the observable
  destination, not how many times a feedback saw a state.
- **Impossible states the type system already prevents.** If the model makes a
  state unrepresentable, no test is needed for it.
- **Real network, disk, or wall-clock time.** Mock the dependency; control the
  clock. A test that needs a real delay is a mis-designed test.

## Failure Diagnostics

`runCurrent` never waits, so a wrong state fails the assertion at once. A state
that did not change almost always means one of: the feedback is wired to the wrong
state or event, the effect waits for a gate or a clock that the test did not move,
or the effect left the effect executor (see "What TestStore Does Not Support").
Fix the wiring or the fake. Do not add a delay, a yield, or a polling loop.

## Required Output Shape

When this skill is used to plan tests for a machine, end with a concise test plan
containing these sections.

### Tier 1 — Reducer Cases

List the transition-table rows worth pinning directly, and whether the reducer is
exposed for direct invocation (or needs to be).

### Tier 2 — Destination Scenarios

For each scenario: the event(s) sent, each `runCurrent` (with the gate release or
clock advance before it), and the state assertions afterward.

```text
Scenario: first page loads
- send: .fetchNext
- assert: status == .loading
- runCurrent
- assert: status == .idle, movies == [Movie(id: 1)]
```

### Mocks And Spies

For each injected dependency: the stub behavior and what is asserted about its
calls.

```text
fetch: returns [Movie(id: page)] immediately; no call assertion (it's a read).
save: succeeds; assert called with the loaded movies.
```

### Effect Order Checks

For each rule that depends on effect order: the rule, the fake and the production
behavior that it copies, and the contract tests that both pass. Write "none" when no two
effects overlap.

### Time Control

State whether the machine needs a test clock, and where it is
injected or advanced.

### Open Verification Questions

Ask only questions that change what is asserted, such as:

- Is "spinner before data" a real requirement (ordered waypoint) or incidental?
- Should a stale response after cancellation be ignored, and must a test prove it?
- Is the debounce window itself a contract worth a time-advance test?

## Traps To Avoid

- Fixed delays, `Task.yield()` loops, or polling instead of `runCurrent` — the
  test then depends on timing.
- Testing work that leaves the effect executor through `TestStore` — inject a fake
  that answers on the calling thread.
- Checking effect orders with doubles that never suspend: the search has nothing to
  reorder. Put `suspending` in the fake, not `Task.yield()` calls in the test body.
- Treating a green Tier 1 reducer test as proof the feature works — feedback
  wiring stays unverified until a Tier 2 test exercises it.
