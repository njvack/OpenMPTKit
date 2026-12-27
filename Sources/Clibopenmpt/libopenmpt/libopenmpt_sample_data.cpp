/*
 * libopenmpt_sample_data.cpp
 * --------------------------
 * Purpose: OpenMPTKit extension: module_impl sample accessors.
 *          The C entry points live in libopenmpt_c.cpp.
 * Notes  : Not part of upstream libopenmpt; carried as a patch by OpenMPTKit.
 * License: BSD (see LICENSE)
 */

#include "common/stdafx.h"

#include "libopenmpt_internal.h"
#include "libopenmpt.hpp"
#include "libopenmpt_sample_data.h"

#include "libopenmpt_impl.hpp"

#include "soundlib/Sndfile.h"

#include <algorithm>

namespace openmpt {

static const OpenMPT::ModSample * find_sample( const OpenMPT::CSoundFile & sndFile, std::int32_t sample ) {
	if ( sample < 1 || sample > sndFile.GetNumSamples() ) {
		return nullptr;
	}
	const OpenMPT::ModSample & smp = sndFile.GetSample( static_cast<OpenMPT::SAMPLEINDEX>( sample ) );
	if ( smp.uFlags[ OpenMPT::CHN_ADLIB ] || !smp.HasSampleData() ) {
		return nullptr;
	}
	return &smp;
}

bool module_impl::get_sample_info( std::int32_t sample, ::openmpt_sample_info & info ) const {
	info = ::openmpt_sample_info{};
	const OpenMPT::ModSample * smp = find_sample( *m_sndFile, sample );
	if ( !smp ) {
		return false;
	}
	info.length = static_cast<std::int32_t>( smp->nLength );
	info.channels = smp->GetNumChannels();
	info.bits = smp->GetElementarySampleSize() * 8;
	if ( smp->uFlags[ OpenMPT::CHN_LOOP ] ) info.flags |= OPENMPT_SAMPLE_LOOP;
	if ( smp->uFlags[ OpenMPT::CHN_PINGPONGLOOP ] ) info.flags |= OPENMPT_SAMPLE_PINGPONG_LOOP;
	if ( smp->uFlags[ OpenMPT::CHN_SUSTAINLOOP ] ) info.flags |= OPENMPT_SAMPLE_SUSTAIN;
	if ( smp->uFlags[ OpenMPT::CHN_PINGPONGSUSTAIN ] ) info.flags |= OPENMPT_SAMPLE_PINGPONG_SUSTAIN;
	info.loop_start = static_cast<std::int32_t>( smp->nLoopStart );
	info.loop_end = static_cast<std::int32_t>( smp->nLoopEnd );
	info.sustain_start = static_cast<std::int32_t>( smp->nSustainStart );
	info.sustain_end = static_cast<std::int32_t>( smp->nSustainEnd );
	info.rate = static_cast<std::int32_t>( smp->GetSampleRate( m_sndFile->GetType() ) );
	return true;
}

std::int32_t module_impl::read_sample_data( std::int32_t sample, std::int32_t channel, float * frames, std::int32_t capacity ) const {
	const OpenMPT::ModSample * smp = find_sample( *m_sndFile, sample );
	if ( !smp || !frames || capacity <= 0 || channel < 0 || channel >= smp->GetNumChannels() ) {
		return 0;
	}
	const std::int32_t count = std::min( capacity, static_cast<std::int32_t>( smp->nLength ) );
	const std::size_t stride = smp->GetNumChannels();
	if ( smp->GetElementarySampleSize() == 2 ) {
		const OpenMPT::int16 * in = smp->sample16() + channel;
		for ( std::int32_t i = 0; i < count; ++i ) {
			frames[ i ] = in[ i * stride ] * ( 1.0f / 32768.0f );
		}
	} else {
		const OpenMPT::int8 * in = smp->sample8() + channel;
		for ( std::int32_t i = 0; i < count; ++i ) {
			frames[ i ] = in[ i * stride ] * ( 1.0f / 128.0f );
		}
	}
	return count;
}

} // namespace openmpt
