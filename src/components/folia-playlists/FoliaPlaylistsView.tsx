import React, { useMemo, useRef, useState } from 'react';
import { useTranslation } from 'react-i18next';
import { Download, FileUp, ListMusic, ListPlus, Loader2, Play, Plus, RefreshCw, Trash2, Upload } from 'lucide-react';
import type { LocalSong, SongResult, Theme } from '../../types';
import type { FoliaPlaylistEntry } from '../../types/foliaPlaylist';
import { useFoliaPlaylistContent, useFoliaPlaylistsStore } from '../../stores/useFoliaPlaylistsStore';
import { deleteFoliaPlaylist, removeFoliaPlaylistEntries } from '../../services/foliaPlaylist/foliaPlaylistService';
import { getFoliaEntryLocalSongId } from '../../utils/foliaPlaylistEntries';
import { Button } from '../ui';
import {
    openFoliaExportDialog,
    openFoliaPlaylistDialog,
    openFoliaTransferDialog,
    requestFoliaPlaylistImport,
} from './foliaPlaylistDialogStore';
import { setStatusMessage } from '../../stores/useStatusMessageStore';

// src/components/folia-playlists/FoliaPlaylistsView.tsx
// The Folia playlist home: cards for every aggregated playlist, the selected playlist's mixed-source
// rows, and the create / reorder / import / export / refresh-from-origin actions.
type Props = {
    localSongs: readonly LocalSong[];
    isDaylight: boolean;
    theme?: Theme;
    onPlaySong?: (song: SongResult, queue?: SongResult[]) => void;
    onPlayAll?: (songs: SongResult[]) => void;
    onAddAllToQueue?: (songs: SongResult[]) => void;
    compact?: boolean;
};

