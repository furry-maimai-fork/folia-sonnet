import { registerPlugin } from '@capacitor/core';
import type { ModMarketCatalog, ModMarketCatalogResult, ModMarketProgress, ModRuntimeInfo } from '../types';
import { FOLIUM_MARKET_ORIGIN } from '../folium/shared';
import { createNativeFetch } from '../../services/nativeHttpFetch';

// src/mods/android/androidMarket.ts
// Read-only mod-market bridge for the Android WebView. The desktop main process owns the market there;
// Android has no Electron main process, so the catalogue is fetched through the native OkHttp bridge
// and normalised into the same shape the upstream mods window consumes.

const CATALOG_TTL_MS = 10 * 60 * 1000;
const origin = FOLIUM_MARKET_ORIGIN;
let memory: { catalog: ModMarketCatalog; fetchedAt: number } | null = null;
let inflight: Promise<ModMarketCatalogResult> | null = null;

const text = (value: unknown): string | null => (typeof value === 'string' && value.trim() ? value.trim() : null);
const strings = (value: unknown): string[] => (Array.isArray(value) ? value.filter((item): item is string => typeof item === 'string') : []);
const absolute = (value: unknown, prefix: string): string | null => {
    if (typeof value !== 'string') return null;
    try {
        const url = new URL(value, origin);
        return url.origin === origin && url.pathname.startsWith(prefix) && !url.pathname.includes('..') ? url.href : null;
    } catch { return null; }
};
const https = (value: unknown): string | null => {
    if (typeof value !== 'string') return null;
    try { const url = new URL(value); return url.protocol === 'https:' && !url.username && !url.password ? url.href : null; } catch { return null; }
};
const owners = (value: unknown) => (Array.isArray(value) ? value : []).map((owner) => {
    if (typeof owner === 'string' && owner.trim()) return { login: owner.trim(), url: null };
    if (!owner || typeof owner !== 'object') return null;
    const raw = owner as { login?: unknown; url?: unknown };
    const login = text(raw.login);
    return login ? { login, url: https(raw.url) } : null;
}).filter((owner): owner is { login: string; url: string | null } => owner !== null);

const normalize = (raw: any): ModMarketCatalog | null => {
    if (!raw || raw.format !== 'folium-market-catalog' || !Array.isArray(raw.mods)) return null;
    const mods = raw.mods.flatMap((entry: any) => {
        const id = text(entry?.id);
        const version = text(entry?.version);
        const downloadUrl = absolute(entry?.download?.url, '/downloads/');
        const sha256 = text(entry?.download?.sha256);
        const digest = text(entry?.digest);
        if (!id || !version || !downloadUrl || !sha256 || !digest) return [];
        const previewUrl = absolute(entry?.preview?.url, '/previews/');
        const repository = https(entry.repository) ?? https(entry.source);
        return [{
            id, name: text(entry.name) ?? id, version,
            author: text(entry.author), description: text(entry.description),
            origin: entry.origin === 'official' ? 'official' : 'community',
            channel: entry.channel === 'beta' ? 'beta' : 'release',
            kind: entry.kind === 'source' ? 'source' : 'standard',
            category: text(entry.category), tags: strings(entry.tags), permissions: strings(entry.permissions),
            experimental: strings(entry.experimental), embedOrigins: strings(entry.embedOrigins), depends: strings(entry.depends),
            folia: text(entry.folia), hasMain: entry.hasMain === true, owners: owners(entry.owners),
            source: https(entry.source), repository, bugs: https(entry.bugs) ?? null,
            readmeUrl: absolute(entry.readme, '/readmes/'), keyLabel: text(entry.keyLabel), keyId: text(entry.keyId),
            signedAt: text(entry.signedAt), addedAt: text(entry.addedAt), updatedAt: text(entry.updatedAt ?? entry.signedAt),
            digest, download: { url: downloadUrl, sha256, size: Number.isFinite(Number(entry.download?.size)) ? Number(entry.download.size) : null },
            preview: previewUrl ? { url: previewUrl, width: Number(entry.preview?.width) || null, height: Number(entry.preview?.height) || null } : null,
            page: `${origin}/#mod-${id}`, hostRange: 'ok', communityBlocked: false,
        }];
    });
    const awesome = (Array.isArray(raw.awesome) ? raw.awesome : []).flatMap((entry: any) => {
        const id = text(entry?.id);
        const url = https(entry?.url);
        if (!id || !url) return [];
        const dl = entry.download && typeof entry.download === 'object' ? entry.download : null;
        return [{
            id, name: text(entry.name) ?? id, kind: ['source', 'plugin', 'app', 'tool', 'other'].includes(entry.kind) ? entry.kind : 'other',
            category: text(entry.category), description: text(entry.description), url,
            homepage: https(entry.homepage), bugs: https(entry.bugs) ?? null, owners: owners(entry.owners),
            tags: strings(entry.tags), addedAt: text(entry.addedAt), updatedAt: text(entry.updatedAt ?? entry.addedAt),
            download: dl && https(dl.url) && text(dl.sha256) && text(dl.version) ? {
                url: https(dl.url)!, sha256: text(dl.sha256)!, size: Number(dl.size) || 0,
                version: text(dl.version)!, tag: text(dl.tag) ?? '', publishedAt: text(dl.publishedAt), releasePage: text(dl.releasePage) ?? url,
            } : null, communityBlocked: false,
        }];
    });
    return {
        version: Number(raw.version) || null, commit: text(raw.commit), origin,
        categories: (Array.isArray(raw.categories) ? raw.categories : []).map((category: any) => ({
            id: String(category.id), label: { 'zh-CN': String(category.label?.['zh-CN'] ?? category.label?.zh ?? category.id), en: String(category.label?.en ?? category.id) },
        })),
        mods, awesome,
    };
};

