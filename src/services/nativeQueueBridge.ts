// src/services/nativeQueueBridge.ts
// 原生播放队列的读写口。**播放链路的真相在原生**（Android：NativePlayQueue +
// FoliaPlaybackService；iOS：FoliaPlaybackQueue + FoliaPlayback 插件），前台只下发意图、订阅状态。
//
// 分工：
//   · 前台 → 原生：播这个队列、切到第几首、设循环模式。发完就不管了。
//   · 原生 → 前台：整份状态（队列、下标、循环模式、位置、是否在播）。变了就推。
//
// 前台**不判断**「放完了该播哪首」「这次该不该换歌词」「要不要重试」—— 那些现在都在
// 原生。前台被系统冻结时这些照样发生，它回来时拉一次快照就能把界面摆正。
//
// 唯一的例外是渲染：歌词与主题要按当前曲目重新拉，因为那是界面的事（原生给的是
// songKey，怎么画由前台决定）。
//
// iOS 的能力范围小一些：它没有原生的平台取流网关，队列条目只有带现成可用地址
// （JS 已 prepare 过 / 预热过）时原生才能直接换源；没有地址时照常回退 Web 流程。
// 对调用方来说接口不变。

import { registerPlugin } from '@capacitor/core';
import { isCapacitorAndroid, isCapacitorIOS } from '../platform/runtime';
import type { NativePlaybackSnapshot } from './playbackEngine/nativePlayerPlugin';

export type NativeLoopMode = 'off' | 'all' | 'one';

export type NativeQueueEntry = {
    songKey: string;
    providerId: string;
    songId: string;
    mid: string;
    hash: string;
    albumAudioId: string;
    url: string;
    title: string;
    artist: string;
    album: string;
    coverUrl: string;
    durationSec: number;
};

/** 原生推上来的整份状态。`revision` 变了代表队列内容或下标动过。 */
export type NativeQueueState = {
    entries: NativeQueueEntry[];
    index: number;
    size: number;
    loopMode: NativeLoopMode;
    shuffle: boolean;
    revision: number;
    hasSong: boolean;
    songKey: string;
    title: string;
    artist: string;
    album: string;
    durationMs: number;
    positionMs: number;
    /** 盘上那份位置的写入时间（epoch 毫秒）；旧包或没有位置记录时缺失。仅 fromDisk 有意义。 */
    positionSavedAtMs?: number;
    playing: boolean;
    liked: boolean;
    canLike: boolean;
    providerId: string;
    serverSongId: string;
    artworkUrl: string;
    /** `url` 是原生实际加载的轨（伴奏/清唱时是 file://）；`baseUrl` 是对外的原始地址，旧包没有。 */
    nativeMedia?: NativePlaybackSnapshot & { url: string; baseUrl?: string; speed?: number };
    lyrics?: { songKey: string; lrc: string; translated: string };
    /**
     * 这份队列是从**盘上的会话快照**答上来的，不是原生此刻正在放的东西。
     *
     * 服务不在（进程刚醒、或者已经被系统收走）时原生会给这一份：队列、当前曲、上次的
     * 秒数都在，但播放器是空的 —— 前台要重新拉流，不能当成「原生还在放」直接认领。
     */
    fromDisk?: boolean;
};

type NativeQueuePlugin = {
    getQueueState: () => Promise<NativeQueueState>;
    setLoopMode: (options: { mode?: string; shuffle?: boolean }) => Promise<Record<string, unknown>>;
    setQueueMirror: (options: { queueJson?: string; index?: number }) => Promise<void>;
    /** iOS 的 FoliaPlayback 额外提供：给队列里的某一首补一条已解析地址。Android 没有这个方法。 */
    setEntryUrl?: (options: { songKey: string; url: string }) => Promise<void>;
};

const nativeQueuePlugin = registerPlugin<NativeQueuePlugin>('FoliaPlayback');
const plugin = (): NativeQueuePlugin | null =>
    (isCapacitorAndroid() || isCapacitorIOS()) ? nativeQueuePlugin : null;

/** 拉一次完整状态。非安卓返回 null，调用方按既有（Web 全流程）路径走。 */
export const readNativeQueueState = async (): Promise<NativeQueueState | null> => {
    const api = plugin();
    if (!api) return null;
    try {
        return await api.getQueueState();
    } catch (error) {
        console.warn('[nativeQueue] 读取队列状态失败', error);
        return null;
    }
};

/**
 * 下发循环模式。**原生会落盘并在之后自己按它行事** —— 不需要每次切歌都重发，
 * 也不需要前台在切歌时再确认一次。
 */
export const writeNativeLoopMode = async (
    mode: NativeLoopMode,
    shuffle?: boolean,
): Promise<boolean> => {
    const api = plugin();
    if (!api) return false;
    try {
        await api.setLoopMode(shuffle === undefined ? { mode } : { mode, shuffle });
        return true;
    } catch (error) {
        console.warn('[nativeQueue] 下发循环模式失败', error);
        return false;
    }
};

/**
 * iOS 专用：把预热好的相邻曲地址补给原生队列，原生下一首 / 锁屏切歌时就能直接接上。
 * Android 的网关自己解析地址，没有这个方法；失败静默（地址过期时原生会回退 Web 流程）。
 */
export const writeNativeQueueEntryUrl = async (songKey: string, url: string): Promise<boolean> => {
    if (!isCapacitorIOS()) return false;
    const api = plugin();
    if (!api?.setEntryUrl) return false;
    try {
        await api.setEntryUrl({ songKey, url });
        return true;
    } catch {
        return false;
    }
};
