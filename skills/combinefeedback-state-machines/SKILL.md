---
name: combinefeedback-state-machines
description: Use whenever building, changing, or reviewing app logic that uses the CombineFeedback library.
metadata:
  short-description: Build with CombineFeedback.
---

# CombineFeedback State Machines

Use this skill when designing or refining application logic built with the
CombineFeedback library. Focus on modeling state machines: state boundaries, events, reducers,
feedback lifecycles, and reusable child machines.

This skill is for agents helping library consumers. Do not assume access to the
CombineFeedback source repository. Respect the user's app architecture, existing
agent instructions, and any state machines already defined in the app.

## Load The Code Reference

This file explains each concept in prose. The Swift code for each concept is in
`references/swift.md`, under the same headings as this file.

## Scope

Use this skill for:

- Designing a new CombineFeedback feature state machine.
- Splitting a large state machine into smaller machines.
- Refactoring recurring lifecycle behavior into reusable child machines.
- Choosing between `OnEvent`, `OnChange`, `SideEffect`, and the other effect forms.
- Producing a machine decomposition sketch and transition/invariant contract.

Do not use this skill for:

- UI binding guidance (SwiftUI or Compose).
- Testing strategy or test-store patterns (use the companion skill
  `combinefeedback-state-machine-testing`).
- Generic finite-state-machine theory unrelated to CombineFeedback.

If the user is exploring or refactoring, proactively challenge state boundaries
and look for reusable lifecycle machines. If the user is already implementing an
agreed plan, do not reopen architecture unless the plan conflicts with
CombineFeedback's model.

## Verify Before Compile-Ready Code

CombineFeedback APIs may vary by installed version. Before producing
compile-ready code in a consumer app, inspect the local package or module
version, docs, or source if available. For design sketches, use current
CombineFeedback vocabulary but keep snippets conceptual when version details are
uncertain.

Primitives to expect:

| Concept | Primitive |
|---|---|
| Composes reducers and feedbacks into a behavior | `StateMachine` |
| Pure state transition | `Reducer` |
| Latest/cancellable effect from derived state | `OnChange` |
| Latest effect from one event type | `OnEvent` |
| One-at-a-time effect from derived state; only the newest waiting value runs | `OnChangeConflated` |
| Every event of one type runs its effect; none is cancelled | `OnEventMerged` |
| Synchronous main-actor work of one event type that can report back later through a callback, such as opening a screen | `OnEventOnMain` |
| The same, when the effect must await something first | `OnEventMerged` with `send` |
| Fire-and-forget work that emits no events, inline or async | `SideEffect`, `SideEffect(synchronous:)` |
| Work that starts once, when the store starts | `OnStoreStart` |
| Child machine routed through the parent | `Scope` |
| Child machine for an optional child state | `IfLet` |

Concepts:

- `State` is the single source of truth for the machine.
- `Event` is an external input or an occurrence a feedback produces.
- A reducer is pure. It changes state and does nothing else.
- A feedback observes state and events and emits events back into the loop.

## Design Workflow

When asked to design or improve a CombineFeedback machine, work in this order:

1. Identify the behavior boundary.
2. Separate recurring lifecycle behavior from feature-specific policy.
3. Choose `State` shape using sum types for exclusive modes and product types
   for orthogonal facts.
4. Name public `Event` cases for user intent, external input, and effect results.
5. Put all state transitions in reducers.
6. Decide which feedback primitive owns each effect lifecycle.
7. Compose reusable child machines with explicit child state and child event cases.
8. End with a decomposition sketch and a lightweight transition/invariant
   contract.

Do not require broad repository reconnaissance. Use the context already provided
by the user. Inspect targeted files only when needed to avoid inventing APIs,
duplicating an existing reusable machine, or violating local naming/style.

## Modeling Rules

### Events Trigger Intent, State Owns Lifecycle

Use `OnEvent` when an effect is a direct reaction to an external event and the
effect's lifetime is tied only to that event stream.

Use reducer -> lifecycle/request state -> `OnChange` when the system must start,
cancel, or replace work as state changes. This is the default for loading,
pagination, validation, polling, retry, and debounced search lifecycles.

Examples:

- A button tap that should fire analytics: `SideEffect`.
- A one-off event-local async command: `OnEvent`.
- A fetch that should cancel when leaving `.fetching`: reducer sets state,
  `OnChange` observes derived request state.
- A polling loop that starts on appear and stops on disappear: reducer sets a
  polling mode, `OnChange` observes that mode.

### Make Impossible States Unrepresentable

