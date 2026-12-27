# OpenMPTKit design

Why OpenMPTKit wraps libopenmpt the way it does, and what the libopenmpt C API can and can't give us. For the Swift API itself, see the [README](../README.md).

## Why libopenmpt

A tracker player that plays most files well across MOD, S3M, XM, IT, FC and the rest is a multi-year project. Parsing the formats is the easy 20%. The long tail is:

- Mixer quality: interpolation, anti-click, volume ramping.
- Bug-for-bug tracker quirks. ProTracker alone has dozens of "this effect behaves differently on tick 0, or with no parameter, or chained with that other effect" cases that real modules depend on.
- Impulse Tracker's own complexity: NNAs, envelopes, resonant filters, instrument vs. sample mode, compressed samples.
- Formats outside the MOD lineage entirely, like Future Composer.

libopenmpt is the OpenMPT playback engine extracted as a library. It's BSD-licensed, actively maintained, plays essentially everything, and has decades of quirk-fixing against a huge corpus. Cog, VLC's module plugin and most serious modern players use it.

Alternatives considered:

1. **libopenmpt** — best correctness, most active development. Chosen.
2. **libxmp** — lighter, broad format support, less obsessive about ProTracker bug-compatibility.
3. **libmikmod** — long lineage, slow development, accuracy behind libopenmpt.
4. **libmodplug** — libopenmpt's ancestor, essentially unmaintained.

A from-scratch pure-Swift engine (SwiftMod) was the original plan. It taught a lot about how trackers work, but it isn't used for playback.

## Vendoring

libopenmpt is vendored as source, from its makefile release tarball, and compiled by SwiftPM as a C++17 target (`Clibopenmpt`). Options considered:

- **Prebuilt xcframework** (what third-party wrappers such as OpenMPTSwift do): fast builds, but binaries in git or a hosting story, manual rebuilds per release, and no way to patch or step into the code.
- **Vendored source**: builds as part of the package, debuggable, patchable, updates are "replace the tarball". Costs a 30–90 s cold build. Chosen.
- **System library via Homebrew**: fine for a dev CLI, unusable for app distribution.

`scripts/update-libopenmpt.sh` replaces the vendored source with a new release, commits the pristine drop, applies `patches/*.patch` in a second commit, then builds and tests. `patches/UPSTREAM` records the version, URL and checksum.

### Build caching

Once `Clibopenmpt` is compiled, incremental builds reuse the objects. A full C++ rebuild happens on: Debug/Release switch (first build of each), clean builds, Xcode or Swift upgrades, deployment-target changes, a new architecture, changes to `cxxSettings`, and cold CI runners (CI caches `.build` keyed on `Package.swift`, `patches/` and the libopenmpt version).

## What the libopenmpt C API gives you

The C API (`libopenmpt.h`) is deliberately narrow: an opaque `openmpt_module*` and about 80 functions. OpenMPT keeps it that way so internals can evolve.

**Lifecycle**: `openmpt_module_create_from_memory2`, `openmpt_module_destroy`, and the `could_open_probability` family for cheap "is this a module?" checks.

**Rendering**: mono/stereo/quad × int16/float × interleaved/planar, e.g. `openmpt_module_read_float_stereo`. Returns frames written; 0 means end of song unless repeat is set.

**Metadata**: `openmpt_module_get_metadata(mod, key)` with keys `title`, `artist`, `tracker`, `type`, `type_long`, `originaltype`, `container`, `date`, `message`, `warnings` and more. Counts of channels, patterns, orders, instruments, samples, subsongs. Names of samples, instruments, channels, orders, patterns, subsongs.

**Position**: seek by seconds or by order/row; duration.

**Live state**: speed, tempo, current order/pattern/row, playing channel count, per-channel VU meters.

**Pattern data** (read-only): raw cell commands, pre-formatted cell strings, and OpenMPT-style highlight classes.

**Subsongs and repeat**: `select_subsong`, `set_repeat_count` (-1 infinite, 0 once, n repeats).

**Render parameters** (`set_render_param`): master gain, stereo separation (0–200 %, 100 = original hard panning), interpolation filter length (1 nearest, 2 linear, 4 cubic, 8 windowed sinc), volume ramping.

**Controls** (`ctl_set_*`, string-keyed; `openmpt_module_get_ctls` lists them at runtime). The interesting ones:

- `render.resampler.emulate_amiga` and `emulate_amiga_type` (`a500` / `a1200` / `unfiltered` / `auto`): Paula filter emulation for MODs. The biggest audible accuracy knob.
- `play.tempo_factor`, `play.pitch_factor`: independent tempo and pitch.
- `play.at_end`: `fadeout` / `continue` / `stop`.
- `load.skip_samples`, `load.skip_patterns`, `load.skip_plugins`: fast metadata-only loads.
- `seek.sync_samples`: replay events on seek so sample positions and volumes are right afterwards.
- `render.opl.volume_factor`: OPL (AdLib) voice level.

