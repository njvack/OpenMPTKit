/*
 * libopenmpt_format_traits.h
 * --------------------------
 * Purpose: OpenMPTKit extension. What is needed to interpret effect
 *          parameters: they mean different things in different formats.
 * Notes  : Not part of upstream libopenmpt; carried as a patch by OpenMPTKit
 *          (patches/06-format-traits.patch).
 *          Like every other libopenmpt call, this must not run concurrently
 *          with rendering on the same module.
 * License: BSD (see LICENSE)
 */

#ifndef LIBOPENMPT_FORMAT_TRAITS_H
#define LIBOPENMPT_FORMAT_TRAITS_H

#include "libopenmpt.h"

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct openmpt_format_traits {
	uint32_t type;         /* the MOD_TYPE_* bit from soundlib/Snd_defs.h that playback goes by */
	int32_t vblank_timing; /* 1 if tempo effects set the speed instead (some MODs) */
} openmpt_format_traits;

/* Returns 1 on success, 0 on failure. */
LIBOPENMPT_API int openmpt_module_get_format_traits( openmpt_module * mod, openmpt_format_traits * traits );

#ifdef __cplusplus
}
#endif

#endif /* LIBOPENMPT_FORMAT_TRAITS_H */