Use sum types for mutually exclusive lifecycle modes: `idle`, `fetching(params)`,
`success(value)`, `failure(error)`.

Avoid modeling one lifecycle as independent `isLoading`, `value?`, `error?`, and
`request?` fields. Those combinations create invalid states the reducer must
defend manually.

Use product types for facts that can coexist, such as a query, a selected filter,
and a fetch lifecycle state.

Do not store values that can be derived from state. Derive request state from the
mode that owns it: `request` is the params when the mode is `fetching`, and
nothing in every other mode.

### Prefer Reusable Machines For Recurring Lifecycle Behavior

Reusable child machines are a good fit for behavior like:

- Fetching one resource.
- Pagination.
- Username or form-field validation.
- Debounced search.
- Polling.
- Retry/backoff lifecycle.

Keep one-off feature policy local to the feature. Do not extract a reusable
machine if its public API would leak parent-specific concepts or create more glue
than clarity.

Reusable child machines should own their lifecycle policy and the effect needed
to fulfill it. Inject dependencies through the machine constructor. The parent
supplies concrete services when composing the child.

### Compose Child Machines Explicitly

When a parent owns a reusable child machine, expose child state and child events
explicitly so `Scope` can route them. The parent state holds the child state. The
parent event has one case that wraps the child event.

Parent-specific events can still translate into child events when that is the
clearest domain API, but do not manually duplicate child lifecycle state in the
parent.

## Choosing Feedback Primitives

Use this decision rule:

- `OnChange`: state-driven lifecycle. Entering a state starts work; leaving or
  changing the derived request cancels/replaces work.
- `OnEvent`: direct reaction to an event stream. Good for external triggers when
  no durable lifecycle state needs to own cancellation.
- `SideEffect`: fire-and-forget work that cannot emit events, such as analytics
  or logging. The synchronous form runs inline in the drain; the async form starts
  a task per event.
- `OnStoreStart`: a stream that starts once when the store starts, such as an
  observation of an outside source. It does not restart when the state changes.

Prefer `OnChange` for effect lifecycles that are part of the state machine's
meaning. Prefer `OnEvent` only when modeling the effect as durable state would be
artificial.

## Execution Order

Know when an effect runs before you rely on its order. Observers see only states
after reduction, so the store never shows a half-applied event. The order question is
about effects and the outside world:

- A `send` to an idle store reduces the event, then runs its synchronous effects, before
  `send` returns. The store does not move work to another thread: it drains on the
  thread that sends.
- A `send` made while the store drains (from an effect, or from a callback that an
  effect triggered) is queued. It is reduced after the current event, not nested inside
  it, and that inner `send` returns before its event is reduced.
- Synchronous effect forms run inline in the drain. Suspending (`async`) and stream
  forms start a task, so their result event arrives later, after other events may have
  changed the state.

What follows from it:

- Use a synchronous effect when an outside command must happen in the same turn as the
  transition (start or stop a player, finish a queue). Use a suspending effect only for
  work that really waits (network, disk, synthesis).
- The suspending and sequence forms of `OnChange` and `OnEvent` drop all output of an effect
  that they replaced or cancelled. This also holds for work that ignores cancellation and for
  a result that already waits in the queue. Do not compare a request identity in the reducer
  for such a result. The documentation of `OnChange` states the guarantee.
- The guarantee covers only what the projection covers. When the state stops wanting a result
  but the projection stays equal, the result still arrives. Put everything that the result
  depends on in the projection.
- Check in the reducer that a result is still wanted when its lane can deliver it late:
  - `OnEventMerged` and `OnChangeConflated` cancel nothing.
  - `OnStoreStart` runs until the store ends, so a stream of an outside source can report
    something old.
  - A callback through `send` can arrive at any time.
  - A closure that returns an event at once has nothing to cancel. Its event can wait in the
    queue behind an event that replaces the value.
  - `OnEvent` keeps its effect when an event of another type changes the state. Prefer
    `OnChange` on the state that owns the work.
- `OnChange` and `OnEvent` are latest-wins: they cancel the replaced effect and start
  the new one at once, without waiting for the old work to end. When that work ignores
  cancellation and uses a shared resource (an engine, a player), the resource's owner
  serializes access, so a cancelled waiter can leave the queue.
