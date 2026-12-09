# Style guide

How we write code for OpenMPTKit. It's adapted from [NetNewsWire](https://github.com/Ranchero-Software/NetNewsWire)'s [coding guidelines](https://github.com/Ranchero-Software/NetNewsWire/blob/main/Technotes/CodingGuidelines.md) and Brent Simmons' writing on its architecture (notably [How NetNewsWire Handles Threading](https://inessential.com/2021/03/20/how_netnewswire_handles_threading)), tailored to a UI-less library that does real-time audio over a C++ engine. Where we differ from NetNewsWire on purpose, the last section says so.

Sequence93 has its own style guide built on the same base, with the UI and app rules this library doesn't need. The two are expected to diverge; keep the shared parts (values, Swift style, composition) in step when you change them.

CLAUDE.md holds the specific rules (targets, layout, patch workflow, concurrency invariants, testing). This file is the sensibility behind them. Where the two disagree, CLAUDE.md wins and this file should be fixed.

## Values

In order:

1. **Safety.** No crashes, no undefined behavior across the C boundary, no data races, and nothing that can block the render thread and cause a dropout. A library crash takes the host app down with it.
2. **API friendliness.** It feels like a Swift library, not a wrapper: documented, idiomatic, and hard to misuse. The type system enforces threading and ownership, so mistakes are compile errors rather than notes in a doc comment.
3. **Completeness.** Cover what libopenmpt can do that a player or visualizer would want: metadata, pattern data, subsongs, render parameters and controls, and live state, for every format libopenmpt plays.
4. **Accuracy.** What we report matches what the listener hears: state is latency-compensated and tick-accurate, and data crosses the boundary unchanged. Never round, guess or invent a value the engine didn't give.
5. **Performance.** The render callback has a hard deadline, and the UI polls state every frame. Both should cost almost nothing.

When two conflict, the earlier one wins: a complete API that can crash is worse than a smaller safe one.

## Solving problems

Solve the problem: not less than the problem, and not more. Don't generalize for a second case that doesn't exist yet (two concrete uses before extracting a helper).

Work at the highest level possible, but not higher. Use libopenmpt's C API where it suffices; patch libopenmpt only for what the API can't give (as with voice state). Use `AVAudioSourceNode`, not a hand-built audio unit.

Don't show off. If the code reads like kindergarten code, good.

## Layer

OpenMPTKit is the bottom of the cake. It depends on libopenmpt, Foundation, Synchronization and Apple's audio frameworks, and nothing else.

- No UI, no app concepts (playlists, persistence, files the user picked), no third-party packages.
- Anything app-shaped belongs in Sequence93. If the app needs a convenience, ask whether it's about trackers or about the app; only the first belongs here.
- The library, `mptinfo` and tests build on Linux. Keep Apple-only code behind `#if canImport(AVFoundation)` and keep that set small.

## Public API

The API is the product. It should feel like a Swift library that happens to use libopenmpt, not a thin wrapper over a C API. A caller who has never read `libopenmpt.h` should find it natural.

- Model the domain in Swift terms. Name things for what they are to a Swift programmer (`info.orders`, `player.state`), not for the C function behind them: no `get_` prefixes, no `openmpt_` names, no string keys.
- Turn C conventions into Swift ones. Sentinel values become optionals or enums (a repeat count of -1 is `.forever`, not `-1`); out-parameters become return values; error codes become thrown errors; string-keyed `ctl`s become typed properties or enums; seconds become `Duration` or `TimeInterval` as the context suggests.
- Use the standard library's shapes: properties for cheap reads, methods for work, collections callers can iterate, `AsyncStream` for events, failable or throwing initializers for construction.
- Conform to the standard protocols where they make sense (`Sendable`, `Hashable`, `CustomStringConvertible`, `Identifiable`), so values drop into SwiftUI and collections without glue.
- The thin wrapper is an implementation detail. It lives in internal code; the public layer above it is designed, not transcribed.


- Follow Apple's Swift API Design Guidelines. Every public symbol gets a doc comment that says what it does, what it costs if that's surprising, and which thread may call it.
- `private` or internal by default. Completeness means covering libopenmpt's useful surface, not exposing our internals: each public piece is the smallest design that does its job.
- Let types carry the threading contract. `Sendable` types are safe anywhere; non-`Sendable` types (`Module`, `Renderer`) are single-owner, and ownership moves with `sending`. Misuse should be a compile error, not a doc comment.
- Return Swift types: structs, enums, `String`, `Data`. No C types, `OpaquePointer`s or libopenmpt constants in public signatures.
- Enums with associated values over integer codes and string keys. Map libopenmpt's codes and `ctl` strings at the boundary.
- Errors are typed and conform to `LocalizedError`. Carry libopenmpt's message when it gives one.
- Prefer immutable value types for everything a caller reads (`PlaybackState`, `VoiceState`, `ChannelVU`). A snapshot is a struct, never a view onto live engine memory.

## Meanings, not words

The engine exposes what things mean, not how to say them.

- Decode format-specific data into semantic Swift types. A pattern effect is an enum case such as `.portamentoUp(speed:)` or `.volumeSlide(up:down:)`, decoded from the raw command for the module's format. This also hides that the same letter means different things in MOD/XM and S3M/IT.
- Keep raw tracker notation (`E1x`, `Axy`) available as a separate, untranslated `String`. It's notation, not language.
- If the library ships human-readable names, they're `LocalizedStringResource` values (for example `var localizedName: LocalizedStringResource`), built with `bundle: .module` from a String Catalog (`Localizable.xcstrings`) in the package, with `defaultLocalization: "en"` in `Package.swift`. They resolve in the user's locale when displayed, and SwiftUI `Text` takes them directly. The app can use them as they are or override them in its own catalog.
- Never build user-facing sentences by concatenating strings in the library.

## Bridging to C and C++

- Every libopenmpt call goes through one internal Swift wrapper, which the public API is built on rather than exposes. Keep unsafe code in the smallest scope that works: `withUnsafeBytes` and friends around the call, not around the function.
- Free what libopenmpt hands back (`openmpt_free_string`) on the same path that reads it, including error paths.
- `Module` owns its `openmpt_module` and destroys it in `deinit`. No other type holds a raw handle it doesn't own.
- Changes to libopenmpt go in a patch under `patches/`, never as edits to `Sources/Clibopenmpt/` (see CLAUDE.md). Keep changes to upstream files to declarations and thin wrappers; put new C++ in new files. The C side stays dumb: copy plain data into flat structs, and do the interpreting in Swift.

## Threading

The model is NetNewsWire's: one obvious owner for everything, and concurrency that never leaks past an object's boundary. Callers of `Player` see plain synchronous calls that return immediately; they never see a queue, a lock or a thread.

There are exactly three kinds of code here:

- **Single-owner** (`Module`, `Renderer`): not `Sendable`, called from one isolation domain at a time. No locks; the compiler enforces ownership.
- **Shared, read-mostly** (`ModuleInfo`): owns a private module instance behind a `Mutex`. Short critical sections, no callbacks while holding it.
- **Real-time** (`Player`, `Realtime.swift`): the render callback must not block, allocate, take a contended lock, log, or run consumer code. Control calls enqueue commands; the render thread drains them with a try-lock and publishes per-tick snapshots that readers pick up without stopping it. Events leave through an `AsyncStream`, never a callback on the render thread.

Rules that follow:

- Locks, atomics and `@unchecked Sendable` live only in the real-time path and `ModuleInfo`. Each `@unchecked Sendable` has a comment stating the invariant that makes it safe.
- Preallocate in `init`: fixed-capacity queues and rings sized up front. If something might need to grow on the render thread, redesign it.
- Don't add actors, tasks or dispatch queues to the library. The host app decides where its code runs; we give it `Sendable` values and an `AsyncStream`.
- If a feature can't fit these rules without blocking the render thread, rethink the feature.

## Swift

- Swift 6 language mode, strict concurrency, warnings as errors.
- Small functions. A one-liner is fine when its name says more than its body.
- Use generics sparingly. Reach for them when they remove real duplication or enforce an invariant (`FixedQueue<Element>: ~Copyable`), not to look general.
- `let` over `var`. `if let x` and `guard let x`, not `if let x = x`.
- Put the `else` body of a `guard` on its own line:

  ```swift
  guard let ptr else {
      throw OpenMPTError.loadFailed("unknown error (code \(errorCode))")
  }
  ```

- No force-unwrapping outside tests. Use `precondition` for API misuse that must stop a release build, and `assert` for checks only debug builds should pay for. Give both a message, since the caller is reading it in someone else's crash log.
- Don't extend Foundation or AVFoundation types publicly. A library that adds methods to `Data` changes its host app's dialect.
- Import only what the file uses.
- Four-space indentation (see "Where we differ").

## Organizing code

### Inside a file

One primary type per file, named for the type, except for small types that exist only to serve it. Extensions on someone else's type go in `Type+Topic.swift`.

Order within a type:

1. Stored properties
2. Initializers and `deinit`
3. Public API, grouped with `// MARK: - Section`
4. Internal API

Then, after the type, one extension per protocol conformance headed `// MARK: - ProtocolName`, and a `private extension` headed `// MARK: - Private` for helpers.

### Across files

A file per concept the reader looks for: the player, the render core, the snapshot types, the module handle. When a file holds several concepts with clean seams between them, split it.

## Composition

- Mark every class `final`. Never design a class to be subclassed.
- No delegates or callbacks into consumer code from the engine; consumers pull state or read an `AsyncStream`.
- Default implementations in protocol extensions are discouraged; they turn into inheritance by another name.
- Prefer several small types to one large one, but split only along a real seam.
- A little repetition beats a clever abstraction.

## Cleanliness

- No warnings in Swift code, ever. Fix them; don't suppress them. The vendored C++ is upstream's.
- No console output from the library. libopenmpt's log callback stays silent. Report problems through errors and return values; use `os.Logger` at `.debug` only off the render thread. The CLI tools (`mptinfo`, `mptplay`) print because stdout is their output.
- Don't commit build products, local settings, or module files other than libopenmpt's BSD-licensed test files.

## Testing

- Write tests for the binding layer, always when fixing a bug: marshalling, error paths, lifetimes, and the real-time machinery (tick splitting, snapshot timing, events). Don't re-test libopenmpt's parsing or mixing.
- Generate fixtures in code. Test on Linux too; CI runs both.
- Passing tests don't prove a bug is fixed. Timing bugs especially may need a listen; say so in the PR.

## Profiling

Use Instruments to find where the time actually goes rather than guessing. Before a release, run Allocations and Audio System Trace against `mptplay` or the app to confirm the render thread doesn't allocate or block, and check for leaks around `Module` and `Player` lifetimes.

## Version control

Start every commit subject with an imperative verb: "Add", "Fix", "Move", not "Added" or "Adding".

## Docs

Write down decisions that took thought in `docs/design.md`; tracker vocabulary goes in `docs/tracker-primer.md`. Each patch's header comment says what it changes and why.

## Where we differ from NetNewsWire

| NetNewsWire | Us | Why |
| --- | --- | --- |
| Almost everything on the main thread | No main-thread assumptions; `Sendable` and single-owner types, with the host choosing where to run | A library doesn't own the main actor, and the render thread is never main. |
| Locks almost entirely unused | `Mutex`, atomics and a try-lock in the real-time path and `ModuleInfo` | A render callback can't hop queues or wait for a callback. |
| Background work calls back on the main queue | No callbacks; state is pulled, events are an `AsyncStream` | The render thread must never run consumer code. |
| Force-unwrapping allowed sparingly | No force-unwrapping outside tests; `precondition` with a message instead | One rule is easier to follow than "sparingly", and crashes in a library are someone else's. |
| Tabs | Four spaces | The repo already uses spaces; switching would touch every line for no gain. |
| Values: no data loss, no crashes, no bugs, performance, productivity | Safety, API friendliness, completeness, accuracy, performance | A library is judged by its callers: how safe and pleasant it is to use, and how much of the engine it faithfully exposes. |
