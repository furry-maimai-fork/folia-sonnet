import { LocalPlaylist, LocalSong } from '../types';
import type { FoliaPlaylist, FoliaPlaylistSummary } from '../types/foliaPlaylist';
import { getLocalSongs } from './db';
import {
    addLocalSongsToFoliaPlaylist,
    createFoliaPlaylistFromLocalSongs,
    deleteFoliaPlaylist,
    getFoliaPlaylist,
    getFoliaPlaylists,
    removeFoliaPlaylistEntries,
    reorderFoliaPlaylistEntries,
    renameFoliaPlaylist,
    setLocalSongFavorite as setFoliaLocalSongFavorite,
} from './foliaPlaylist/foliaPlaylistService';
import {
    buildCanonicalLocalSongIdIndex,
    resolveCanonicalLocalSongId,
} from './foliaPlaylist/localSongDuplicates';
import { foliaLocalSongKey, getFoliaEntryLocalSongId } from '../utils/foliaPlaylistEntries';

// src/services/localPlaylistService.ts
// Compatibility adapter for the old local-playlist API. The data lives in Folia playlists now; every writer
// and reader below goes through that one storage, and the old cache is migrated once by the Folia service.

export { buildCanonicalLocalSongIdIndex, resolveCanonicalLocalSongId };

const toLegacy = (playlist: FoliaPlaylist): LocalPlaylist => ({
    id: playlist.id,
    name: playlist.name,
    songIds: playlist.entries.flatMap(entry => getFoliaEntryLocalSongId(entry) ?? []),
    createdAt: playlist.createdAt,
    updatedAt: playlist.updatedAt,
    isFavorite: playlist.isFavorite,
});

const toLegacySummary = async (summary: FoliaPlaylistSummary): Promise<LocalPlaylist | null> => {
    const playlist = await getFoliaPlaylist(summary.id);
    return playlist ? toLegacy(playlist) : null;
};

export const getLocalPlaylists = async (): Promise<LocalPlaylist[]> => {
    try {
        return (await getFoliaPlaylists()).map(toLegacy);
    } catch (error) {
        // Node-side unit tests and non-browser hosts have no IndexedDB: no playlists is the honest answer,
        // and folder-deletion cleanup can proceed without a database that is not there.
        if (typeof indexedDB === 'undefined') return [];
        throw error;
    }
};

/**
 * Writes a caller's complete list back over the local entries of Folia playlists. Called by the local
 * library after deleting songs/folders; new/renamed/deleted playlists go through the functions below.
 */
export const saveLocalPlaylists = async (playlists: LocalPlaylist[]): Promise<LocalPlaylist[]> => {
    const current = await getFoliaPlaylists();
    const wanted = new Map(playlists.map(playlist => [playlist.id, playlist]));
    for (const playlist of current) {
        const target = wanted.get(playlist.id);
        if (!target) {
            if (!playlist.isFavorite) await deleteFoliaPlaylist(playlist.id);
            continue;
        }
        const currentIds = playlist.entries.flatMap(entry => getFoliaEntryLocalSongId(entry) ?? []);
        const sameOrder = currentIds.length === target.songIds.length
            && currentIds.every((id, index) => id === target.songIds[index]);
        if (!sameOrder) {
            const currentLocalKeys = playlist.entries
                .map(entry => (getFoliaEntryLocalSongId(entry) ? entry.key : null))
                .filter((key): key is string => Boolean(key));
            if (currentLocalKeys.length > 0) await removeFoliaPlaylistEntries(playlist.id, currentLocalKeys);
            const songs = await getLocalSongs();
            const byId = new Map(songs.map(song => [song.id, song]));
            const adding = target.songIds.map(id => byId.get(id)).filter((song): song is LocalSong => Boolean(song));
            if (adding.length > 0) await addLocalSongsToFoliaPlaylist(playlist.id, adding);
        }
        if (target.name !== playlist.name) await renameFoliaPlaylist(playlist.id, target.name);
    }
    return playlists;
};

export const createLocalPlaylist = async (name: string, songs: LocalSong[] = []): Promise<LocalPlaylist> => {
    const summary = await createFoliaPlaylistFromLocalSongs(name, songs);
    const created = await toLegacySummary(summary);
    if (!created) throw new Error('Failed to create Folia playlist');
    return created;
};