const fetchJson = async (force: boolean): Promise<ModMarketCatalogResult> => {
    if (!force && memory && Date.now() - memory.fetchedAt < CATALOG_TTL_MS) {
        return { ok: true, catalog: memory.catalog, fetchedAt: memory.fetchedAt, stale: false };
    }
    if (inflight) return inflight;
    inflight = (async (): Promise<ModMarketCatalogResult> => {
        try {
            const send = createNativeFetch(15_000, 8 * 1024 * 1024);
            const response = await send(`${origin}/catalog.json`, { headers: { accept: 'application/json' }, cache: 'no-store' });
            if (!response.ok) return { ok: false, error: `market-http:${response.status}` };
            const catalog = normalize(await response.json());
            if (!catalog) return { ok: false, error: 'market-catalog-format' };
            memory = { catalog, fetchedAt: Date.now() };
            return { ok: true, catalog, fetchedAt: memory.fetchedAt, stale: false };
        } catch (error) {
            const reason = error instanceof Error ? error.message : String(error);
            return memory
                ? { ok: true, catalog: memory.catalog, fetchedAt: memory.fetchedAt, stale: true, error: reason }
                : { ok: false, error: reason };
        } finally { inflight = null; }
    })();
    return inflight;
};

interface AndroidInstallPlugin {
    installModFromZipFile(options: { name: string; base64: string }): Promise<{ ok?: boolean; id?: string; error?: string; result?: { ok?: boolean; id?: string; error?: string } }>;
    deleteMod(options: { modId: string }): Promise<{ ok?: boolean; error?: string; result?: unknown }>;
    listMods(): Promise<{ ok?: boolean; result?: { mods?: ModRuntimeInfo[] }; mods?: ModRuntimeInfo[]; error?: string }>;
}
const FoliaMods = registerPlugin<AndroidInstallPlugin>('FoliaMods');
const progressListeners = new Set<(progress: ModMarketProgress) => void>();
const progress = (id: string, phase: ModMarketProgress['phase'], extra: Record<string, unknown> = {}) => {
    progressListeners.forEach((listener) => { try { listener({ id, phase, ...extra } as ModMarketProgress); } catch { /* one listener */ } });
};
const sha256 = async (bytes: ArrayBuffer): Promise<string> => {
    const digest = await crypto.subtle.digest('SHA-256', bytes);
    return [...new Uint8Array(digest)].map(byte => byte.toString(16).padStart(2, '0')).join('');
};
const bytesToBase64 = (bytes: Uint8Array): Promise<string> => new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onerror = () => reject(reader.error ?? new Error('base64-failed'));
    reader.onload = () => resolve(String(reader.result).split(',')[1] ?? '');
    reader.readAsDataURL(new Blob([bytes]));
});
const listInstalled = async (): Promise<ModRuntimeInfo[]> => {
    const envelope = await FoliaMods.listMods();
    const payload = envelope?.result ?? envelope;
    return Array.isArray(payload?.mods)
        ? payload.mods.map((mod) => ({
            ...mod,
            tier: mod.tier ?? 'user',
            uninstallable: mod.uninstallable ?? true,
            communityBlocked: mod.communityBlocked ?? false,
            sources: mod.sources ?? [],
            sourcesOff: mod.sourcesOff ?? false,
        } as ModRuntimeInfo))
        : [];
};