const FoliaPlaylistsView: React.FC<Props> = ({ localSongs, isDaylight, onPlaySong, onPlayAll, onAddAllToQueue, compact = false }) => {
    const { t } = useTranslation();
    const playlists = useFoliaPlaylistsStore(state => state.playlists);
    const isLoaded = useFoliaPlaylistsStore(state => state.isLoaded);
    const [selectedId, setSelectedId] = useState<string | null>(null);
    const activeId = selectedId && playlists.some(playlist => playlist.id === selectedId)
        ? selectedId
        : playlists.find(playlist => playlist.isFavorite)?.id ?? playlists[0]?.id ?? null;
    const { playlist } = useFoliaPlaylistContent(activeId);
    const fileRef = useRef<HTMLInputElement>(null);
    const rows = useMemo(() => (playlist?.entries ?? []).map(entry => ({ entry, song: entry.song })), [playlist]);
    const tracks = rows.map(row => row.song);
    const panelBg = isDaylight ? 'bg-white/85' : 'bg-zinc-950/75';
    const cardBg = isDaylight ? 'bg-white/80 hover:bg-white' : 'bg-white/[0.06] hover:bg-white/[0.1]';

    const importFile = async (file: File | undefined) => {
        if (!file) return;
        const outcome = await requestFoliaPlaylistImport(file);
        if (outcome.playlistName) {
            setStatusMessage({ type: 'success', text: t('foliaPlaylistFile.imported', { name: outcome.playlistName, count: outcome.count }) });
            void useFoliaPlaylistsStore.getState().refresh();
        }
    };

    const removeEntry = async (entry: FoliaPlaylistEntry) => {
        if (!activeId) return;
        await removeFoliaPlaylistEntries(activeId, [entry.key]);
        void useFoliaPlaylistsStore.getState().refresh();
    };

    const removePlaylist = async (playlistId: string) => {
        if (!window.confirm(t('localMusic.deletePlaylistMessage'))) return;
        await deleteFoliaPlaylist(playlistId);
        void useFoliaPlaylistsStore.getState().refresh();
    };

    return (
        <div className={`flex h-full min-h-0 w-full flex-col gap-3 overflow-hidden rounded-3xl p-4 ${panelBg}`} style={{ color: 'var(--text-primary)' }}>
            <div className="flex flex-wrap items-center gap-2">
                <ListMusic size={18} />
                <h2 className="mr-auto text-base font-semibold">{t('home.foliaTitle')}</h2>
                <Button variant="fill" onClick={() => openFoliaPlaylistDialog('create')}><Plus size={14} />{t('localMusic.createPlaylist')}</Button>
                <Button variant="fill" onClick={() => openFoliaPlaylistDialog('reorder')} disabled={playlists.filter(item => !item.isFavorite).length < 2}>{t('home.foliaReorderPlaylists')}</Button>
                <Button variant="fill" onClick={() => fileRef.current?.click()}><FileUp size={14} />{t('localMusic.importPlaylist')}</Button>
                <input
                    ref={fileRef}
                    type="file"
                    accept=".json,.m3u,.m3u8,application/json,audio/x-mpegurl"
                    className="hidden"
                    onChange={event => { void importFile(event.target.files?.[0]); event.target.value = ''; }}
                />
                {activeId && playlist && (
                    <>
                        <Button variant="fill" onClick={() => openFoliaExportDialog(activeId)}><Download size={14} />{t('foliaPlaylistFile.export')}</Button>
                        {playlist.origin && (
                            <Button variant="fill" onClick={() => openFoliaTransferDialog({ mode: 'refresh', playlistId: activeId })}>
                                <RefreshCw size={14} />{t('foliaTransfer.refresh')}
                            </Button>
                        )}
                    </>
                )}
            </div>

            {!isLoaded ? (
                <div className="flex flex-1 items-center justify-center gap-2 text-sm opacity-60"><Loader2 size={16} className="animate-spin" />{t('localMusic.loading')}</div>
            ) : playlists.length === 0 ? (
                <div className="flex flex-1 items-center justify-center text-sm opacity-60">{t('home.foliaEmpty')}</div>
            ) : (
                <div className="flex min-h-0 flex-1 flex-col gap-3 overflow-hidden md:flex-row">
                    <div className={`flex shrink-0 flex-col gap-2 overflow-y-auto ${compact ? 'md:w-56' : 'md:w-72'}`}>
                        {playlists.map(playlistItem => {
                            const active = playlistItem.id === activeId;
                            return (
                                <div key={playlistItem.id} className={`group flex items-center gap-2 rounded-2xl border p-2 transition-colors ${active ? 'border-[var(--accent)]' : 'border-transparent'} ${cardBg}`}>
                                    <button type="button" className="flex min-w-0 flex-1 items-center gap-2 text-left" onClick={() => setSelectedId(playlistItem.id)}>
                                        {playlistItem.coverUrl
                                            ? <img src={playlistItem.coverUrl} alt="" className="h-11 w-11 rounded-xl object-cover" />
                                            : <span className="grid h-11 w-11 place-items-center rounded-xl bg-black/10"><ListMusic size={20} /></span>}
                                        <span className="min-w-0 flex-1">
                                            <span className="block truncate text-sm font-medium">{playlistItem.isFavorite ? t('localMusic.favoritePlaylist') : playlistItem.name}</span>
                                            <span className="block text-xs opacity-55">{t('localPlaylistOrder.songCount', { count: playlistItem.entryCount })}</span>
                                        </span>
                                    </button>
                                    {!playlistItem.isFavorite && (
                                        <button type="button" aria-label={t('localMusic.deletePlaylist')} className="rounded-lg p-1.5 opacity-50 hover:opacity-100" onClick={() => { void removePlaylist(playlistItem.id); }}>
                                            <Trash2 size={14} />
                                        </button>
                                    )}
                                </div>
                            );
                        })}
                    </div>
                    <div className="flex min-h-0 min-w-0 flex-1 flex-col rounded-2xl border border-white/10 p-2">
                        <div className="mb-1 flex items-center gap-2 px-1">
                            <span className="mr-auto text-xs opacity-60">{t('localPlaylistOrder.songCount', { count: rows.length })}</span>
                            {tracks.length > 0 && onPlayAll && (
                                <Button variant="primary" onClick={() => onPlayAll(tracks)}><Play size={14} />{t('playlist.playAll')}</Button>
                            )}
                            {tracks.length > 0 && onAddAllToQueue && (
                                <Button variant="fill" onClick={() => onAddAllToQueue(tracks)}><ListPlus size={14} />{t('playlist.addAllToQueue')}</Button>
                            )}
                        </div>
                        <div className="min-h-0 flex-1 overflow-y-auto">
                            {rows.length === 0 ? (
                                <div className="flex h-full items-center justify-center p-6 text-sm opacity-55">{t('home.foliaEmpty')}</div>
                            ) : rows.map(({ entry, song }, index) => (
                                <div key={entry.key} className="flex items-center gap-2 rounded-xl px-2 py-1.5 text-sm hover:bg-white/5">
                                    <span className="w-6 text-right text-xs opacity-40">{index + 1}</span>
                                    <button type="button" className="flex min-w-0 flex-1 items-center gap-2 text-left" onClick={() => onPlaySong?.(song, tracks)} disabled={!onPlaySong}>
                                        <span className="truncate">{song.name}</span>
                                        {entry.originalKey && <span className="shrink-0 rounded bg-amber-500/15 px-1.5 text-[10px] text-amber-500" title={t('foliaTransfer.swappedFrom', { source: entry.originalKey })}>{t('foliaPlaylist.swapped')}</span>}
                                    </button>
                                    <button type="button" aria-label={t('ui.remove')} className="rounded p-1 opacity-50 hover:opacity-100" onClick={() => { void removeEntry(entry); }}>
                                        <Trash2 size={13} />
                                    </button>
                                </div>
                            ))}
                        </div>
                    </div>
                </div>
            )}
        </div>
    );
};

export default FoliaPlaylistsView;
