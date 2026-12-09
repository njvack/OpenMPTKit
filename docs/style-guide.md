# Style guide

How we write code for Sequence93 and OpenMPTKit. It's adapted from [NetNewsWire](https://github.com/Ranchero-Software/NetNewsWire)'s [coding guidelines](https://github.com/Ranchero-Software/NetNewsWire/blob/main/Technotes/CodingGuidelines.md) and Brent Simmons' writing on its architecture (notably [How NetNewsWire Handles Threading](https://inessential.com/2021/03/20/how_netnewswire_handles_threading)). NetNewsWire is a very different app, a three-pane reader rather than a real-time audio player, so where we differ on purpose it says so, under "Where we differ from NetNewsWire".

This file is identical in both repos. Change both in the same pass.

The CLAUDE.md files hold the specific rules (targets, layout, test commands, concurrency invariants). This file is the sensibility behind them. Where the two disagree, CLAUDE.md wins and this file should be fixed.

## Values

In order:

1. No data loss. The queue, play history and file bookmarks are the user's; never drop or corrupt them.
2. No crashes.
3. No audio glitches. A dropout is a bug the user hears; treat the render thread as sacred.
4. No other bugs.
5. Fast performance. Pattern view and scopes run every frame.
6. Developer productivity. Anyone should be able to make progress on something in fifteen minutes.

These pull in the same direction. Simple code is faster to write, easier to make correct, and easier to make fast.

## Solving problems

Solve the problem: not less than the problem, and not more. Don't generalize for a second case that doesn't exist yet (two concrete uses before extracting a helper).

Work at the highest level possible, but not higher. Use `AVAudioEngine`, not Core Audio units; use SwiftUI controls, not hand-drawn buttons; drop to `NSView` or C only when the higher level can't do the job.

Don't show off. If the code reads like kindergarten code, good.

## Swift

- Swift 6 language mode, strict concurrency, warnings as errors.
- Small functions. A one-liner is fine when its name says more than its body.
- `private` as often as possible. An API is exactly what callers need and no more. Use `private(set)` for state others read but don't write.
- Use generics sparingly. Reach for them when they remove real duplication or enforce an invariant (`FixedQueue<Element>: ~Copyable`), not to look general.
- `let` over `var`. Immutable structs for data. Enums with associated values over integer codes.
- `if let x` and `guard let x`, not `if let x = x`.
- Put the `else` body of a `guard` on its own line:

  ```swift
  guard let player else {
      return
  }
  ```

- No force-unwrapping outside tests. Use `precondition` for programmer errors that must stop a release build (a misused API) and `assert` for checks that only debug builds should pay for. Give both a message.
- Extensions are fine, but don't extend Foundation, AppKit or SwiftUI types so much that we end up with our own dialect of them. An extension on a system type earns its place by being used in several places.
- `import AppKit`, not `import Cocoa`. Import only what the file uses.
- Four-space indentation (see "Where we differ").

## Organizing code

### Inside a file

One primary type per file, named for the type. Extensions on someone else's type go in `Type+Topic.swift` (for example, `NSColor+Palette.swift`).

Order within a type:

1. Stored properties (public, then internal, then private)
2. Initializers and `deinit`
3. Public and internal API
4. Overrides (for `NSView` and similar)

Then, after the type:

- One extension per protocol conformance, each headed `// MARK: - ProtocolName`.
- A `private extension` headed `// MARK: - Private` for private helpers.

Use `// MARK: - Section` (hyphen) to group the API in a long type.

If a delegate protocol lives in the same file as the type that calls it, declare the protocol first.

### Across files

Group by feature, not by kind. `PatternView/` holds the pattern grid's views, layout and drawing; don't make `Views/`, `Models/` and `Extensions/` folders. When iOS arrives, split platform code the way NetNewsWire does: shared logic in a shared folder, AppKit-only and UIKit-only code beside it.

### Layers

The project is a small stack. Each layer has its own reason for being, and dependencies point down only.

- **libopenmpt** (vendored C++): format parsing and mixing. Patched minimally; see OpenMPTKit's CLAUDE.md.
- **OpenMPTKit**: the bottom of our cake. Depends on nothing but libopenmpt and Apple's audio frameworks. No UI, no app concepts, no persistence. Anything app-shaped belongs in Sequence93.
- **Sequence93**: the app. Persistence, UI, playlist and session logic.

Make a new local package only when a piece of the app has its own reason for being and a clean boundary, not to tidy folders.

## Composition

- Mark every class `final`. Subclass only where a framework requires it (`NSView`, `NSViewController`). Never design a class to be subclassed.
- Prefer protocols and delegates for collaboration. Implement each conformance in its own extension.
- Default implementations in protocol extensions are allowed but discouraged: they turn into inheritance by another name, and readers end up bouncing between files.
- Prefer several small objects to one large one, but split only along a real seam. A big object that does one thing is better than three that make no sense alone.
- A little repetition beats a clever abstraction. A lot of repetition is a sign the design needs another small object.

## Models

- Plain value types. Immutable structs are worth a small amount of effort to get, but not a lot.
- SwiftData `@Model` classes are the exception (see "Where we differ"). Keep them thin: stored properties and relationships, no behavior beyond what persistence needs. Logic goes in plain types that read them.

## Threading

Almost everything happens on the main actor. That's the Sequence93 target's default isolation, and it's where app code should stay.

Work leaves the main actor only when it can be perfectly isolated: decoding a file, hashing it, the audio render callback. When an object does work off the main actor, that fact stays inside the object. Its API is main-actor (`async` where it needs to wait), and callers never see a queue, a lock or a thread.

- Don't create actors, detached tasks or `nonisolated` types to make something "concurrent" by default. Each one needs a reason the main actor can't serve.
- Mark pure, `Sendable` helpers `nonisolated` when they're used off the main actor, and only then.
- Results come back to the main actor. An `async` function called from main-actor code does this for you.
- If staying on the main actor blocks the UI, rethink the design rather than sprinkling concurrency through it.

The one place this doesn't hold is the real-time audio path in OpenMPTKit, which has its own rules (no blocking, no allocation, no consumer code; commands enqueued, snapshots read through a lock-free ring). Locks, atomics and `@unchecked Sendable` live there and in `ModuleInfo`'s `Mutex`, each with a comment explaining the invariant. App code uses none of them.

## Observation and notifications

- `@Observable` for state the UI shows. Reassign an observed property only when its value changes, so views redraw once per row and not once per frame.
- Per-frame data (`PlaybackState`, scopes) is pulled on a display-link tick, not observed.
- `NotificationCenter` for system notifications (`AVAudioEngineConfigurationChange`, app lifecycle) and rare app-wide broadcasts. Post on the main actor.
- No KVO unless an Apple API leaves no alternative. No Combine.

## User interface

Stick to stock elements: system controls, toolbars, menus, `NavigationSplitView`, inspectors, standard sheets and alerts. Custom work should be the minimum needed, because stock controls pick up accessibility, keyboard support and new OS looks for free. We're in this for the long haul.

- SwiftUI for app structure and ordinary UI. `NSView` (later `UIView`) where per-frame drawing or scrolling performance matters: the pattern grid, scopes. This mirrors NetNewsWire's rule that the timeline doesn't use SwiftUI.
- In hot drawing paths, lay out by hand: no Auto Layout, stack views or per-frame SwiftUI diffing. Build fonts, attributes and measurements once, not on every `draw(_:)`.
- No storyboards or xibs. Layout is in code.
- Sizes, colors and type come from `Design/` (`SemanticColors`, `Typography`, `GlassMaterials`), not literals scattered through views.
- Every action has a menu item, and the common ones have keyboard shortcuts. Use SwiftUI `Commands` and focused values, the equivalent of AppKit's responder chain, rather than wiring buttons to objects directly.
- Behave like a Mac app: respect the accent color, Reduce Motion, Increase Contrast and system font sizes. Custom views get accessibility labels and values.

## Cleanliness

- No warnings, ever. Fix them; don't suppress them.
- No console spew. No `print` in app or library code. Use `os.Logger` with a subsystem and category for diagnostics worth keeping, at `.debug` unless it's an error. The CLI tools (`mptinfo`, `mptplay`) print because stdout is their output.
- Don't commit build products, local settings or scratch files.

## Testing

- Write tests, especially in lower layers (OpenMPTKit, model and session logic), and always when fixing a bug.
- No UI tests for now.
- Passing tests don't prove a bug is fixed. Some bugs have no test and need a manual check; say so in the PR.

## Profiling

Use Instruments to find where the time actually goes rather than guessing. Before a release, check for leaks, and run the Allocations and Audio System Trace instruments against playback to confirm the render thread doesn't allocate or block.

## Version control

Start every commit subject with an imperative verb: "Add", "Fix", "Move", not "Added" or "Adding".

## Docs

Write down decisions that took thought. Product and architecture decisions go in `DESIGN.md` (Sequence93) or `docs/design.md` (OpenMPTKit); smaller worked-through problems go in `docs/notes/`. That's our version of NetNewsWire's Technotes.

## Where we differ from NetNewsWire

| NetNewsWire | Us | Why |
| --- | --- | --- |
| Mac UI in AppKit and xibs; avoid SwiftUI | SwiftUI by default, `NSView` for per-frame drawing | A new app on macOS 27 with iOS planned; SwiftUI on OS 27 is mature enough, and the hot paths are already custom-drawn. |
| No Core Data, plain model objects | SwiftData `@Model` classes, kept thin | We want CloudKit sync later with little code. Thin models keep logic in plain types. |
| No locks, background work on serial queues | Main actor by default, Swift concurrency for background work; locks and atomics only in OpenMPTKit's real-time path | A render callback can't hop queues or wait. Swift 6 checks what NetNewsWire enforced by convention. |
| `NotificationCenter` and `didSet` instead of bindings | `@Observable` for UI state | Compiler-checked and isolation-aware; it doesn't have KVO's crash risk. |
| Force-unwrapping allowed sparingly | No force-unwrapping outside tests; `precondition` instead | Explicit messages, and one rule is easier to follow than "sparingly". |
| Tabs | Four spaces | Both repos already use spaces; switching would touch every line for no gain. |
| Values end at "fast performance" | "No audio glitches" between crashes and other bugs | Real-time audio is our core job. |
