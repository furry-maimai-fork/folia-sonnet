import { strFromU8, unzipSync } from 'fflate';
import type { ModMarketEntry } from '../types';

// src/mods/ios/modPackage.ts
// 校验并解包 iOS 市场里的纯前端动画模组：只收客户端模组，JS 文件在运行时改写成 blob 模块。

export interface IosModManifest {
    id: string;
    name: string;
    version: string;
    author?: string;
    description?: string;
    client: string;
    preview?: string;
    permissions?: string[];
    experimental?: string[];
    embedOrigins?: string[];
    folia?: string;
    folium?: number;
    repository?: string;
    bugs?: string;
    main?: string;
}

export interface InstalledIosMod {
    id: string;
    version: string;
    sha256: string;
    manifest: IosModManifest;
    /** 模组根目录内的文件，键为不带前导斜杠的相对路径。 */
    files: Record<string, Uint8Array>;
    enabled: boolean;
    installedAt: number;
    updatedAt: number;
}

type InstallEntry = Pick<ModMarketEntry, 'id' | 'version' | 'download'>;

const normalizeZipEntry = (name: string): string | null => {
    if (!name || name.startsWith('/') || name.includes('\\')) return null;
    const segments = name.split('/').filter(Boolean);
    if (segments.length === 0 || segments.some(segment => segment === '..' || segment === '.')) return null;
    return segments.join('/');
};

/**
 * 解出一个市场包。返回的是可直接交给存储的完整记录；不满足 iOS 纯客户端限制的包会抛错。
 */
export const parseIosModPackage = (zipBytes: Uint8Array, entry: InstallEntry): InstalledIosMod => {
    const raw = unzipSync(zipBytes);
    const normalized: Array<[string, Uint8Array]> = [];
    for (const [rawName, bytes] of Object.entries(raw)) {
        if (rawName.endsWith('/')) continue;
        const name = normalizeZipEntry(rawName);
        if (!name) throw new Error('ios-mod-invalid-path');
        if (name === '__MACOSX' || name.startsWith('__MACOSX/')) continue;
        normalized.push([name, bytes]);
    }
    if (normalized.length === 0) throw new Error('ios-mod-empty-package');

    // 市场包统一是「模组目录/…」；兼容直接放在 zip 根目录的本地包。
    const manifestEntry = normalized
        .filter(([name]) => name === 'mod.json' || name.endsWith('/mod.json'))
        .sort(([left], [right]) => left.split('/').length - right.split('/').length).at(0);
    if (!manifestEntry) throw new Error('ios-mod-missing-manifest');
    const manifestName = manifestEntry[0];
    const rootPrefix = manifestName === 'mod.json' ? '' : manifestName.slice(0, -'mod.json'.length);

    let parsedManifest: unknown;
    try {
        parsedManifest = JSON.parse(strFromU8(manifestEntry[1]));
    } catch {
        throw new Error('ios-mod-invalid-manifest');
    }
    if (!parsedManifest || typeof parsedManifest !== 'object') throw new Error('ios-mod-invalid-manifest');
    const rawManifest = parsedManifest as Record<string, unknown>;
    if (typeof rawManifest.id !== 'string' || !/^[a-z0-9][a-z0-9-]*$/.test(rawManifest.id)) {
        throw new Error('ios-mod-invalid-id');
    }
    if (rawManifest.id !== entry.id || rawManifest.version !== entry.version) throw new Error('ios-mod-manifest-mismatch');
    if ((typeof rawManifest.main === 'string' && rawManifest.main !== '') || typeof rawManifest.client !== 'string' || rawManifest.client === '') {
        throw new Error('ios-mod-client-only-required');
    }
    const manifest = rawManifest as unknown as IosModManifest;
    if (!/\.(?:mjs|js)$/i.test(manifest.client)) throw new Error('ios-mod-client-entry-invalid');

    const files: Record<string, Uint8Array> = {};
    for (const [name, bytes] of normalized) {
        if (rootPrefix && !name.startsWith(rootPrefix)) continue;
        const relative = rootPrefix ? name.slice(rootPrefix.length) : name;
        if (!relative || relative.includes('..')) continue;
        files[relative] = bytes;
    }
    if (!Object.prototype.hasOwnProperty.call(files, manifest.client)) throw new Error('ios-mod-client-missing');

    const now = Date.now();
    return {
        id: manifest.id,
        version: manifest.version,
        sha256: entry.download.sha256,
        manifest,
        files,
        enabled: true,
        installedAt: now,
        updatedAt: now,
    };
};

const MIME_BY_EXTENSION: Record<string, string> = {
    '.js': 'text/javascript',
    '.mjs': 'text/javascript',
    '.json': 'application/json',
    '.css': 'text/css',
    '.html': 'text/html',
    '.svg': 'image/svg+xml',
    '.png': 'image/png',
    '.jpg': 'image/jpeg',
    '.jpeg': 'image/jpeg',
    '.webp': 'image/webp',
    '.gif': 'image/gif',
    '.woff': 'font/woff',
    '.woff2': 'font/woff2',
    '.ttf': 'font/ttf',
    '.otf': 'font/otf',
    '.mp3': 'audio/mpeg',
    '.ogg': 'audio/ogg',
    '.wav': 'audio/wav',
    '.glb': 'model/gltf-binary',
    '.gltf': 'model/gltf+json',
};