export const updateLocalPlaylist = async (
    playlistId: string,
    updater: (playlist: LocalPlaylist) => LocalPlaylist
): Promise<LocalPlaylist | null> => {
    const playlist = await getFoliaPlaylist(playlistId);
    if (!playlist) return null;
    const before = toLegacy(playlist);
    const after = updater(before);
    if (after.name !== before.name) await renameFoliaPlaylist(playlistId, after.name.trim());
    const currentIds = before.songIds;
    const nextIds = [...new Set(after.songIds)];
    const currentKeyById = new Map(currentIds.map(id => [id, foliaLocalSongKey(id)]));
    const removedKeys = currentIds.filter(id => !nextIds.includes(id)).map(id => currentKeyById.get(id) as string);
    if (removedKeys.length > 0) await removeFoliaPlaylistEntries(playlistId, removedKeys);
    const songs = await getLocalSongs();
    const byId = new Map(songs.map(song => [song.id, song]));
    const added = nextIds.filter(id => !currentIds.includes(id)).map(id => byId.get(id)).filter((song): song is LocalSong => Boolean(song));
    if (added.length > 0) await addLocalSongsToFoliaPlaylist(playlistId, added);
    const fresh = await getFoliaPlaylist(playlistId);
    if (!fresh) return null;
    const freshKeys = fresh.entries.map(entry => entry.key);
    const wantedKeys = nextIds.map(id => foliaLocalSongKey(id)).filter(key => freshKeys.includes(key));
    if (wantedKeys.length === freshKeys.length && wantedKeys.some((key, index) => key !== freshKeys[index])) {
        await reorderFoliaPlaylistEntries(playlistId, wantedKeys, freshKeys);
    }
    return toLegacySummary({ ...fresh, entryCount: fresh.entries.length });
};

export const deleteLocalPlaylist = async (playlistId: string): Promise<void> => {
    await deleteFoliaPlaylist(playlistId);
};

export const canDeleteLocalPlaylist = (playlist: LocalPlaylist | null | undefined): boolean => {
    return Boolean(playlist && !playlist.isFavorite);
};

export const addSongsToLocalPlaylist = async (playlistId: string, songs: LocalSong[]): Promise<LocalPlaylist | null> => {
    const result = await addLocalSongsToFoliaPlaylist(playlistId, songs);
    if (!result) return null;
    const playlist = await getFoliaPlaylist(playlistId);
    return playlist ? toLegacy(playlist) : null;
};

export const removeSongsFromLocalPlaylist = async (playlistId: string, songIds: string[]): Promise<LocalPlaylist | null> => {
    await removeFoliaPlaylistEntries(playlistId, songIds.map(foliaLocalSongKey));
    const playlist = await getFoliaPlaylist(playlistId);
    return playlist ? toLegacy(playlist) : null;
};

export const reorderLocalPlaylistSongs = async (
    playlistId: string,
    songIds: string[]
): Promise<LocalPlaylist | null> => {
    const playlist = await getFoliaPlaylist(playlistId);
    if (!playlist) return null;
    const expected = playlist.entries.map(entry => entry.key);
    const localKeys = [...new Set(songIds)].map(foliaLocalSongKey);
    const ordered = [...localKeys, ...expected.filter(key => !localKeys.includes(key))];
    await reorderFoliaPlaylistEntries(playlistId, ordered, expected);
    const fresh = await getFoliaPlaylist(playlistId);
    return fresh ? toLegacy(fresh) : null;
};

export const getFavoriteLocalPlaylist = async (): Promise<LocalPlaylist> => {
    const playlists = await getFoliaPlaylists();
    const favorite = playlists.find(playlist => playlist.isFavorite);
    if (favorite) return toLegacy(favorite);
    const summary = await createFoliaPlaylistFromLocalSongs('Liked Songs');
    return (await toLegacySummary(summary)) as LocalPlaylist;
};

export const setLocalSongFavorite = async (song: LocalSong, shouldFavorite: boolean): Promise<LocalPlaylist | null> => {
    await setFoliaLocalSongFavorite(song, shouldFavorite);
    return getFavoriteLocalPlaylist();
};
