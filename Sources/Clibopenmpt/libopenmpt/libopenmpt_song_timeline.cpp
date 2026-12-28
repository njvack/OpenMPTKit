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

// Collects the rows of one sub-song while GetLength goes through all sub-songs
// of a sequence, in the order that they are listed.
struct row_recorder {
	struct start {
		std::int32_t order;
		std::int32_t row;
	};
	const OpenMPT::ModSequence & orders;
	std::vector<start> starts; // of each sub-song in the sequence
	std::size_t wanted;        // index into starts
	std::size_t current = 0;
	std::vector<::openmpt_timeline_row> rows;
};

void record_row( void * context, OpenMPT::ORDERINDEX order, OpenMPT::ROWINDEX row, double seconds ) {
	auto & recorder = *static_cast<row_recorder *>( context );
	// A sub-song starts at a row that none before it played, so the first time
	// that row turns up is where the sub-song starts.
	for ( std::size_t i = recorder.current + 1; i < recorder.starts.size(); ++i ) {
		if ( recorder.starts[i].order == order && recorder.starts[i].row == static_cast<std::int32_t>( row ) ) {
			recorder.current = i;
			break;
		}
	}
	if ( recorder.current == recorder.wanted ) {
		recorder.rows.push_back( ::openmpt_timeline_row{ static_cast<std::int32_t>( order ), static_cast<std::int32_t>( recorder.orders[order] ), static_cast<std::int32_t>( row ), seconds } );
	}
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

	row_recorder recorder{ m_sndFile->Order( static_cast<OpenMPT::SEQUENCEINDEX>( song.sequence ) ), {}, 0 };
	for ( std::int32_t i = 0; i < static_cast<std::int32_t>( subsongs.size() ); ++i ) {
		if ( subsongs[i].sequence != song.sequence ) {
			continue;
		}
		if ( i == subsong ) {
			recorder.wanted = recorder.starts.size();
		}
		recorder.starts.push_back( { subsongs[i].start_order, subsongs[i].start_row } );
	}
	// The same pass as get_subsongs(). Starting from the sub-song itself would
	// not do: a sub-song also ends where it runs into the rows of an earlier one.
	OpenMPT::GetLengthTarget target = OpenMPT::GetLengthTarget( true ).StartPos( static_cast<OpenMPT::SEQUENCEINDEX>( song.sequence ), 0, 0 );
	target.rowCallback = &record_row;
	target.rowCallbackContext = &recorder;
	m_sndFile->GetLength( OpenMPT::eNoAdjust, target );
	const std::vector<::openmpt_timeline_row> & rows = recorder.rows;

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
	const bool has_restart = song.restart_order != OpenMPT::ORDERINDEX_INVALID && song.restart_row != static_cast<std::int32_t>( OpenMPT::ROWINDEX_INVALID );
	timeline.restart_order = has_restart ? song.restart_order : -1;
	timeline.restart_row = has_restart ? song.restart_row : -1;
	timeline.duration = song.duration;
}

} // namespace openmpt
