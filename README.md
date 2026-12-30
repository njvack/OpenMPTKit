# OpenMPTKit

A Swift wrapper around a vendored copy of [libopenmpt](https://lib.openmpt.org/),
the OpenMPT tracker engine extracted as a library. Plays MOD, S3M, XM, IT, MTM,
FC and ~30 other formats with the same correctness OpenMPT itself ships.

It is the playback engine for [Sequence93](https://github.com/njvack/Sequence93),
and adds what libopenmpt's C API leaves out for visualization: per-voice mixer
state, tick timing, the played row order and sample waveforms, via small local
patches.

Docs:

- [`docs/design.md`](docs/design.md) — why libopenmpt, how it's vendored, what
  the C API offers, and how the voice-state patch works
- [`docs/tracker-primer.md`](docs/tracker-primer.md) — orders, patterns, ticks,
  periods, voices: the vocabulary behind `PlaybackState` and `VoiceState`
- [`docs/style-guide.md`](docs/style-guide.md) — how we write code

## Layout

```
Package.swift
Sources/
  Clibopenmpt/         Vendored libopenmpt C++ source + C API headers
    swift/             module.modulemap exposing libopenmpt.h to Swift
  OpenMPTKit/          Swift wrapper (Player, ModuleInfo, Renderer, Module)
  mptinfo/             CLI: dump module metadata
  mptplay/             CLI: play a module
Tests/OpenMPTKitTests/
patches/               Local patches applied to the vendored source
scripts/               update-libopenmpt.sh
docs/                  Design notes and tracker primer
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
- `patches/02-voice-state.patch` — adds `libopenmpt_voice_state.h`: `openmpt_module_get_voice_states()` copies each mixer voice (`CSoundFile::m_PlayState.Chn[]`) into a flat struct, plus `openmpt_module_get_pitch_mode()`, `openmpt_module_get_max_voices()` and `openmpt_module_get_tick_state()` (frames left in the current tick, frames per tick, tick, ticks per row, fade-out flag). The implementation is a new file, `libopenmpt_voice_state.cpp`; existing upstream files only gain declarations (`libopenmpt_impl.hpp`), four C wrappers (`libopenmpt_c.cpp`) and one read-only accessor in `soundlib/PlayState.h` (`RemainingTickSamples()`), so it should survive upstream updates with at most a rebase of those hunks.

- `patches/03-song-timeline.patch` — adds `libopenmpt_song_timeline.h`: `openmpt_module_get_timeline()` returns every played row of a sub-song in order with start times, plus the loop point and duration, from one pass of the sequencer libopenmpt already uses for song length (`CSoundFile::GetLength`). Upstream files gain a row callback in `GetLengthTarget` (`soundlib/Sndfile.h`), one call to it in `soundlib/Snd_fx.cpp`, a declaration and two C wrappers; the implementation is the new `libopenmpt_song_timeline.cpp`.

- `patches/04-sample-data.patch` — adds `libopenmpt_sample_data.h`: a sample's length, loop points and rate, and its waveform as floats.
- `patches/05-channel-mute.patch` — adds `libopenmpt_channel_mute.h`: `openmpt_module_set_channel_mute()` silences a channel in the mixer without skipping its effects. Changes one upstream line, in `CSoundFile::PatternLoop`.
- `patches/06-format-traits.patch` — adds `libopenmpt_format_traits.h`: the internal module type, which decides how effect parameters are read.
- `patches/07-opl-registers.patch` — adds the emulated OPL3 chip's registers to each AdLib voice's state. Class `OPL` (`soundlib/OPL.h`) remembers what it writes, because the chip can't be read back.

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
error. The layers:

| Type | Sendable | Use it for |
| --- | --- | --- |
| `Player` | yes | Playback on an `AudioOutput`; control and state from any thread or actor. |
| `AudioOutput` | yes | Queues a player's audio with the system. Keep one, and give it each song's player. |
| `ModuleInfo` | yes | Metadata, names, order list and pattern data, from anywhere. |
| `Renderer` / `Module` | no | Single-owner rendering for offline export, AUv3 hosts and tests. |

### Playback

```swift
import OpenMPTKit

let player = try Player(url: songURL)   // owns its own libopenmpt instances
let output = AudioOutput()              // keep it; it plays one player at a time
output.setPlayer(player)
player.resume()

player.seek(order: 3)                   // heard as soon as the output can
player.setControl(.emulateAmiga(true))
player.setLooping(.repeats(1, fadeOut: 8))  // go around once more, then fade
player.pause()
```

Three consumers, three mechanisms:

- **Audio** is rendered by the output's own task, ahead of what is heard, and queued with the system's `AVSampleBufferAudioRenderer`, which decides how much it wants. AirPlay can stream that ahead of time, so pausing and seeking don't have to wait for the speaker. Control calls wake the task and return right away.
- **UI** polls `player.state` whenever it draws. It is the state that is *audible now*, going by the system player's own clock.
- **App logic** reads `player.events`, an `AsyncStream<PlaybackEvent>`: `.started`, `.paused`, `.resumed`, `.stopped`, `.seeked`, `.row(order:pattern:row:)`, `.subsongChanged`, `.ended`. Events arrive when they become audible, in order, and are never dropped, even if nobody polls `state`. Each read of `events` is a new subscription.

Under the hood the renderer splits its buffer at libopenmpt tick boundaries (which doesn't change the audio; a test checks it's bit-identical) and stores one snapshot per tick. `state` picks the snapshot audible now and extrapolates the playhead (`positionSeconds`, `tickProgress`, voice sample positions) within the tick.

Pausing stops the clock. A seek drops what is queued and starts again. A change to the sound (a render parameter, a muted channel, looping) goes back to the next row that is at least 0.1 seconds away and renders the queue again from there. See `docs/design.md`.

```swift
// In a display-link or TimelineView tick:
let s = player.state
drawPattern(order: s.order, row: s.row, tick: s.tick, vu: s.channelVU)

// App logic:
for await event in player.events {
    if case .ended = event { showNextSong() }
}
```

`player.setMutedChannels([0, 3])` silences channels while the song plays on underneath; to solo one, mute the rest.

`player.recentOutput(frames: 1024)` returns the last audio heard as left and right floats, for an oscilloscope or a spectrum. It uses the same timing as `state`, so the two line up.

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
format. For AdLib instruments, `opl` holds the registers of the emulated OPL3
chip.

Capture costs one small copy per tick. Limit or disable it with
`Player(url:backgroundVoices:)` (`nil` turns it off).

### Module info

```swift
let info = player.info                  // or try ModuleInfo(url:)
print(info.title, info.typeLong, info.numChannels)
let cells = info.rowFormatted(pattern: 0, row: 0)
```

`info.timeline()` returns a `SongTimeline`: every row in the order it plays, with start times and the loop point, after pattern breaks, jumps, loops and tempo changes. It's one sequencer pass without rendering (about a millisecond), so compute it once at load. Apps use it for scrolling pattern views, song length and repeat handling.

```swift
if let timeline = info.timeline() {
    let intro = timeline.rows[..<(timeline.loopStartIndex ?? 0)]
    let now = timeline.index(atSeconds: player.state.positionSeconds)
    let length = timeline.durationSeconds(looping: .repeats(1, fadeOut: 8))
}
```

`positionSeconds` counts from the start of the song and keeps going up when it loops; `player.seek(toSeconds:)` takes the same times, including ones in a repeat or the fade. `timeline.secondsInFirstPass(at:)` folds a time back into one trip through the song.

Some files hold several pieces of music. `info.numSubsongs` counts them, `info.timeline(subsong: 1)` measures one, and `player.selectSubsong(1)` goes to its start; the first is the default. A subsong that ends by running into another has no `loopStartIndex` and plays once, whatever `setLooping(_:)` says.

Pattern cells come decoded, so an app can show what an effect does without knowing each format's codes:

```swift
let cell = info.cell(pattern: 0, row: 4, channel: 2)
if case .volumeSlide(.down(let amount)) = cell.effect { … }  // A04 in a MOD, D04 in an S3M
```

The tracker's own notation is still there as text, from `cellFormatted` and `rowFormatted`. The package has no display names for effects; those belong to the app.

`info.sampleData(3)` copies out a sample's waveform and loop points. Frame numbers match `VoiceState.position`, so a playhead can be drawn straight onto it.

`info.rawMessage` is the song message, or empty; `info.message` falls back to the sample names. `info.orderEntries` tells patterns from skip and stop markers.

`Module.canLoad(url:)` checks a file by its content without loading it, and `Module(url:skipping: .samples)` loads quickly when only metadata is needed. `Module.supportedExtensions` lists the extensions libopenmpt can load (lower-case, no dot), for file-picker filters; `Module.isExtensionSupported(_:)` checks one, ignoring case.

### Low level

`Renderer(module:sampleRate:)` takes a `Module` as `sending`, so after the
hand-off the compiler rejects any other use of that module. Call
`render(left:right:frameCount:)` from whichever single thread owns it.

`Module` exposes metadata, pattern data, seeking (`seek(toSeconds:)`,
`seek(order:row:)`), subsongs, render parameters (`setRenderParameter`) and
controls (`setControl`: Amiga resampler emulation and model, tempo and pitch
factor, OPL volume).

`LibOpenMPT` has the version, credits and license text for an app's about box.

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

- Voice and tick state, the song timeline, sample waveforms, channel muting and
  effect decoding depend on `patches/`, not upstream libopenmpt.
- Per-tracker quirk selection is auto-detected from the file and cannot be
  overridden — which is almost always what you want.
- macOS 27+ / iOS 27+, Swift 6.4+ toolchain, Swift 6 language mode.