export const createAndroidMarketBridge = () => ({
    getMarketCatalog: (options?: { force?: boolean }) => fetchJson(Boolean(options?.force)),
    getMarketReadme: async (url: string): Promise<{ ok: boolean; text?: string; error?: string }> => {
        const link = absolute(url, '/readmes/');
        if (!link) return { ok: false, error: 'market-readme-url' };
        try {
            const response = await createNativeFetch(15_000, 256 * 1024)(link);
            return response.ok ? { ok: true, text: await response.text() } : { ok: false, error: `market-http:${response.status}` };
        } catch (error) { return { ok: false, error: error instanceof Error ? error.message : String(error) }; }
    },
    installFromMarket: async (modId: string): Promise<{ ok: boolean; id?: string; error?: string; mods?: ModRuntimeInfo[] }> => {
        if (typeof modId !== 'string' || !/^[a-z0-9][a-z0-9-]*$/.test(modId)) return { ok: false, error: 'market-mod-not-found' };
        try {
            const loaded = await fetchJson(false);
            const entry = loaded.ok ? loaded.catalog.mods.find((mod) => mod.id === modId) : undefined;
            if (!entry) { progress(modId, 'error', { error: 'market-mod-not-found' }); return { ok: false, error: 'market-mod-not-found' }; }
            progress(modId, 'download', { received: 0, total: entry.download.size });
            const response = await createNativeFetch(180_000, 64 * 1024 * 1024)(entry.download.url);
            if (!response.ok) throw new Error(`market-http:${response.status}`);
            const bytes = await response.arrayBuffer();
            if (entry.download.size !== null && bytes.byteLength !== entry.download.size) throw new Error('market-size-mismatch');
            progress(modId, 'verify');
            if (await sha256(bytes) !== entry.download.sha256) throw new Error('market-checksum-mismatch');
            progress(modId, 'install');
            const base64 = await bytesToBase64(new Uint8Array(bytes));
            const envelope = await FoliaMods.installModFromZipFile({ name: `${entry.id}-${entry.version}.zip`, base64 });
            const result = envelope?.result ?? envelope;
            if (!result?.ok) throw new Error(result?.error ?? 'install-failed');
            const mods = await listInstalled();
            progress(modId, 'done');
            return { ok: true, id: entry.id, mods };
        } catch (error) {
            const reason = error instanceof Error ? error.message : String(error);
            progress(modId, 'error', { error: reason });
            return { ok: false, error: reason };
        }
    },
    uninstallMod: async (modId: string): Promise<{ ok: boolean; error?: string; mods?: ModRuntimeInfo[] }> => {
        try {
            const envelope = await FoliaMods.deleteMod({ modId });
            if (envelope?.ok === false) return { ok: false, error: envelope.error ?? 'delete-failed' };
            return { ok: true, mods: await listInstalled() };
        } catch (error) { return { ok: false, error: error instanceof Error ? error.message : String(error) }; }
    },
    allowExpiredModRange: async () => ({ ok: false, error: 'unsupported-on-android' }),
    revokeExpiredModRange: async () => ({ ok: false, error: 'unsupported-on-android' }),
    onMarketProgress: (callback: (value: ModMarketProgress) => void) => {
        progressListeners.add(callback);
        return () => { progressListeners.delete(callback); };
    },
});
