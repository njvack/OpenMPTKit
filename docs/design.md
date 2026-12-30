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
- No sample data, only names. `patches/04-sample-data.patch` adds it.
- No live note input, no per-effect customization, no DSP insertion points, no saving.

## The voice-state patch

`patches/02-voice-state.patch` fills the visualization gap. libopenmpt keeps per-voice state in a plain struct array, `CSoundFile::m_PlayState.Chn[]` (`ModChannel`), so exposing it is a copy, not a refactor.

The patch adds `libopenmpt/libopenmpt_voice_state.h` and `.cpp`:

- `openmpt_module_get_voice_states()` copies each voice into a flat `openmpt_voice_state`: sample, instrument, note, raw period, position and increment in frames, frequency in Hz, loop points, volumes before and after envelopes, panning, envelope positions, VU and flags. One entry per pattern channel, then each active NNA background voice. Never allocates.
- `openmpt_module_get_max_voices()` and `openmpt_module_get_pitch_mode()` (Amiga periods, linear periods, or frequencies, which says how to read `period`).
- `openmpt_module_get_tick_state()`: frames left in the current tick, frames per tick, tick, ticks per row, and whether the song is in its post-end fade.

Upstream files change only slightly: declarations in `libopenmpt_impl.hpp`, four C wrappers in `libopenmpt_c.cpp`, and one read-only accessor in `soundlib/PlayState.h`. That keeps rebases cheap. Don't expect upstream to merge this; the OpenMPT team keeps the C API narrow on purpose, so we carry the patch.

`patches/01-pluginmanager-dmo-guard.patch` is unrelated plumbing: it guards the DirectX Media Object plugin table so it doesn't reference factories that aren't built on Apple platforms.

`patches/07-opl-registers.patch` adds one more thing to each voice: the registers of the OPL3 chip that libopenmpt emulates for AdLib instruments. The emulator only accepts writes, so class `OPL` keeps the last value written to each register. Nothing else has real registers to show: samples are mixed in software, whatever machine the format came from.

### Thread safety and timing

Like every libopenmpt call, the voice-state functions must not run concurrently with rendering on the same module. `RenderCore` calls them on the output's task, between render calls, and hands the copies to other threads.

libopenmpt never mixes across a tick boundary within one render chunk. `RenderCore` uses `get_tick_state` to split each chunk at tick boundaries (the audio is bit-identical; a test checks this) and stores one snapshot per tick. State then describes what was rendered, not what is audible, so `Player.state` picks the snapshot for the frame being heard and extrapolates positions within the tick.

## Rendering ahead

Audio goes to the system through `AVSampleBufferAudioRenderer`, not `AVAudioEngine`. With an engine, everything it has already sent to an AirPlay speaker is out of reach, so pausing and seeking take about 2 seconds to be heard. The buffered player owns that queue and can stop it or throw it away. All playback goes this way, so there is one path to get right.

- `AudioOutput` runs one task, which owns a `Feeder`. It queues audio in 50 ms chunks for as long as the system's player says it's ready for more, so the system decides how far ahead we are. We stop at 30 seconds, because AirPlay may ask for minutes and everything queued has to be remembered. A command cuts the wait short (`Interrupter`). The system's audio thread never calls our code.
- Snapshots and the recent output are kept from what is heard now to the end of the queue. Their buffers start small and double when they fill up.
- Everything is stamped with the frame at which it will be heard, on the output's timeline. That timeline only goes forward, also across seeks and songs. The current frame comes from the system player's clock, which stands still while paused. There is no latency to look up or compensate for.
- A seek drops the queue and renders from the new position at the frame being heard now.
- A change to the sound affects audio that is already queued. The feeder finds the first row at least 0.1 seconds away, takes back everything from there, seeks the module to that row and renders again. libopenmpt syncs playing samples when it seeks, so held notes carry on: in the test, the difference is under -20 dB, and new notes usually start at the join. If the system refuses to take back part of its queue, the feeder drops all of it and queues the part before the join again from `OutputHistory`.
- When the system loses queued audio, as when the output device changes, the feeder queues it again from `OutputHistory`.

## The song-timeline patch

A player needs the whole song up front: which rows play in what order, when, and where a song loops back. That drives scrolling pattern views, song length and repeat settings. libopenmpt's public API gets close: `openmpt_module_get_time_at_position(order, row)` gives the time a row first plays, and sorting every (order, row) by it gives the play order. But it reports only the first play, so pattern loops collapse, and it runs the sequencer from the top on every call. On an 8,192-row module that was 4.7 s.

