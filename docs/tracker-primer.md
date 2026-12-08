# Tracker primer

Enough tracker vocabulary to read `PlaybackState`, `VoiceState` and `ModuleInfo` sensibly. libopenmpt handles all of this; this is for understanding what it reports.

## Song structure

```
Song
 └── Order list: [pattern 0, pattern 3, pattern 1, pattern 3, ...]
      └── Pattern: usually 64 rows (S3M/XM/IT can vary)
           └── Row: one cell per channel, plays for `speed` ticks
                └── Tick: the smallest unit of time
```

- **Order**: a position in the song's play list. Each order entry names a pattern; patterns can repeat. `PlaybackState.order` is the position, `pattern` is the pattern it points to.
- **Pattern**: a grid of rows × channels. Each cell holds an optional note, sample/instrument number, volume-column command (S3M/XM/IT) and effect + parameter.
- **Channel**: a column in the pattern. MOD has 4 (rarely 8); S3M up to 32; XM up to 32; IT up to 64.
- **Voice**: what's actually sounding in the mixer. In MOD, S3M and XM each channel drives one voice. In IT, *new note actions* (NNAs) let a channel's previous note keep ringing in a background voice while a new one starts, so there can be more voices than channels. `PlaybackState.voices` lists one per channel, then active background voices.

## Time

- **Tick**: effects update once per tick. Frames per tick = `sampleRate × 2.5 / tempo`. At 44.1 kHz and tempo 125 that's 882 frames (20 ms, the Amiga's 50 Hz vertical blank).
- **Speed**: ticks per row (default 6). At speed 6, tempo 125, a row is 120 ms and a 64-row pattern about 7.7 s.
- **Tempo** (BPM): sets tick length, not beats per minute in the musical sense. Effect `Fxx` sets speed when `xx` ≤ 0x1F and tempo above that (in MOD).
- Pattern delays and fine delays stretch individual rows, which is why `PlaybackState.ticksPerRow` can differ from `speed`.

Most effects split into **tick 0** behaviour (when the row starts: set volume, fine slides, note triggers) and **ticks 1+** behaviour (continuous slides, vibrato, arpeggio). Many tracker quirks live in that split.

## Pitch

- **Period**: MOD stores pitch as the Amiga Paula chip's period register, not a note number. Higher period, lower pitch. Paula plays at `clock / period` samples per second, with a PAL clock of 3,546,895 Hz. Period 428 is C-2 in ProTracker terms, about 8,287 Hz.
- **Finetune**: per-sample tuning offset, −8..+7 in MOD, each with its own period table.
- **Pitch mode**: formats after MOD store pitch differently. `ModuleInfo.pitchMode` says how to read `VoiceState.period`: `.amigaPeriods` (MOD, S3M), `.linearPeriods` (XM/IT linear slides), or `.frequencies`. `VoiceState.frequency` is always in Hz, so `3_546_895 / frequency` gives an Amiga-style period for any format.
- **Increment**: sample frames advanced per output frame (`frequency / outputSampleRate`). `position` advances by `increment` each frame, with a fractional part.

## Samples and instruments

- **Sample**: raw PCM (8- or 16-bit, mono or stereo) with a default volume and optional loop (forward or ping-pong). IT adds a sustain loop that applies until the note is released.
- **Instrument** (XM, IT): a keyboard map from notes to samples plus volume, panning and pitch envelopes, fade-out and NNA settings. MOD and S3M have samples only; `VoiceState.instrument` is `nil` there.
- **Envelope**: a multi-point curve applied over time to volume, panning or pitch. `VoiceState` reports each envelope's current position.
- **Key-off / fade**: in instrument mode, releasing a note exits the sustain loop and starts the fade-out (`keyOff`, `noteFade` flags).

## Volume and panning

- Cell volume is 0–64. libopenmpt's `VoiceState.volume` is 0–256; `finalVolume` (0–16384) is after envelopes, fades, channel and global volume, i.e. what you hear.
- MOD channels are hard-panned left, right, right, left. Players usually blend toward centre (`RenderParameter.stereoSeparation` below 100 %) because full separation tires the ear on headphones.

## Effect notation

Pattern cells are traditionally written `C-3 01 1F3`: note, sample number, effect command and parameter in hex. In MOD, `1` is portamento up, `3` tone portamento, `4` vibrato, `A` volume slide, `B` position jump, `C` set volume, `D` pattern break, `E` extended effects, `F` speed/tempo. S3M and IT use letters (`A` set speed, `D` volume slide, …); XM follows MOD numbering and adds more. `ModuleInfo.rowFormatted` returns libopenmpt's formatted cell strings, so there's no need to decode effects yourself for display.

## Further reading

- OpenMPT wiki, especially the effect reference: https://wiki.openmpt.org/
- `Sources/Clibopenmpt/doc/module_formats.md` in this repo: libopenmpt's own notes on supported formats.
- The MOD format FAQ and ProTracker 2.1a file format docs, widely mirrored (e.g. on modland and in libxmp's `docs/formats/`).
