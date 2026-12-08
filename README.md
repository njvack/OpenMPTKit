# OpenMPTKit

A Swift wrapper around a vendored copy of [libopenmpt](https://lib.openmpt.org/),
the OpenMPT tracker engine extracted as a library. Plays MOD, S3M, XM, IT, MTM,
FC and ~30 other formats with the same correctness OpenMPT itself ships.

This package is the "play my collection well" half of SwiftMod. The hand-rolled
[`SwiftModCore`](../SwiftMod) engine in the sibling `src/SwiftMod/` package
stays the learning project; OpenMPTKit is what the actual app uses for
playback. See [`../../VENDORED_LIBOPENMPT_IDEAS.md`](../../VENDORED_LIBOPENMPT_IDEAS.md)
for the design rationale.

## Layout

```
src/OpenMPTKit/
  Package.swift
  Sources/
    Clibopenmpt/       Vendored libopenmpt C++ source + C API headers
      swift/           module.modulemap exposing libopenmpt.h to Swift
    OpenMPTKit/        Swift wrapper (Module type)
    mptinfo/           CLI: dump module metadata
    mptplay/           CLI: play a module via AVAudioEngine
  Tests/OpenMPTKitTests/
  patches/             Local patches applied to the vendored source
```

`Clibopenmpt` is compiled from source as a SwiftPM C++ target
(`cxxLanguageStandard: .cxx17`, links against `libc++`). The DMO plugin
directory and a handful of unrelated tool files are excluded via
`Package.swift`; everything else compiles as-is.

## Vendored libopenmpt

- Version: see `patches/UPSTREAM` (also `Sources/Clibopenmpt/libopenmpt/libopenmpt_version.h`).
- License: BSD — see `LICENSE`.
- The source is libopenmpt's makefile release tarball
  (`libopenmpt-VERSION+release.makefile.tar.gz`), unmodified apart from
  `patches/`. `Sources/Clibopenmpt/swift/` is ours.
- To update, run `scripts/update-libopenmpt.sh VERSION [SHA256]`. It
  downloads the tarball, replaces the vendored source (keeping `swift/`),
  commits the pristine drop, applies `patches/*.patch` in a second commit,
  then runs `swift build` and `swift test`.

### Patches

- `patches/01-pluginmanager-dmo-guard.patch` — wraps the DMO plugin table
  entries in `PluginManager.cpp` with `#if defined(MPT_WITH_DMO)` so the
  table doesn't reference factory functions that aren't built on macOS.
- `patches/02-voice-state.patch` — adds `libopenmpt_voice_state.h`:
  `openmpt_module_get_voice_states()` copies each mixer voice
  (`CSoundFile::m_PlayState.Chn[]`) into a flat struct, plus
  `openmpt_module_get_pitch_mode()` and `openmpt_module_get_max_voices()`.
  The implementation is a new file, `libopenmpt_voice_state.cpp`; existing
  upstream files only gain declarations (`libopenmpt_impl.hpp`) and three C
  wrappers (`libopenmpt_c.cpp`). Nothing under `soundlib/` changes, so it
  should survive upstream updates with at most a rebase of those two hunks.

## Building

```
swift build
swift test
```

First clean build of `Clibopenmpt` takes ~30–90s; incremental builds reuse
the cached `.o` files.

The library, `mptinfo` and the tests also build on Linux (Swift 6.2+);
`mptplay` needs AVFoundation and is only built on Apple platforms. The tests
generate their own small MOD (`Tests/OpenMPTKitTests/Fixtures.swift`), so a
fresh clone needs no sample files.

CI (`.github/workflows/ci.yml`) builds and tests on macOS and Linux for every
push and pull request. The manual **Update libopenmpt** workflow runs
`scripts/update-libopenmpt.sh` for a given version and opens a pull request.

## Swift API

The API is built so that Swift 6 strict concurrency makes misuse a compile
error. Three layers:

| Type | Sendable | Use it for |
| --- | --- | --- |
| `Player` | yes | Real-time playback through `AVAudioEngine`; control and state from any thread or actor. |
| `ModuleInfo` | yes | Metadata, names, order list and pattern data, from anywhere. |
| `Renderer` / `Module` | no | Single-owner rendering for offline export, AUv3 hosts and tests. |

### Playback

```swift
import AVFoundation
import OpenMPTKit

let player = try Player(url: songURL)   // owns its own libopenmpt instances
let engine = AVAudioEngine()            // you own the engine and the graph
player.attach(to: engine)               // or engine.attach(player.makeSourceNode())
try engine.start()

player.seek(order: 3)                   // queued; applied on the next render callback
player.setControl(.emulateAmiga(true))
player.pause()
```

How it works:

- Control calls enqueue a command; the render callback drains the queue
  with a try-lock, so the audio thread never blocks or allocates.
- The render callback renders in slices (`sliceFrames`, default 256) and
  stores a host-time-stamped `PlaybackState` after each slice.
- `player.state(atMediaTime:)` / `state(atHostTime:)` return the snapshot
  that is *audible* at that time, compensating for the output's presentation
  latency. `player.state` means now.
- History is sized from the output's reported latency (re-read it with
  `updatePresentationLatency(from:)` after route changes) plus one render
  callback. Reported latencies can be wrong, especially over Bluetooth;
  `setLatencyAdjustment(_:)` adds a user A/V-sync calibration.
