/*
 * libopenmpt_sample_data.h
 * ------------------------
 * Purpose: OpenMPTKit extension. Read-only access to the module's samples:
 *          waveform, loop points and playback rate.
 * Notes  : Not part of upstream libopenmpt; carried as a patch by OpenMPTKit
 *          (patches/04-sample-data.patch).
 *          Like every other libopenmpt call, these functions must not run
 *          concurrently with rendering on the same module.
 * License: BSD (see LICENSE)
 */

#ifndef LIBOPENMPT_SAMPLE_DATA_H
#define LIBOPENMPT_SAMPLE_DATA_H

#include "libopenmpt.h"

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* openmpt_sample_info.flags */
#define OPENMPT_SAMPLE_LOOP             0x01 /* loop_start/loop_end are in use */
#define OPENMPT_SAMPLE_PINGPONG_LOOP    0x02 /* the loop is bidirectional */
#define OPENMPT_SAMPLE_SUSTAIN          0x04 /* sustain_start/sustain_end are in use */
#define OPENMPT_SAMPLE_PINGPONG_SUSTAIN 0x08 /* the sustain loop is bidirectional */

typedef struct openmpt_sample_info {
	int32_t length;        /* in frames */
	int32_t channels;      /* 1 or 2 */
	int32_t bits;          /* 8 or 16 */
	int32_t flags;         /* OPENMPT_SAMPLE_* */
	int32_t loop_start;    /* in frames */
	int32_t loop_end;      /* in frames, exclusive */
	int32_t sustain_start; /* in frames */
	int32_t sustain_end;   /* in frames, exclusive */
	int32_t rate;          /* frames per second when middle C is played */
} openmpt_sample_info;

/* Describes `sample` (1-based). Returns 1 on success, 0 if there is no such
 * sample or it has no waveform (an empty slot or an OPL instrument). */
LIBOPENMPT_API int openmpt_module_get_sample_info( openmpt_module * mod, int32_t sample, openmpt_sample_info * info );

/* Copies one channel (0-based) of `sample` (1-based) into `frames`, scaled to
 * -1.0..1.0, up to `capacity` frames. Returns the number of frames copied. */
LIBOPENMPT_API int32_t openmpt_module_read_sample_data( openmpt_module * mod, int32_t sample, int32_t channel, float * frames, int32_t capacity );

#ifdef __cplusplus
}
#endif

#endif /* LIBOPENMPT_SAMPLE_DATA_H */
