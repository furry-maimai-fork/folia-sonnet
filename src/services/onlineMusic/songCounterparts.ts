import type { SongResult, UnifiedSong } from '../../types';

// src/services/onlineMusic/songCounterparts.ts
// Baselines without the per-source counterpart API keep save-collection working: no target source offers
// swapping, so every song keeps its original provider and the playlist still saves/refreshes normally.

export type SongCounterpartsUnavailable = 'not-registered' | 'switched-off' | 'not-configured' | 'unsupported';

export interface SongCounterpartsAnswer {
    songs: (UnifiedSong | null)[];
    unavailable?: SongCounterpartsUnavailable;
    asked: number;
    failed: number;
}

/** Other sources the user could play these songs through; this baseline offers none. */
export const listSongCounterpartTargets = (_originSourceId: string): Array<{ sourceId: string; unavailable?: SongCounterpartsUnavailable }> => [];

/** Ask a target source for the same songs; unsupported keeps each entry on its original source. */
export const resolveSongCounterparts = async (
    _targetSourceId: string,
    songs: readonly SongResult[],
): Promise<SongCounterpartsAnswer> => ({
    songs: songs.map(() => null),
    unavailable: 'unsupported',
    asked: 0,
    failed: 0,
});
