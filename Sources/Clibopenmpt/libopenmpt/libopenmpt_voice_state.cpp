/*
 * libopenmpt_voice_state.cpp
 * --------------------------
 * Purpose: OpenMPTKit extension: module_impl voice-state accessors.
 *          The C entry points live in libopenmpt_c.cpp.
 * Notes  : Not part of upstream libopenmpt; carried as a patch by OpenMPTKit.
 * License: BSD (see LICENSE)
 */

#include "common/stdafx.h"

#include "libopenmpt_internal.h"
#include "libopenmpt.hpp"
#include "libopenmpt_voice_state.h"

#include "libopenmpt_impl.hpp"

#include "soundlib/Sndfile.h"
#include "soundlib/OPL.h"

#include <algorithm>
#include <array>

OPENMPT_NAMESPACE_BEGIN

bool OPL::GetVoiceRegisters( CHANNELINDEX c, uint8 & voice, std::array<Value, 13> & values ) const {
	voice = GetVoice( c );
	if ( voice == OPL_CHANNEL_INVALID ) {
		return false;
	}
	std::size_t i = 0;
	const Register modulator = OperatorToRegister( voice );
	for ( const Register base : { AM_VIB, KSL_LEVEL, ATTACK_DECAY, SUSTAIN_RELEASE, WAVE_SELECT } ) {
		values[ i++ ] = m_registers[ base + modulator ];
		values[ i++ ] = m_registers[ base + modulator + 3 ];
	}
	const Register channel = ChannelToRegister( voice );
	for ( const Register base : { FNUM_LOW, KEYON_BLOCK, FEEDBACK_CONNECTION } ) {
		values[ i++ ] = m_registers[ base + channel ];
	}
	return true;
}

OPENMPT_NAMESPACE_END

