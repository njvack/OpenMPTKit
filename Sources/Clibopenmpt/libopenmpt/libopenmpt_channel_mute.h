/*
 * libopenmpt_channel_mute.h
 * -------------------------
 * Purpose: OpenMPTKit extension. Silence pattern channels without changing
 *          how the song plays.
 * Notes  : Not part of upstream libopenmpt; carried as a patch by OpenMPTKit
 *          (patches/05-channel-mute.patch).
 *          Like every other libopenmpt call, this must not run concurrently
 *          with rendering on the same module.
 * License: BSD (see LICENSE)
 */

#ifndef LIBOPENMPT_CHANNEL_MUTE_H
#define LIBOPENMPT_CHANNEL_MUTE_H

#include "libopenmpt.h"

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Mutes or unmutes `channel` (0-based) and its background voices. The channel
 * keeps running, effects included, and is only left out of the mix. The mute
 * survives seeking. A channel that the file itself mutes stays muted. Never
 * allocates. Returns 1 on success, 0 if there is no such channel. */
LIBOPENMPT_API int openmpt_module_set_channel_mute( openmpt_module * mod, int32_t channel, int mute );

#ifdef __cplusplus
}
#endif

#endif /* LIBOPENMPT_CHANNEL_MUTE_H */