`patches/03-song-timeline.patch` instead hooks the sequencer pass libopenmpt already runs for song length (`CSoundFile::GetLength` in `soundlib/Snd_fx.cpp`). `GetLengthTarget` gains an optional C-style row callback, which `GetLength` calls once per played row with the time it starts. The new `libopenmpt_song_timeline.cpp` collects the rows and returns them through `openmpt_module_get_timeline()`, with the loop point (`restartOrder`/`restartRow`) and duration from the same pass. The same 8,192-row module takes about 1 ms.

The rows match what rendering plays: a test renders libopenmpt's test modules tick by tick and compares. Start times share `GetLength`'s accuracy: exact to the frame on the MOD, S3M and XM test files, but about 11% off on `test.mptm`. The Swift side, `SongTimeline`, maps each row's order to its pattern and turns the loop point into an index into `rows`.

## Looping

A song (or subsong) has exactly one loop. Position jumps are unconditional, so playback always ends up going around a single stretch of rows, possibly after an intro. Pattern loops (`E6x`, `SBx`) are finite and already part of the played rows. Rows the jumps never reach aren't later parts of the song: libopenmpt lists them as further subsongs.

`Looping` says how often to go around and whether to fade. libopenmpt does the repeating through its repeat count, and `Looper` watches that count while rendering to know when the last repeat is over. The fade is ours: a gain ramp over the next trip around, so the music carries on underneath it. libopenmpt's own `play.at_end` fade starts after the song has stopped.

Every main song has a loop point, because trackers start over at the end of the order list. `SongTimeline.isWrittenToLoop` separates songs that jump back on purpose, or restart after an intro, from ones that just run out, so an app can play the second kind once. It's a guess at the composer's intent: a song with no jump may still have been meant to go around.

## Subsongs

libopenmpt finds subsongs by playing an order list from the top and, when the song goes around, starting again at the first pattern nothing has played yet. So each row belongs to one subsong, and a subsong ends either by going around within its own rows or by running into an earlier one's. A jingle at the end of the order list does the second: the list starts over at order 0, which is the main song.

A subsong like that has nowhere of its own to loop to. libopenmpt with a repeat count would play on into the main song, so `SongTimeline.loopStartIndex` is `nil`, and `Looper` lets it play only once whatever the `Looping` is. Two details follow from this:

- `openmpt_module_get_timeline()` runs the same pass that lists the subsongs and keeps the rows of one. A pass starting at the subsong would carry on through the main song.
- After a seek to a time, libopenmpt has forgotten which rows belong to earlier subsongs. For a subsong that plays once, `Looper` follows up with a seek to the row it landed on, which works that out again.

MPTM files can hold several order lists, each with its own subsongs, so the timeline takes patterns from the subsong's list. `ModuleInfo.orders` is the first list.

## Muting channels

`libopenmpt_ext.h` can mute a channel, but it uses the same flag as a mute saved in the file. Scream Tracker 3 skips every effect on such a channel, and libopenmpt follows it. In an S3M, muting the channel that holds the tempo changes or pattern breaks would change the song, and playback would no longer match its `SongTimeline`.

`patches/05-channel-mute.patch` sets only `CHN_SYNCMUTE`, which leaves the channel out of the mix and nothing else. Channels muted in the file stay muted, for the same reason: unmuting one would bring effects into play that the composer never heard.

`Player.setMutedChannels(_:)` takes the whole set rather than one channel at a time. Soloing one of 64 channels is then one command, not 63.

## Recent output

A scope needs the audio that is audible now, not what was rendered last. `Player.recentOutput(frames:)` gets it from `OutputHistory`, a ring buffer that remembers when its newest frame reaches the output. The feeder also queues from it when the system loses audio.

If the host clock jumps by more than 0.1 s between callbacks, the engine was stopped in between. The older audio is dropped, so a scope starts from silence rather than from the end of what played before.

## Effects

libopenmpt translates every format's effects to one set of commands on load, but leaves their parameters alone. `F1` as a volume slide means "up 15" in a MOD and "down 1, once" in an S3M. `EffectDecoder` resolves that into `Effect` cases, following what `soundlib/Snd_fx.cpp` does with each parameter. It's a pure function of the format, the command and the parameter.

- The format is the internal `MODTYPE` that playback tests for, from `patches/06-format-traits.patch`. The `type` metadata isn't enough: converted files (MO3, GDM) report their own name there.
- A parameter of 0 often means "repeat the last one". The decoder keeps the 0, or says `.repeatLast` where the direction would be unknown, because the value depends on what played before.
- Effects that only rare formats have, and parameters a format ignores, decode to `.other`. The raw bytes are still available.
- There are no display names. They depend on how much room the app has and on its tone, so they live in the app.
