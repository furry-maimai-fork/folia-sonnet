import { isCapacitorIOS } from '../../platform/runtime';
import { createNativeFetch } from '../../services/nativeHttpFetch';
import { errorMessage } from '../../utils/errorText';
import { createAndroidMarketBridge } from '../android/androidMarket';
import type {
    ModFfmpegStatus,
    ModMarketEntry,
    ModMarketProgress,
    ModRuntimeInfo,
    ModsListPayload,
} from '../types';
import { isIosAnimationMod } from './animationModsFilter';
import {
    clearIosModStorage,
    readInstalledIosMods,
    readIosModStorage,
    removeInstalledIosMod,
    writeInstalledIosMod,
    writeIosModStorage,
} from './iosModStorage';
import { buildModRuntimeUrls, parseIosModPackage, type InstalledIosMod } from './modPackage';

// src/mods/ios/iosModsBridge.ts
// iOS 没有 Node 模组宿主；这里给纯前端动画模组装一份浏览器内的最小宿主，把市场安装、启用状态、
// IndexedDB 存储和 Folium 客户端启动器接起来。只允许市场动画白名单里的 client-only 模组。

const EMPTY_FFMPEG: ModFfmpegStatus = { available: false, path: null, version: null, candidates: [] };
const market = createAndroidMarketBridge();
const stateListeners = new Set<(mods: ModRuntimeInfo[]) => void>();
const progressListeners = new Set<(progress: ModMarketProgress) => void>();
const runtimeUrls = new Map<string, { key: string; clientUrl: string; revoke: () => void }>();
let records: InstalledIosMod[] | null = null;
let inflightInstall: Promise<{ ok: boolean; id?: string; error?: string; mods?: ModRuntimeInfo[] }> | null = null;

const loadRecords = async (): Promise<InstalledIosMod[]> => {
    if (!records) records = await readInstalledIosMods();
    return records;
};

const emitProgress = (progress: ModMarketProgress): void => {
    progressListeners.forEach((listener) => {
        try {
            listener(progress);
        } catch (error) {
            console.warn('[IosMods] a market progress listener failed', error);
        }
    });
};

const sha256OfBytes = async (bytes: ArrayBuffer): Promise<string> => {
    const subtle = (crypto as unknown as { subtle?: SubtleCrypto }).subtle;
    if (!subtle?.digest) throw new Error('ios-mod-crypto-unavailable');
    const digest = await subtle.digest('SHA-256', bytes);
    return Array.from(new Uint8Array(digest)).map(byte => byte.toString(16).padStart(2, '0')).join('');
};

const runtimeFor = (record: InstalledIosMod): { clientUrl: string | null; error: string | null } => {
    if (!record.enabled) return { clientUrl: null, error: null };
    const cached = runtimeUrls.get(record.id);
    if (cached?.key === record.sha256) return { clientUrl: cached.clientUrl, error: null };
    if (cached) cached.revoke();
    try {
        const created = buildModRuntimeUrls(record);
        runtimeUrls.set(record.id, { key: record.sha256, clientUrl: created.clientUrl, revoke: created.revoke });
        return { clientUrl: created.clientUrl, error: null };
    } catch (error) {
        runtimeUrls.delete(record.id);
        return { clientUrl: null, error: errorMessage(error) };
    }
};

const toRuntimeInfo = (record: InstalledIosMod): ModRuntimeInfo => {
    const runtime = runtimeFor(record);
    return {
        id: record.id,
        name: typeof record.manifest.name === 'string' ? record.manifest.name : record.id,
        version: record.version,
        author: typeof record.manifest.author === 'string' ? record.manifest.author : null,
        description: typeof record.manifest.description === 'string' ? record.manifest.description : null,
        permissions: Array.isArray(record.manifest.permissions) ? record.manifest.permissions : [],
        status: runtime.error ? 'error' : (record.enabled ? 'loaded' : 'disabled'),
        error: runtime.error,
        enabled: record.enabled,
        trustStale: false,
        signature: { status: 'unsigned', reason: null, keyId: null, keyLabel: null, signedAt: null },
        devSource: false,
        experimental: Array.isArray(record.manifest.experimental) ? record.manifest.experimental : [],
        embedOrigins: Array.isArray(record.manifest.embedOrigins) ? record.manifest.embedOrigins : [],
        folia: typeof record.manifest.folia === 'string' ? record.manifest.folia : null,
        hasMain: false,
        clientUrl: runtime.clientUrl,
        loadOrder: null,
        folium: record.manifest.folium === 2 ? 2 : 1,
        tier: 'user',
        kind: 'standard',
        contexts: null,
        locales: null,
        repository: typeof record.manifest.repository === 'string' ? record.manifest.repository : null,
        bugs: typeof record.manifest.bugs === 'string' ? record.manifest.bugs : null,
        uninstallable: true,
    };
};

