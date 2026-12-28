/*
 * libopenmpt_song_timeline.h
 * --------------------------
 * Purpose: OpenMPTKit extension. The rows of a sub-song in the order they
 *          play, with start times, computed in one pass without rendering.
 * Notes  : Not part of upstream libopenmpt; carried as a patch by OpenMPTKit
 *          (patches/03-song-timeline.patch).
 *          Like every other libopenmpt call, these functions must not run
 *          concurrently with rendering on the same module.
 * License: BSD (see LICENSE)
 */

#ifndef LIBOPENMPT_SONG_TIMELINE_H
#define LIBOPENMPT_SONG_TIMELINE_H

#include "libopenmpt.h"

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* One played row. */
typedef struct openmpt_timeline_row {
	int32_t order;
	int32_t pattern; /* at that order, in the sub-song's own order list */
	int32_t row;
	double seconds; /* start time of the row from the start of the sub-song */
} openmpt_timeline_row;

/* Every row of a sub-song in play order, following pattern breaks, position
 * jumps and pattern loops (a looped row appears once per pass). The song ends
 * when playback would reach a row that it, or an earlier sub-song of the same
 * order list, has already played; restart_order and restart_row are that row,
 * or -1 if there is none. If it is one of this sub-song's rows, it is the loop
 * point. */
typedef struct openmpt_timeline {
	openmpt_timeline_row * rows; /* allocated by libopenmpt; release with openmpt_timeline_free */
	int32_t count;
	int32_t restart_order;
	int32_t restart_row;
	double duration; /* seconds; infinity if the pattern data was too complex to evaluate */
} openmpt_timeline;

/* Computes the timeline of `subsong` (0-based). Returns 1 on success, 0 on
 * failure (bad sub-song index or out of memory). On success the caller owns
 * timeline->rows and must call openmpt_timeline_free. */
LIBOPENMPT_API int openmpt_module_get_timeline( openmpt_module * mod, int32_t subsong, openmpt_timeline * timeline );

/* Frees timeline->rows and zeroes the count. Safe on a zeroed struct. */
LIBOPENMPT_API void openmpt_timeline_free( openmpt_timeline * timeline );

#ifdef __cplusplus
}
#endif

#endif /* LIBOPENMPT_SONG_TIMELINE_H */
