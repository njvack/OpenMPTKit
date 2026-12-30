# OpenMPTKit

Swift package wrapping a vendored, lightly patched libopenmpt. It's the playback engine for Sequence93 (github.com/njvack/Sequence93), which uses it as a local package at `../OpenMPTKit`. Read `README.md` for the API, `docs/design.md` for the why, and `docs/style-guide.md` for how we write code. Follow the style guide for new code without refactoring old code just to match.

Targets macOS 27+ / iOS 27+, Swift 6 language mode with strict concurrency. Warnings are errors in all Swift targets (`strictSwift` in `Package.swift`); the vendored C++ is exempt. The library, `mptinfo` and the tests also build on Linux; `mptplay` is Apple-only.

## Layout

```
Sources/Clibopenmpt/    Vendored libopenmpt source. Don't edit by hand (see below).
  swift/                Ours: module.modulemap for Swift
Sources/OpenMPTKit/     Swift API
  Player.swift          Sendable player: control, state and events
  AudioOutput.swift     Plays a Player: the task that keeps the system's queue filled
  Feeder.swift          What that task does: render ahead, carry out commands
  SampleBufferSink.swift  The system's queue (AVSampleBufferAudioRenderer)
  Interrupter.swift     Cuts that task's waiting short when there's a command
  RenderCore.swift      Renders and records: per-tick snapshots, events
  Looping.swift         What to do at the loop point: repeats and fade
  Looper.swift          Rendering side of Looping: counts loops, applies the fade
  PlaybackState.swift   PlaybackState, PlaybackEvent, ChannelVU
  VoiceState.swift      Per-voice mixer state (from the patch), PitchMode
  OPLRegisters.swift    Emulated AdLib chip's registers for a voice (from the patch)
  ModuleInfo.swift      Sendable read-only metadata and pattern data
  SampleData.swift      A sample's waveform and loop points (from the patch)
  PatternCell.swift     One decoded pattern cell
  Effect.swift          What pattern effects do, independent of format
  EffectDecoder.swift   libopenmpt's commands and parameters to Effect, per format
  OutputHistory.swift   Recent output for scopes: what was rendered, by frame
  LibOpenMPT.swift      Version, credits and license of the vendored library
  SongTimeline.swift    Played rows in order with start times (from the patch)
  Module.swift          Non-Sendable libopenmpt handle
  Renderer.swift        Single-owner offline rendering
Sources/mptinfo/        CLI: print metadata
Sources/mptplay/        CLI: play a file, print rows as they're heard
Tests/OpenMPTKitTests/  Swift Testing
patches/                Local patches to libopenmpt, applied in order
scripts/                update-libopenmpt.sh
docs/                   design.md, tracker-primer.md, style-guide.md
```

## Build and test

```
swift build
swift test
```

The first clean build compiles libopenmpt (30–90 s). CI runs both on macOS and Linux for every push and PR.

## Working on the vendored libopenmpt

- Never edit `Sources/Clibopenmpt/` directly except `swift/`. Changes go in a patch under `patches/`, so `scripts/update-libopenmpt.sh` can re-apply them on the next release.
- To change an existing patch: edit the vendored files, then regenerate the patch with `git diff` against the pristine-drop commit, and keep the patch's header comment describing what it does and why.
- Keep upstream files' changes minimal (declarations and thin wrappers); put new code in new files, as `02-voice-state.patch` does with `libopenmpt_voice_state.cpp`. That's what keeps rebases cheap.
- Upstream won't take these patches; the OpenMPT team keeps the C API narrow on purpose.
- To update libopenmpt: `scripts/update-libopenmpt.sh VERSION [SHA256]`, or the manual "Update libopenmpt" workflow, which opens a PR.

## Concurrency rules

- A libopenmpt module is not thread-safe. Every call on a given `openmpt_module` (render, seek, voice state, ctl) must come from one thread at a time.
- `Module` and `Renderer` are deliberately not `Sendable`; `Renderer` takes its `Module` as `sending`. Keep it that way so misuse is a compile error.
- Nothing of ours runs on a real-time thread. The output's task renders ahead; `Player` control calls enqueue commands and wake it.
- `ModuleInfo` owns its own module instance behind a `Mutex`, so it's `Sendable`. Don't share that instance with a renderer.

## Testing

- Swift Testing (`import Testing`, `@Test`, `#expect`), not XCTest.
- Test the binding layer: marshalling, error propagation, lifetimes, the playback machinery (tick splitting, snapshot timing, events, rendering ahead). Don't re-test libopenmpt's parsing or mixing.
- Fixtures are generated in code (`Tests/OpenMPTKitTests/Fixtures.swift` builds a small 4-channel MOD), so a fresh clone needs no sample files.
- If a test needs a real S3M/XM/IT/MPTM file, use the BSD-licensed modules libopenmpt ships in `Sources/Clibopenmpt/test/` (`test.mod`, `test.s3m`, `test.xm`, `test.mptm`), located via `#filePath`.
- Don't commit other module files. This repo is public and most scene modules have no license.
- Force-unwrapping is fine in tests where a crash is a valid failure.

## Swift style

- `let` over `var`; structs over classes for data types; enums with associated values over integer codes.
- `Sendable` on everything that crosses threads; no `@unchecked Sendable` without a comment explaining the invariant.
- No force-unwrapping outside tests. `guard` for early exits.
- No premature abstraction: two concrete uses before extracting a helper.
- Follow Apple's Swift API Design Guidelines. Public API gets doc comments.
