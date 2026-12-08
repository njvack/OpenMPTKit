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

`OpenMPTKit.Module` wraps an `openmpt_module *` and owns its lifetime. The
class is `@unchecked Sendable` so the underlying handle can be captured by an
audio render block.

```swift
import OpenMPTKit

let module = try Module(url: URL(filePath: "song.mod"))
print(module.title, module.typeLong, module.numChannels)

// Render 1024 stereo frames at 48 kHz into pre-allocated buffers.
let frames = module.renderStereo(
    sampleRate: 48_000,
    frameCount: 1024,
    left: leftBuffer,
    right: rightBuffer
)
```

Currently exposed:

- **Metadata** — `title`, `artist`, `type`, `typeLong`, `tracker`, `date`,
  `message`.
- **Counts** — channels, orders, patterns, instruments, samples, subsongs.
- **Named lists** — `sampleNames`, `instrumentNames`, `subsongNames`,
  `patternName(_:)`.
- **Pattern data** — `cellRaw`, `cellFormatted` (per-field and whole-cell),
  `cellHighlight` for OpenMPT-style colouring.
- **Live state** — `currentOrder`, `currentPattern`, `currentRow`,
  `currentSpeed`, `currentTempo`, `currentPlayingChannels`, `estimatedBPM`.
- **Playback** — `durationSeconds`, `positionSeconds`, `seek(toSeconds:)`,
  `setRepeatCount(_:)`, `renderStereo(...)`.

Not yet wrapped (just call the C API directly through `Clibopenmpt` if you
need them): tuning controls (`openmpt_module_set_render_param`,
`openmpt_module_ctl_set_*`), order-row seeking, per-channel VU meters,
subsong selection.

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

Plays the module to the default output device via `AVAudioEngine` +
`AVAudioSourceNode`. Stops automatically at end-of-song. Ctrl-C to interrupt.

## Caveats

- libopenmpt's C API does not expose per-channel synthesis state (current
  period, sample position, envelope phase, etc.) beyond VU meters. If
  visualization-grade introspection is needed, the plan in
  `VENDORED_LIBOPENMPT_IDEAS.md` ("Patching for synthesis-state inspection")
  describes the small fork required.
- Per-tracker quirk selection is auto-detected from the file and cannot be
  overridden — which is almost always what you want.
- macOS 15+ / Swift 6.0+ only (matches the rest of SwiftMod).
