# Style guide

How we write code for OpenMPTKit, a UI-less library that does real-time audio over a C++ engine. Many of the ideas come from [NetNewsWire](https://github.com/Ranchero-Software/NetNewsWire)'s [coding guidelines](https://github.com/Ranchero-Software/NetNewsWire/blob/main/Technotes/CodingGuidelines.md) and Brent Simmons' writing on its architecture.

This file records our choices, not general Swift advice. CLAUDE.md has the hard rules (targets, layout, patch workflow, concurrency invariants, testing); where the two disagree, CLAUDE.md wins and this file should be fixed. Sequence93 has its own guide on the same base; keep the shared parts in step.

## Values

In order:

1. Safety: No crashes, no undefined behavior across the C boundary, no data races, and nothing that can block the render thread and cause a dropout. A library crash takes the host app down with it.
2. API friendliness: It feels like a Swift library, not a wrapper: documented, idiomatic, and hard to misuse. The type system enforces threading and ownership, so mistakes are compile errors rather than notes in a doc comment.
3. Completeness: Cover what libopenmpt can do that a player or visualizer would want: metadata, pattern data, subsongs, render parameters and controls, and live state, for every format libopenmpt plays.
4. Accuracy: What we report matches what the listener hears: state is latency-compensated and tick-accurate, and data crosses the boundary unchanged. Don't round, guess or invent values the engine didn't give.
5. Performance: The render callback has a hard deadline, and the UI polls state every frame. Both should cost almost nothing.

When two conflict, the earlier one wins: a complete API that can crash is worse than a smaller safe one.

## Approach

- Solve the problem, not less and not more. Don't build for a second case that doesn't exist yet.
- Use libopenmpt's C API where it suffices; patch libopenmpt only for what the API can't give (as with voice state).
- Don't show off. Kindergarten code is good code.

## Layer

- OpenMPTKit is the bottom layer. It depends on libopenmpt, Foundation, Synchronization and Apple's audio frameworks, and nothing else.
- No UI, no app concepts (playlists, persistence, files the user picked), no third-party packages. If the app wants a convenience, it belongs here only if it's about trackers rather than the app.
- Keep Apple-only code behind `#if canImport(AVFoundation)`, and keep that set small, so the rest builds on Linux.

## Public API

The API should feel like a Swift library that happens to use libopenmpt, not a wrapper over a C API. A caller who has never read `libopenmpt.h` should find it natural. That said, if someone does know both libopenmpt and Swift, they should feel right at home.

- Name things for what they are (`info.orders`, `player.state`), not for the C function behind them: no `get_` prefixes, `openmpt_` names or string keys.
- Translate C conventions at the boundary: sentinels become optionals or enums (a repeat count of -1 is `.forever`), out-parameters become return values, error codes become thrown `LocalizedError`s carrying libopenmpt's message, string-keyed `ctl`s become typed properties or enums.
- Public signatures use Swift types only. No C types, `OpaquePointer`s or libopenmpt constants.
- Use properties for cheap reads, methods for work, `AsyncStream` for events.
- Conform to `Sendable`, `Hashable`, `CustomStringConvertible` and `Identifiable` where they make sense, so values drop into SwiftUI and collections without glue.
- Types carry the threading contract: `Sendable` types are safe anywhere; non-`Sendable` types (`Module`, `Renderer`) are single-owner and move with `sending`.
- Every public symbol's doc comment says which thread may call it, and what it costs if that's surprising.
- Completeness means covering libopenmpt's useful surface, not exposing our internals. Each public piece is the smallest design that does its job; the internal wrapper stays internal.

## Values and copying

- Snapshots and anything a caller reads (`PlaybackState`, `VoiceState`, `ChannelVU`) are structs with all-`let` fields, copied out of the engine, never views onto live engine memory.
- Small domain values (a note, a cell, an effect) are structs with `let` fields.
- Things with identity and a lifetime (`Module`, `Player`) are classes.
- Building a value in a local `var` before sharing it is fine. Change values you own in place (`mutating`, `inout`) rather than copy-modify-reassign.
- _Off_ the render thread, don't contort code to avoid copies unless Instruments shows a cost.
- _On_ the render thread, copies matter: writing to a shared copy-on-write collection allocates. Preallocate, mutate only storage nobody else shares, and use `~Copyable` types so accidental copies don't compile.

## Meanings, not words

- Decode format-specific data into semantic Swift types. A pattern effect is an enum case such as `.portamentoUp(speed:)` or `.volumeSlide(up:down:)`, decoded for the module's format, which hides that the same letter means different things in MOD/XM and S3M/IT.
- Keep raw tracker notation (`E1x`, `Axy`) available as a separate, untranslated `String`.
- Human-readable names the library ships are `LocalizedStringResource` values built with `bundle: .module` from a String Catalog in the package (`defaultLocalization: "en"`). The app can use them or override them in its own catalog.
- Never build user-facing sentences by concatenating strings in the library.

## Bridging to C and C++

- All libopenmpt calls go through internal Swift wrappers. Keep unsafe code to the smallest scope: `withUnsafeBytes` and friends around the call, not around the function.
- Free what libopenmpt hands back (`openmpt_free_string`) on the same path that reads it, including error paths.
- `Module` owns its `openmpt_module` and destroys it in `deinit`. No other type holds a raw handle it doesn't own.
- In patches, the C side stays dumb: copy plain data into flat structs and do the interpreting in Swift.

## Threading

One obvious owner for everything, and concurrency that never leaks past an object's boundary. Callers of `Player` see synchronous calls that return immediately; they never see a queue, lock or thread.

There are exactly three kinds of code:

- **Single-owner** (`Module`, `Renderer`): not `Sendable`, no locks; the compiler enforces ownership.
- **Shared, read-mostly** (`ModuleInfo`): a private module instance behind a `Mutex`. Short critical sections, no callbacks while holding it.
- **Real-time** (`Player`, `Realtime.swift`): the render callback doesn't block, allocate, take a contended lock, log, or run consumer code. Commands go in through a queue drained with a try-lock; state comes out as per-tick snapshots; events leave through an `AsyncStream`.

Rules that follow:

- Locks, atomics and `@unchecked Sendable` appear only in the real-time path and `ModuleInfo`.
- Preallocate in `init`. If something might need to grow on the render thread, redesign it.
- No actors, tasks or dispatch queues in the library. The host app decides where its code runs.
- No delegates or callbacks into consumer code; consumers pull state or read a stream.
- If a feature can't fit these rules without blocking the render thread, rethink the feature.

## Swift

- `private` or internal by default.
- Generics only when they remove real duplication or enforce an invariant (`FixedQueue<Element>: ~Copyable`).
- `precondition` (with a message) for API misuse that must stop a release build; `assert` for debug-only checks. The message is what the caller sees in a crash log.
- Don't extend Foundation or AVFoundation types publicly; that changes the host app's dialect.
- Put a `guard`'s `else` body on its own line.
- Four-space indentation.

## Organizing code

- One primary type per file, named for it, plus small types that exist only to serve it. Extensions on others' types go in `Type+Topic.swift`.
- In a type: stored properties, then initializers and `deinit`, then public API grouped with `// MARK: - Section`, then internal API.
- After the type: one extension per protocol conformance headed `// MARK: - ProtocolName`, then a `private extension` headed `// MARK: - Private`.
- When a file holds several concepts with clean seams between them, split it.

## Composition

- Every class is `final`.
- Avoid default implementations in protocol extensions; they become inheritance by another name.
- Several small types over one large one, but only along a real seam.
- A little repetition beats a clever abstraction.

## Cleanliness

- No console output from the library; libopenmpt's log callback stays silent. Report problems through errors. `os.Logger` at `.debug` only, and never on the render thread. The CLI tools print because stdout is their output.
- Don't commit build products, local settings, or module files other than libopenmpt's BSD-licensed test files.

## Testing and profiling

- Always add a test when fixing a bug.
- Passing tests don't prove a bug is fixed. Timing bugs may need a listen; say so in the PR.
- Before a release, run Allocations and Audio System Trace against playback to confirm the render thread doesn't allocate or block, and check for leaks around `Module` and `Player` lifetimes.

## Version control and docs

- Commit subjects start with an imperative verb ("Add", "Fix").
- Decisions that took thought go in `docs/design.md`; tracker vocabulary in `docs/tracker-primer.md`. Each patch's header comment says what it changes and why.
