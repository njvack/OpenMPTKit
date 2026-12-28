/*
 * libopenmpt_voice_state.h
 * ------------------------
 * Purpose: OpenMPTKit extension. Read-only snapshot of libopenmpt's internal
 *          per-voice mixer state, for visualization.
 * Notes  : Not part of upstream libopenmpt; carried as a patch by OpenMPTKit
 *          (patches/02-voice-state.patch).
 *          Like every other libopenmpt call, these functions must not run
 *          concurrently with rendering on the same module. Call them on the
 *          rendering thread, between render calls.
 * License: BSD (see LICENSE)
 */

#ifndef LIBOPENMPT_VOICE_STATE_H
#define LIBOPENMPT_VOICE_STATE_H

#include "libopenmpt.h"

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* openmpt_voice_state.flags */
#define OPENMPT_VOICE_ACTIVE        0x0001 /* a sample (or OPL voice) is playing */
#define OPENMPT_VOICE_BACKGROUND    0x0002 /* NNA background voice (slot >= pattern channel count) */
#define OPENMPT_VOICE_LOOP          0x0004 /* normal sample loop enabled */
#define OPENMPT_VOICE_PINGPONG_LOOP 0x0008 /* normal loop is bidirectional */
#define OPENMPT_VOICE_SUSTAIN_LOOP  0x0010 /* sustain loop active (loop_start/loop_end are the sustain loop) */
#define OPENMPT_VOICE_BACKWARDS     0x0020 /* currently playing backwards (ping-pong or reverse) */
#define OPENMPT_VOICE_16BIT         0x0040
#define OPENMPT_VOICE_STEREO        0x0080
#define OPENMPT_VOICE_MUTED         0x0100
#define OPENMPT_VOICE_OPL           0x0200 /* AdLib/OPL FM voice: no sample position */
#define OPENMPT_VOICE_KEY_OFF       0x0400 /* note released (sustain exited) */
#define OPENMPT_VOICE_NOTE_FADE     0x0800 /* fading out (instrument mode) */
#define OPENMPT_VOICE_SURROUND      0x1000
#define OPENMPT_VOICE_FILTER        0x2000 /* resonant filter active */
#define OPENMPT_VOICE_AMIGA_FILTER  0x4000 /* Amiga LED low-pass filter active */

/* openmpt_module_get_pitch_mode() */
#define OPENMPT_PITCH_MODE_AMIGA_PERIODS  0 /* period = 4 x Amiga period; slides are linear in period */
#define OPENMPT_PITCH_MODE_LINEAR_PERIODS 1 /* linear slide table (e.g. XM/IT linear); period is a pitch index */
#define OPENMPT_PITCH_MODE_FREQUENCIES    2 /* period holds a frequency in Hz */

typedef struct openmpt_voice_state {
	int32_t slot;            /* mixer slot, 0..openmpt_module_get_max_voices()-1 */
	int32_t channel;         /* pattern channel this voice belongs to; -1 if unknown */
	int32_t flags;           /* OPENMPT_VOICE_* */
	int32_t sample;          /* 1-based sample index; 0 = none */
	int32_t instrument;      /* 1-based instrument index; 0 = none / sample mode */
	int32_t note;            /* current note (1..128), 0 = none */
	int32_t period;          /* raw period; meaning depends on openmpt_module_get_pitch_mode() */
	int32_t length;          /* playable length in frames (end of active loop if looping) */
	int32_t loop_start;      /* active loop start in frames */
	int32_t loop_end;        /* active loop end in frames */
	int32_t sample_length;   /* full sample length in frames */
	int32_t volume;          /* channel note volume, 0..256 */
	int32_t final_volume;    /* volume after envelopes, fades and global volume, 0..16384 */
	int32_t panning;         /* 0..256, 128 = centre */
	int32_t final_panning;   /* panning after envelopes and swing, 0..256 */
	int32_t channel_volume;  /* channel global volume, 0..64 */
	int32_t fadeout;         /* fade-out volume, 0..65536 */
	uint32_t volume_envelope_position;
	uint32_t panning_envelope_position;
	uint32_t pitch_envelope_position;
	double position;         /* play position in sample frames, with fraction */
	double increment;        /* sample frames advanced per output frame */
	double frequency;        /* playback rate in Hz (increment x output rate) */
	float left_gain;         /* mixer gain, 1.0 = 0 dB */
	float right_gain;
	float vu_left;           /* same as openmpt_module_get_current_channel_vu_left */
	float vu_right;
	int32_t opl_voice;       /* OPL3 voice, 0..17; -1 = none */
	uint8_t opl_registers[13]; /* last writes for that voice: 0x20, 0x40, 0x60, 0x80 and 0xE0, each modulator then carrier; then 0xA0, 0xB0, 0xC0 */
} openmpt_voice_state;

typedef struct openmpt_tick_state {
	int32_t frames_until_tick_end; /* frames left in the current tick; 0 = the next render starts a new tick */
	int32_t frames_per_tick;       /* length of the current tick in frames */
	int32_t tick;                  /* tick within the current row, 0-based */
	int32_t ticks_per_row;         /* ticks on the current row, including fine and row pattern delays */
	int32_t fading;                /* 1 while rendering the fade-out after the song ended (not a real tick) */
} openmpt_tick_state;

/*! Get where rendering is within the current tick.
 *
 * libopenmpt advances the song one tick at a time and never mixes across a
 * tick boundary within one chunk. Rendering exactly `frames_until_tick_end`
 * frames therefore stops on a tick boundary, and the next render call
 * processes the following tick first. Splitting render calls this way does
 * not change the audio.
 *
 * \return 1 on success, 0 on failure.
 */
LIBOPENMPT_API int openmpt_module_get_tick_state( openmpt_module * mod, openmpt_tick_state * state );

/*! Maximum number of voice slots (pattern channels plus NNA background voices). */
LIBOPENMPT_API int32_t openmpt_module_get_max_voices( openmpt_module * mod );

/*! How to interpret openmpt_voice_state.period for this module (OPENMPT_PITCH_MODE_*). */
LIBOPENMPT_API int32_t openmpt_module_get_pitch_mode( openmpt_module * mod );

/*! Fill `states` with the voice state at the end of the last render call.
 *
 * Writes one entry for every pattern channel (in channel order, active or
 * not), followed by every active background voice, up to `capacity`
 * entries. Never allocates.
 *
 * \return Number of entries written.
 */
LIBOPENMPT_API int32_t openmpt_module_get_voice_states( openmpt_module * mod, openmpt_voice_state * states, int32_t capacity );

#ifdef __cplusplus
}
#endif

#endif /* LIBOPENMPT_VOICE_STATE_H */