namespace openmpt {

std::int32_t module_impl::get_max_voices() const {
	return OpenMPT::MAX_CHANNELS;
}

void module_impl::get_tick_state( openmpt_tick_state & state ) const {
	const OpenMPT::PlayState & ps = m_sndFile->m_PlayState;
	state.frames_until_tick_end = static_cast<int32_t>( ps.RemainingTickSamples() );
	state.frames_per_tick = static_cast<int32_t>( ps.m_nSamplesPerTick );
	state.tick = static_cast<int32_t>( ps.m_nTickCount );
	state.ticks_per_row = static_cast<int32_t>( ps.TicksOnRow() );
	state.fading = ps.m_flags[ OpenMPT::SONG_FADINGSONG ] ? 1 : 0;
}

std::int32_t module_impl::get_pitch_mode() const {
	if ( m_sndFile->PeriodsAreFrequencies() ) {
		return OPENMPT_PITCH_MODE_FREQUENCIES;
	}
	if ( m_sndFile->m_SongFlags[ OpenMPT::SONG_LINEARSLIDES ] ) {
		return OPENMPT_PITCH_MODE_LINEAR_PERIODS;
	}
	return OPENMPT_PITCH_MODE_AMIGA_PERIODS;
}

static void fill_voice_state( const OpenMPT::CSoundFile & sndFile, OpenMPT::CHANNELINDEX slot, openmpt_voice_state & out ) {
	using namespace OpenMPT;
	const ModChannel & chn = sndFile.m_PlayState.Chn[ slot ];
	const CHANNELINDEX numChannels = sndFile.GetNumChannels();

	out = openmpt_voice_state{};
	out.slot = slot;
	if ( slot < numChannels ) {
		out.channel = slot;
	} else if ( chn.nMasterChn > 0 && chn.nMasterChn <= numChannels ) {
		out.channel = chn.nMasterChn - 1;
	} else {
		out.channel = -1;
	}

	const bool opl = chn.dwFlags[ CHN_ADLIB ];
	const bool active = ( chn.pCurrentSample != nullptr && chn.nLength > 0 ) || opl;
	int32_t flags = 0;
	if ( active ) flags |= OPENMPT_VOICE_ACTIVE;
	if ( slot >= numChannels ) flags |= OPENMPT_VOICE_BACKGROUND;
	if ( chn.dwFlags[ CHN_LOOP ] ) flags |= OPENMPT_VOICE_LOOP;
	if ( chn.dwFlags[ CHN_PINGPONGLOOP ] ) flags |= OPENMPT_VOICE_PINGPONG_LOOP;
	if ( chn.dwFlags[ CHN_SUSTAINLOOP ] && !chn.dwFlags[ CHN_KEYOFF ] ) flags |= OPENMPT_VOICE_SUSTAIN_LOOP;
	if ( chn.dwFlags[ CHN_PINGPONGFLAG ] ) flags |= OPENMPT_VOICE_BACKWARDS;
	if ( chn.dwFlags[ CHN_16BIT ] ) flags |= OPENMPT_VOICE_16BIT;
	if ( chn.dwFlags[ CHN_STEREO ] ) flags |= OPENMPT_VOICE_STEREO;
	if ( chn.dwFlags[ CHN_MUTE | CHN_SYNCMUTE ] ) flags |= OPENMPT_VOICE_MUTED;
	if ( opl ) flags |= OPENMPT_VOICE_OPL;
	if ( chn.dwFlags[ CHN_KEYOFF ] ) flags |= OPENMPT_VOICE_KEY_OFF;
	if ( chn.dwFlags[ CHN_NOTEFADE ] ) flags |= OPENMPT_VOICE_NOTE_FADE;
	if ( chn.dwFlags[ CHN_SURROUND ] ) flags |= OPENMPT_VOICE_SURROUND;
	if ( chn.dwFlags[ CHN_FILTER ] ) flags |= OPENMPT_VOICE_FILTER;
	if ( chn.dwFlags[ CHN_AMIGAFILTER ] ) flags |= OPENMPT_VOICE_AMIGA_FILTER;
	out.flags = flags;

	if ( chn.pModSample != nullptr ) {
		const std::ptrdiff_t index = chn.pModSample - &sndFile.GetSample( 0 );
		if ( index > 0 && index <= sndFile.GetNumSamples() ) {
			out.sample = static_cast<int32_t>( index );
			out.sample_length = static_cast<int32_t>( chn.pModSample->nLength );
		}
	}
	if ( chn.pModInstrument != nullptr ) {
		const INSTRUMENTINDEX numInstruments = sndFile.GetNumInstruments();
		for ( INSTRUMENTINDEX i = 1; i <= numInstruments; ++i ) {
			if ( sndFile.Instruments[ i ] == chn.pModInstrument ) {
				out.instrument = i;
				break;
			}
		}
	}
	out.note = ( chn.nNote >= NOTE_MIN && chn.nNote <= NOTE_MAX ) ? chn.nNote : 0;
	out.period = chn.nPeriod;
	out.length = static_cast<int32_t>( chn.nLength );
	out.loop_start = static_cast<int32_t>( chn.nLoopStart );
	out.loop_end = static_cast<int32_t>( chn.nLoopEnd );
	out.volume = chn.nVolume;
	out.final_volume = chn.nRealVolume;
	out.panning = chn.nPan;
	out.final_panning = chn.nRealPan;
	out.channel_volume = chn.nGlobalVol;
	out.fadeout = chn.nFadeOutVol;
	out.volume_envelope_position = chn.VolEnv.nEnvPosition;
	out.panning_envelope_position = chn.PanEnv.nEnvPosition;
	out.pitch_envelope_position = chn.PitchEnv.nEnvPosition;
	out.position = chn.position.ToDouble();
	out.increment = chn.increment.ToDouble();
	out.frequency = out.increment * static_cast<double>( sndFile.GetSampleRate() );
	out.left_gain = static_cast<float>( chn.leftVol ) * ( 1.0f / 4096.0f );
	out.right_gain = static_cast<float>( chn.rightVol ) * ( 1.0f / 4096.0f );
	out.vu_left = chn.nLeftVU * ( 1.0f / 128.0f );
	out.vu_right = chn.nRightVU * ( 1.0f / 128.0f );

	out.opl_voice = -1;
	uint8 oplVoice = 0;
	std::array<OPL::Value, 13> oplRegisters{};
	if ( opl && sndFile.m_opl && sndFile.m_opl->GetVoiceRegisters( slot, oplVoice, oplRegisters ) ) {
		out.opl_voice = oplVoice;
		std::copy( oplRegisters.begin(), oplRegisters.end(), out.opl_registers );
	}
}

std::int32_t module_impl::get_voice_states( openmpt_voice_state * states, std::int32_t capacity ) const {
	if ( !states || capacity <= 0 ) {
		return 0;
	}
	const OpenMPT::CHANNELINDEX numChannels = m_sndFile->GetNumChannels();
	std::int32_t written = 0;
	for ( OpenMPT::CHANNELINDEX slot = 0; slot < numChannels && written < capacity; ++slot ) {
		fill_voice_state( *m_sndFile, slot, states[ written++ ] );
	}
	for ( OpenMPT::CHANNELINDEX slot = numChannels; slot < OpenMPT::MAX_CHANNELS && written < capacity; ++slot ) {
		const OpenMPT::ModChannel & chn = m_sndFile->m_PlayState.Chn[ slot ];
		if ( ( chn.pCurrentSample != nullptr && chn.nLength > 0 ) || chn.dwFlags[ OpenMPT::CHN_ADLIB ] ) {
			fill_voice_state( *m_sndFile, slot, states[ written++ ] );
		}
	}
	return written;
}

} // namespace openmpt