- Pick the lane by the run policy the effect needs. Each policy is its own named type;
  none is a parameter:
  - Latest-wins (`OnChange`, `OnEvent`) for a change of mind: a new query or selection
    replaces the old one.
  - Conflate (`OnChangeConflated`) for "store the newest": work a cancel cannot undo,
    such as a write. One effect runs at a time, it is never cancelled, and only the
    newest waiting value runs after it.
  - Merge (`OnEventMerged`) for independent commands, such as deletes: every event runs
    its effect at once, and none is cancelled or dropped.
    When the reducer accepts only some commands (one at a time for each item), give the
    lane a `where:` predicate. It reads the state after the reduction, so a rejected
    command starts no effect.
    When something outside the machine reports back later, use the form that gives the effect
    the state and `send`.
  - Main actor (`OnEventOnMain`) for opening a screen: the effect is synchronous, gets the state
    and `send`, and turns the choice of the screen into an event. Do not store a request in the
    state only to open the screen, and do not send to the store from outside.
  Any other policy needs a new named lane in the library, not a change to these lanes.
- When a command reports back through a callback, model the wait as a state
  (`starting`, `stopping`) and leave it on the callback's event. Code after the command
  must not read the state and expect the callback to have run.
- Send from the thread that the effects' dependencies need. The store does not hop to
  it for you.
- Store teardown cancels the effects the store runs, including async `SideEffect`
  invocations. Work that must finish after the store goes away (a final stop
  command) belongs in a synchronous effect that starts its own task.

`references/swift.md` shows which forms are synchronous.

## Canonical Concept: Fetch

Use `Fetch` as the canonical reusable lifecycle example. Its full code is in
`references/swift.md`. It is conceptual pseudo-code, not a drop-in generic
implementation.

`Fetch<Success, Params>` has:

- State: `idle`, `fetching(params)`, `success(value)`, `failure(error)`.
- Events: `fetch(params)`, `cancel`, and the effect result (success or failure).
- Dependency: a `fetch` function from params to a value, injected through the
  constructor.
- Reducer: each event moves the state to the matching mode.
- Feedback: `OnChange` on the derived `request`. It runs the `fetch` function and
  emits the result event.

Important modeling points:

- `fetch(params)` is still an event. Events express public intent.
- `fetching(params)` is lifecycle state. State owns whether work should exist.
- `request` is derived, not stored separately.
- `OnChange` gives latest/cancellation behavior when `request` changes or becomes
  empty.
- `cancel` cancels by moving state to a mode whose derived request is empty.
- A replaced or cancelled fetch delivers no result, so the reducer needs no check of the
  request identity. See "Execution Order" for the lanes that can deliver a late result.

## Required Output Shape

When this skill is used for design work, end with a concise design sketch that
contains these sections.

### Machine Decomposition

List each machine and its ownership:

```text
MoviesScreen
- Owns screen-specific selection and presentation policy.
- Composes Fetch<MoviePage, Page> for page loading.

Fetch<MoviePage, Page>
- Owns loading lifecycle and fetch dependency.
- Emits response events back into its own reducer.
```

### State Shape

Show the proposed state structure and call out which parts are exclusive modes
versus orthogonal facts.

### Event Contract

List public intent events, child events, and feedback result events. Prefer
literal domain names for user/external events and clear result names for effect
outputs.

### Feedback Plan

For each effect, state which primitive owns it and why:

```text
Fetch request: OnChange(of: State.request)
Reason: fetch lifetime follows .fetching(params); cancel is represented by
leaving .fetching.
```

### Transition And Invariant Contract

Use a lightweight contract, not a huge table:

```text
Fetch transitions
- idle + fetch(params) -> fetching(params)
- fetching + cancel -> idle
- fetching + response(.success(value)) -> success(value)
- fetching + response(.failure(error)) -> failure(error)
- success/failure + fetch(params) -> fetching(params)

Invariants
- Work exists only when State.request is non-nil.
- request is derived from .fetching, never stored independently.
- success and failure are mutually exclusive modes.
```

### Open Modeling Questions

Ask only questions that affect the state machine boundary or lifecycle, such as:

- Should success data remain visible while refreshing?
- Should cancellation return to `.idle` or preserve previous content?
- Is pagination a separate child machine or part of the screen's domain policy?
- Must every request run to its end, so that a result can arrive after the state moved on?

## Model-Level Traps To Avoid

Avoid warnings that the API already prevents. Focus on traps the type system and
library cannot fully prevent:

- Boolean/optional soup for a lifecycle that should be a sum type.
- Stored request flags that duplicate derived state.
- `OnEvent` for work that must cancel when state leaves a mode.
- Reusable machines that leak parent-specific policy.
- Giant screen machines that hide recurring lifecycle submachines.
- Reopening architecture when the user has already supplied an agreed plan.