const mimeOf = (path: string): string => {
    const dot = path.lastIndexOf('.');
    return (dot >= 0 ? MIME_BY_EXTENSION[path.slice(dot).toLowerCase()] : undefined) ?? 'application/octet-stream';
};

/** 把相对于当前模块的 import 说明符解析成模组根目录内的路径。 */
export const resolveModModulePath = (specifier: string, fromFile: string, hasFile: (path: string) => boolean): string | null => {
    if (!specifier.startsWith('.')) return null;
    const clean = specifier.split(/[?#]/)[0];
    const base = fromFile.includes('/') ? fromFile.slice(0, fromFile.lastIndexOf('/')) : '';
    const parts = base ? base.split('/') : [];
    for (const part of clean.split('/')) {
        if (part === '' || part === '.') continue;
        if (part === '..') {
            if (parts.length === 0) return null;
            parts.pop();
            continue;
        }
        parts.push(part);
    }
    const resolved = parts.join('/');
    for (const candidate of [resolved, `${resolved}.js`, `${resolved}.mjs`, `${resolved}/index.js`, `${resolved}/index.mjs`]) {
        if (candidate && hasFile(candidate)) return candidate;
    }
    return null;
};

/**
 * 把浏览器无法解析的模组内相对路径改成 blob URL。`new URL('./asset', import.meta.url)` 也替换成
 * asset blob URL，字体等相对资源才能在 WKWebView 的 blob 模块里读到。
 */
export const rewriteModModuleSource = (
    source: string,
    filePath: string,
    options: {
        hasFile: (path: string) => boolean;
        moduleUrl: (path: string) => string;
        assetUrl: (path: string) => string;
    },
): string => {
    let rewritten = source.replace(
        /new\s+URL\(\s*(['"])(\.[^'"]*)\1\s*,\s*import\.meta\.url\s*\)/g,
        (match, _quote: string, specifier: string) => {
            if (specifier.endsWith('/')) return match;
            const target = resolveModModulePath(specifier, filePath, options.hasFile);
            return target ? `new URL(${JSON.stringify(options.assetUrl(target))})` : match;
        },
    );
    const replaceRelative = (match: string, prefix: string, quote: string, specifier: string): string => {
        const target = resolveModModulePath(specifier, filePath, options.hasFile);
        return target ? `${prefix}${quote}${options.moduleUrl(target)}${quote}` : match;
    };
    rewritten = rewritten.replace(/(\bfrom\s*)(['"])(\.\.?\/[^'"]+)\2/g, replaceRelative);
    rewritten = rewritten.replace(/(\bimport\s*\(\s*)(['"])(\.\.?\/[^'"]+)\2/g, replaceRelative);
    rewritten = rewritten.replace(/(\bimport\s+)(['"])(\.\.?\/[^'"]+)\2/g, replaceRelative);
    return rewritten;
};

export const buildModRuntimeUrls = (mod: Pick<InstalledIosMod, 'files' | 'manifest'>): { clientUrl: string; revoke: () => void } => {
    const moduleUrls = new Map<string, string>();
    const assetUrls = new Map<string, string>();
    const building = new Set<string>();
    const hasFile = (path: string): boolean => Object.prototype.hasOwnProperty.call(mod.files, path);
    const assetUrl = (path: string): string => {
        const existing = assetUrls.get(path);
        if (existing) return existing;
        if (!hasFile(path)) throw new Error(`ios-mod-asset-missing:${path}`);
        const bytes = mod.files[path];
        const buffer = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength) as ArrayBuffer;
        const url = URL.createObjectURL(new Blob([buffer], { type: mimeOf(path) }));
        assetUrls.set(path, url);
        return url;
    };
    const moduleUrl = (path: string): string => {
        const existing = moduleUrls.get(path);
        if (existing) return existing;
        if (building.has(path)) throw new Error('ios-mod-circular-import');
        if (!hasFile(path)) throw new Error(`ios-mod-module-missing:${path}`);
        const bytes = mod.files[path];
        building.add(path);
        try {
            const source = new TextDecoder().decode(bytes);
            const rewritten = rewriteModModuleSource(source, path, { hasFile, moduleUrl, assetUrl });
            const url = URL.createObjectURL(new Blob([rewritten], { type: 'text/javascript' }));
            moduleUrls.set(path, url);
            return url;
        } finally {
            building.delete(path);
        }
    };
    try {
        return {
            clientUrl: moduleUrl(mod.manifest.client),
            revoke: () => {
                moduleUrls.forEach(url => URL.revokeObjectURL(url));
                assetUrls.forEach(url => URL.revokeObjectURL(url));
            },
        };
    } catch (error) {
        moduleUrls.forEach(url => URL.revokeObjectURL(url));
        assetUrls.forEach(url => URL.revokeObjectURL(url));
        throw error;
    }
};
