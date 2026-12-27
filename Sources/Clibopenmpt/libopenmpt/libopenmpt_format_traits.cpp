/*
 * libopenmpt_format_traits.cpp
 * ----------------------------
 * Purpose: OpenMPTKit extension: module_impl::get_format_traits.
 *          The C entry points live in libopenmpt_c.cpp.
 * Notes  : Not part of upstream libopenmpt; carried as a patch by OpenMPTKit.
 * License: BSD (see LICENSE)
 */

#include "common/stdafx.h"

#include "libopenmpt_internal.h"
#include "libopenmpt.hpp"
#include "libopenmpt_format_traits.h"

#include "libopenmpt_impl.hpp"

#include "soundlib/Sndfile.h"

namespace openmpt {

void module_impl::get_format_traits( ::openmpt_format_traits & traits ) const {
	traits.type = static_cast<std::uint32_t>( m_sndFile->GetType() );
	traits.vblank_timing = m_sndFile->m_playBehaviour[ OpenMPT::kMODVBlankTiming ] ? 1 : 0;
}

} // namespace openmpt