- `player.events()` is an `AsyncStream` of row changes and end of song, as
  they become audible, delivered off the audio thread.

```swift
// In a display-link or TimelineView tick:
let s = player.state(atMediaTime: link.targetTimestamp)
drawPattern(order: s.order, row: s.row, vu: s.channelVU)

// Or react to rows:
for await case let .row(order, pattern, row) in player.events() { … }
```

### Voice state

Each `PlaybackState` carries `voices: [VoiceState]`: one per pattern
channel, in order, then any active NNA background voices (whose `channel`
is the pattern channel that spawned them). Fields are format-neutral:
sample and instrument, `position` / `increment` in sample frames,
`frequency` in Hz, loop points, volumes, panning, envelope positions and
flags (loop, ping-pong, sustain, backwards, OPL, key-off, ...). `period` is
the raw tracker period; read it via `ModuleInfo.pitchMode` (`.amigaPeriods`
for MOD/S3M-style files, `.linearPeriods`, `.frequencies`). For an
Amiga-style view, `3_546_895 / frequency` gives the PAL Paula period for any
format.

Capture costs one small copy per slice. Limit or disable it with
`Player(url:backgroundVoices:)` (`nil` turns it off).

### Module info

```swift
let info = player.info                  // or try ModuleInfo(url:)
print(info.title, info.typeLong, info.numChannels)
let cells = info.rowFormatted(pattern: 0, row: 0)
```

### Low level

`Renderer(module:sampleRate:)` takes a `Module` as `sending`, so after the
hand-off the compiler rejects any other use of that module. Call
`render(left:right:frameCount:)` from whichever single thread owns it.

`Module` exposes metadata, pattern data, seeking (`seek(toSeconds:)`,
`seek(order:row:)`), subsongs, render parameters (`setRenderParameter`) and
controls (`setControl`: Amiga resampler emulation, tempo and pitch factor).

## CLIs

### `mptinfo`

```
swift run mptinfo path/to/song.mod [more.mod ...]
```

Prints title, format, channel/order/pattern counts, instrument and sample
names, and any embedded message — one block per file.

### `mptplay`

```
swift run mptplay path/to/song.mod
```

Plays the module to the default output device via `Player` and prints each
row as it becomes audible. Stops automatically at end-of-song. Ctrl-C to
interrupt.

## Caveats

- Voice state comes from `patches/02-voice-state.patch`, not upstream
  libopenmpt. Sample *data* (waveforms) is not exposed yet.
- Per-tracker quirk selection is auto-detected from the file and cannot be
  overridden — which is almost always what you want.
- macOS 15+ / Swift 6.0+ only (matches the rest of SwiftMod).