const listRuntimeMods = async (): Promise<ModRuntimeInfo[]> => (
    (await loadRecords()).map(toRuntimeInfo).sort((left, right) => left.id.localeCompare(right.id))
);

const emit = (mods: ModRuntimeInfo[]): void => {
    stateListeners.forEach((listener) => {
        try {
            listener(mods);
        } catch (error) {
            console.warn('[IosMods] a state listener failed', error);
        }
    });
};

const listMods = async (): Promise<ModsListPayload> => ({
    mods: await listRuntimeMods(),
    ffmpeg: EMPTY_FFMPEG,
    directories: [],
    startSkipped: false,
});

const setModEnabled = async (modId: string, enabled: boolean): Promise<{ ok: boolean; error?: string; mods: ModRuntimeInfo[] }> => {
    const all = await loadRecords();
    const index = all.findIndex(record => record.id === modId);
    if (index < 0) return { ok: false, error: 'mod-not-found', mods: await listRuntimeMods() };
    const current = all[index];
    if (!enabled) {
        const cached = runtimeUrls.get(modId);
        if (cached) cached.revoke();
        runtimeUrls.delete(modId);
    }
    const updated: InstalledIosMod = { ...current, enabled, updatedAt: Date.now() };
    try {
        await writeInstalledIosMod(updated);
    } catch (error) {
        return { ok: false, error: errorMessage(error), mods: await listRuntimeMods() };
    }
    all[index] = updated;
    const mods = await listRuntimeMods();
    emit(mods);
    return { ok: true, mods };
};

const uninstallMod = async (modId: string): Promise<{ ok: boolean; error?: string; mods: ModRuntimeInfo[] }> => {
    const all = await loadRecords();
    if (!all.some(record => record.id === modId)) return { ok: false, error: 'mod-not-found', mods: await listRuntimeMods() };
    const cached = runtimeUrls.get(modId);
    if (cached) cached.revoke();
    runtimeUrls.delete(modId);
    try {
        await removeInstalledIosMod(modId);
        await clearIosModStorage(modId);
    } catch (error) {
        return { ok: false, error: errorMessage(error), mods: await listRuntimeMods() };
    }
    records = all.filter(record => record.id !== modId);
    const mods = await listRuntimeMods();
    emit(mods);
    return { ok: true, mods };
};

const installEntry = async (entry: ModMarketEntry): Promise<{ ok: boolean; id?: string; error?: string }> => {
    const response = await createNativeFetch(180_000, 8 * 1024 * 1024)(entry.download.url);
    if (!response.ok) throw new Error(`market-http:${response.status}`);
    const bytes = await response.arrayBuffer();
    if (entry.download.size !== null && bytes.byteLength !== entry.download.size) throw new Error('market-size-mismatch');
    emitProgress({ id: entry.id, phase: 'verify' });
    if (await sha256OfBytes(bytes) !== entry.download.sha256) throw new Error('market-checksum-mismatch');
    emitProgress({ id: entry.id, phase: 'install' });
    const installed = parseIosModPackage(new Uint8Array(bytes), entry);
    const all = await loadRecords();
    const previous = all.find(record => record.id === entry.id);
    if (previous) {
        const cached = runtimeUrls.get(entry.id);
        if (cached && cached.key !== installed.sha256) {
            cached.revoke();
            runtimeUrls.delete(entry.id);
        }
        installed.installedAt = previous.installedAt;
    }
    await writeInstalledIosMod(installed);
    if (previous) all[all.indexOf(previous)] = installed;
    else all.push(installed);
    all.sort((left, right) => left.id.localeCompare(right.id));
    emitProgress({ id: entry.id, phase: 'done' });
    emit(await listRuntimeMods());
    return { ok: true, id: installed.id };
};

const installFromMarket = async (modId: string): Promise<{ ok: boolean; id?: string; error?: string; mods?: ModRuntimeInfo[] }> => {
    if (!/^[a-z0-9][a-z0-9-]*$/.test(modId)) return { ok: false, error: 'market-mod-not-found' };
    if (inflightInstall) return inflightInstall;
    inflightInstall = (async () => {
        try {
            const catalog = await market.getMarketCatalog({ force: false });
            if (!catalog.ok) return { ok: false, error: catalog.error };
            const entry = catalog.catalog.mods.find(candidate => candidate.id === modId);
            if (!entry) return { ok: false, error: 'market-mod-not-found' };
            if (!isIosAnimationMod(entry) || entry.hasMain) return { ok: false, error: 'ios-animation-only' };
            emitProgress({ id: modId, phase: 'download', received: 0, total: entry.download.size });
            const result = await installEntry(entry);
            if (!result.ok) {
                emitProgress({ id: modId, phase: 'error', error: result.error });
                return result;
            }
            return { ...result, mods: await listRuntimeMods() };
        } catch (error) {
            const message = errorMessage(error);
            emitProgress({ id: modId, phase: 'error', error: message });
            return { ok: false, error: message };
        } finally {
            inflightInstall = null;
        }
    })();
    return inflightInstall;
};

