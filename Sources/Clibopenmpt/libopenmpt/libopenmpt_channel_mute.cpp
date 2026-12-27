/*
 * libopenmpt_channel_mute.cpp
 * ---------------------------
 * Purpose: OpenMPTKit extension: module_impl::set_channel_mute.
 *          The C entry points live in libopenmpt_c.cpp.
 * Notes  : Not part of upstream libopenmpt; carried as a patch by OpenMPTKit.
 * License: BSD (see LICENSE)
 */

#include "common/stdafx.h"

#include "libopenmpt_internal.h"
#include "libopenmpt.hpp"
#include "libopenmpt_channel_mute.h"

#include "libopenmpt_impl.hpp"

#include "soundlib/OPL.h"
#include "soundlib/Sndfile.h"

namespace openmpt {

bool module_impl::set_channel_mute( std::int32_t channel, bool mute ) {
	using namespace OpenMPT;
	const CHANNELINDEX numChannels = m_sndFile->GetNumChannels();
	if ( channel < 0 || channel >= numChannels ) {
		return false;
	}
	// CHN_MUTE in ChnSettings is the file's own mute, CHN_SYNCMUTE is ours.
	m_sndFile->ChnSettings[ channel ].dwFlags.set( CHN_SYNCMUTE, mute );
	const bool silent = mute || m_sndFile->ChnSettings[ channel ].dwFlags[ CHN_MUTE ];
	for ( CHANNELINDEX slot = 0; slot < MAX_CHANNELS; ++slot ) {
		ModChannel & chn = m_sndFile->m_PlayState.Chn[ slot ];
		const bool belongs = slot < numChannels ? slot == channel : chn.nMasterChn == channel + 1;
		if ( !belongs ) {
			continue;
		}
		chn.dwFlags.set( CHN_SYNCMUTE, silent );
		// Muted OPL voices get no more volume updates, so a sounding note
		// would go on forever.
		if ( silent && chn.dwFlags[ CHN_ADLIB ] && m_sndFile->m_opl ) {
			m_sndFile->m_opl->NoteCut( slot );
		}
	}
	return true;
}

} // namespace openmpt
