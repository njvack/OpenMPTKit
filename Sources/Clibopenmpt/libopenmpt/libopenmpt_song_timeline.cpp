/*
 * libopenmpt_song_timeline.cpp
 * ----------------------------
 * Purpose: OpenMPTKit extension: module_impl::get_timeline.
 *          The C entry points live in libopenmpt_c.cpp.
 * Notes  : Not part of upstream libopenmpt; carried as a patch by OpenMPTKit.
 * License: BSD (see LICENSE)
 */

#include "common/stdafx.h"

#include "libopenmpt_internal.h"
#include "libopenmpt.hpp"
#include "libopenmpt_song_timeline.h"

#include "libopenmpt_impl.hpp"

#include "soundlib/Sndfile.h"

#include <algorithm>
#include <cstdlib>
#include <limits>
#include <memory>
#include <new>
#include <vector>

namespace openmpt {

namespace {

void record_row( void * context, OpenMPT::ORDERINDEX order, OpenMPT::ROWINDEX row, double seconds ) {
	auto & rows = *static_cast<std::vector<::openmpt_timeline_row> *>( context );
	rows.push_back( ::openmpt_timeline_row{ static_cast<std::int32_t>( order ), static_cast<std::int32_t>( row ), seconds } );
}

} // namespace

void module_impl::get_timeline( std::int32_t subsong, ::openmpt_timeline & timeline ) const {
	timeline = ::openmpt_timeline{};
	std::unique_ptr<subsongs_type> subsongs_temp = has_subsongs_inited() ? std::unique_ptr<subsongs_type>() : std::make_unique<subsongs_type>( get_subsongs() );
	const subsongs_type & subsongs = has_subsongs_inited() ? m_subsongs : *subsongs_temp;
	if ( subsong < 0 || subsong >= static_cast<std::int32_t>( subsongs.size() ) ) {
		throw openmpt::exception( "invalid subsong" );
	}
	const subsong_data & song = subsongs[subsong];

	std::vector<::openmpt_timeline_row> rows;
	OpenMPT::GetLengthTarget target = OpenMPT::GetLengthTarget().StartPos( static_cast<OpenMPT::SEQUENCEINDEX>( song.sequence ), static_cast<OpenMPT::ORDERINDEX>( song.start_order ), static_cast<OpenMPT::ROWINDEX>( song.start_row ) );
	target.rowCallback = &record_row;
	target.rowCallbackContext = &rows;
	const OpenMPT::GetLengthType length = m_sndFile->GetLength( OpenMPT::eNoAdjust, target ).back();

	if ( rows.size() > static_cast<std::size_t>( std::numeric_limits<std::int32_t>::max() ) ) {
		throw std::bad_alloc();
	}
	if ( !rows.empty() ) {
		void * buffer = std::malloc( rows.size() * sizeof( ::openmpt_timeline_row ) );
		if ( !buffer ) {
			throw std::bad_alloc();
		}
		std::copy( rows.begin(), rows.end(), static_cast<::openmpt_timeline_row *>( buffer ) );
		timeline.rows = static_cast<::openmpt_timeline_row *>( buffer );
	}
	timeline.count = static_cast<std::int32_t>( rows.size() );
	const bool has_restart = length.restartOrder != OpenMPT::ORDERINDEX_INVALID && length.restartRow != OpenMPT::ROWINDEX_INVALID;
	timeline.restart_order = has_restart ? static_cast<std::int32_t>( length.restartOrder ) : -1;
	timeline.restart_row = has_restart ? static_cast<std::int32_t>( length.restartRow ) : -1;
	timeline.duration = length.duration;
}

} // namespace openmpt