const invokeModStorage = async (
    modId: string,
    operation: string,
    key?: string,
    value?: unknown,
): Promise<{ ok: boolean; result?: unknown; error?: string }> => {
    try {
        const data = await readIosModStorage(modId);
        switch (operation) {
            case 'get': return { ok: true, result: key === undefined ? null : data[key] ?? null };
            case 'has': return { ok: true, result: key !== undefined && Object.prototype.hasOwnProperty.call(data, key) };
            case 'keys': return { ok: true, result: Object.keys(data) };
            case 'set': {
                if (key === undefined) return { ok: false, error: 'storage-key-required' };
                data[key] = value;
                await writeIosModStorage(modId, data);
                return { ok: true };
            }
            case 'delete': {
                const next = Object.fromEntries(Object.entries(data).filter(([entryKey]) => entryKey !== key));
                await writeIosModStorage(modId, next);
                return { ok: true };
            }
            default: return { ok: false, error: 'unsupported-storage-operation' };
        }
    } catch (error) {
        return { ok: false, error: errorMessage(error) };
    }
};

const invokeModNetFetch = async (
    _modId: string,
    url: string,
    init: unknown,
): Promise<{ ok: boolean; result?: unknown; error?: string }> => {
    try {
        const response = await createNativeFetch(30_000, 8 * 1024 * 1024)(url, init ?? {});
        const headers: Record<string, string> = {};
        response.headers.forEach((value, key) => { headers[key] = value; });
        const body = await response.text();
        return {
            ok: true,
            result: { status: response.status, statusText: response.statusText, headers, body },
        };
    } catch (error) {
        return { ok: false, error: errorMessage(error) };
    }
};

const unsupported = () => Promise.resolve({ ok: false, error: 'unsupported-on-ios' });
const noSubscription = (): (() => void) => () => {};

export const installIosWebModsBridge = (): void => {
    if (typeof window === 'undefined' || !isCapacitorIOS()) return;
    const target = window as unknown as { electron?: Record<string, unknown> };
    if (target.electron?.mods) return;
    const bridge = {
        listMods,
        setModEnabled,
        reloadMods: async () => {
            runtimeUrls.forEach(cached => cached.revoke());
            runtimeUrls.clear();
            return { mods: await listRuntimeMods() };
        },
        cancelExport: () => Promise.resolve({ ok: true }),
        invokeModRpc: () => Promise.resolve({ ok: false, error: 'unsupported-on-ios' }),
        invokeModStorage,
        invokeModSecrets: unsupported,
        invokeModNetFetch,
        invokeModPickFile: unsupported,
        invokeModRestoreFile: unsupported,
        invokeModReleaseFile: unsupported,
        pushRuntimeSnapshot: () => Promise.resolve({ ok: true }),
        getFfmpegStatus: () => Promise.resolve({ ffmpeg: EMPTY_FFMPEG }),
        openModsDirectory: unsupported,
        installModFromZip: unsupported,
        installModFromZipFile: unsupported,
        installModFromPickedZip: unsupported,
        deleteMod: uninstallMod,
        uninstallMod,
        allowExpiredModRange: unsupported,
        revokeExpiredModRange: unsupported,
        getMarketCatalog: market.getMarketCatalog,
        getMarketReadme: market.getMarketReadme,
        installFromMarket,
        onMarketProgress: (listener: (progress: ModMarketProgress) => void) => {
            progressListeners.add(listener);
            return () => progressListeners.delete(listener);
        },
        onModsStateChanged: (listener: (mods: ModRuntimeInfo[]) => void) => {
            stateListeners.add(listener);
            return () => stateListeners.delete(listener);
        },
        onExportProgress: noSubscription,
        onModLog: noSubscription,
        onModRpcMessage: noSubscription,
        onModSecretChanged: noSubscription,
        getModCallStats: () => Promise.resolve({ stats: {} }),
        reportModsStartSettled: () => Promise.resolve({ ok: true }),
        reportModsStartAlive: () => Promise.resolve({ ok: true }),
        getModStorageUsage: unsupported,
        clearModCache: unsupported,
        getSourceStates: () => Promise.resolve({
            ok: true, states: {}, sources: [], hasSourceMods: false, sourcesOnboarding: false,
        }),
        onSourceStatesChanged: noSubscription,
        onSourcesStopping: noSubscription,
    };
    target.electron = { ...(target.electron ?? {}), mods: bridge };
};