### What it doesn't give you

- No tracker-quirk override. libopenmpt detects the source tracker and applies its quirks. That's almost always the right behaviour.
- No per-channel synthesis state beyond VU meters: no period, sample position, volume after envelopes, envelope positions. This is the one real gap for visualization, and the reason for our patch.
- No live note input, no per-effect customization, no DSP insertion points, no saving.

## The voice-state patch

`patches/02-voice-state.patch` fills the visualization gap. libopenmpt keeps per-voice state in a plain struct array, `CSoundFile::m_PlayState.Chn[]` (`ModChannel`), so exposing it is a copy, not a refactor.

The patch adds `libopenmpt/libopenmpt_voice_state.h` and `.cpp`:

- `openmpt_module_get_voice_states()` copies each voice into a flat `openmpt_voice_state`: sample, instrument, note, raw period, position and increment in frames, frequency in Hz, loop points, volumes before and after envelopes, panning, envelope positions, VU and flags. One entry per pattern channel, then each active NNA background voice. Never allocates.
- `openmpt_module_get_max_voices()` and `openmpt_module_get_pitch_mode()` (Amiga periods, linear periods, or frequencies, which says how to read `period`).
- `openmpt_module_get_tick_state()`: frames left in the current tick, frames per tick, tick, ticks per row, and whether the song is in its post-end fade.

Upstream files change only slightly: declarations in `libopenmpt_impl.hpp`, four C wrappers in `libopenmpt_c.cpp`, and one read-only accessor in `soundlib/PlayState.h`. That keeps rebases cheap. Don't expect upstream to merge this; the OpenMPT team keeps the C API narrow on purpose, so we carry the patch.

`patches/01-pluginmanager-dmo-guard.patch` is unrelated plumbing: it guards the DirectX Media Object plugin table so it doesn't reference factories that aren't built on Apple platforms.

### Thread safety and timing

Like every libopenmpt call, the voice-state functions must not run concurrently with rendering on the same module. `Player` calls them on the render thread, between render calls, and hands the copies to other threads.

libopenmpt never mixes across a tick boundary within one render chunk. `Player` uses `get_tick_state` to split each render callback at tick boundaries (the audio is bit-identical; a test checks this) and stores one snapshot per tick. State then describes what was rendered, not what is audible, so `Player.state` picks the snapshot that matches the current host time minus output latency and extrapolates positions within the tick.

## The song-timeline patch

A player needs the whole song up front: which rows play in what order, when, and where a song loops back. That drives scrolling pattern views, song length and repeat settings. libopenmpt's public API gets close: `openmpt_module_get_time_at_position(order, row)` gives the time a row first plays, and sorting every (order, row) by it gives the play order. But it reports only the first play, so pattern loops collapse, and it runs the sequencer from the top on every call. On an 8,192-row module that was 4.7 s.

`patches/03-song-timeline.patch` instead hooks the sequencer pass libopenmpt already runs for song length (`CSoundFile::GetLength` in `soundlib/Snd_fx.cpp`). `GetLengthTarget` gains an optional C-style row callback, which `GetLength` calls once per played row with the time it starts. The new `libopenmpt_song_timeline.cpp` collects the rows and returns them through `openmpt_module_get_timeline()`, with the loop point (`restartOrder`/`restartRow`) and duration from the same pass. The same 8,192-row module takes about 1 ms.

The rows match what rendering plays: a test renders libopenmpt's test modules tick by tick and compares. Start times share `GetLength`'s accuracy: exact to the frame on the MOD, S3M and XM test files, but about 11% off on `test.mptm`. The Swift side, `SongTimeline`, maps each row's order to its pattern and turns the loop point into an index into `rows`.

## Looping

A song (or subsong) has exactly one loop. Position jumps are unconditional, so playback always ends up going around a single stretch of rows, possibly after an intro. Pattern loops (`E6x`, `SBx`) are finite and already part of the played rows. Rows the jumps never reach aren't later parts of the song: libopenmpt lists them as further subsongs.

`Looping` says how often to go around and whether to fade. libopenmpt does the repeating through its repeat count, and `Looper` watches that count on the render thread to know when the last repeat is over. The fade is ours: a gain ramp over the next trip around, so the music carries on underneath it. libopenmpt's own `play.at_end` fade starts after the song has stopped.

Every song has a loop point, because trackers start over at the end of the order list. `SongTimeline.isWrittenToLoop` separates songs that jump back on purpose, or restart after an intro, from ones that just run out, so an app can play the second kind once. It's a guess at the composer's intent: a song with no jump may still have been meant to go around.
