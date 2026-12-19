'use strict';

// Folia's Android mod host: runs the `main` entries of installed mods on the official Node
// runtime (libnode 24) and exposes them to the app over a loopback HTTP port. Only standard
// Node APIs are used; a mod cannot require("electron") here because this is not Electron.

const fs = require('node:fs');
const http = require('node:http');
const os = require('node:os');
const path = require('node:path');
const { pathToFileURL } = require('node:url');
const { extractAsar } = require('./asarExtract.cjs');

const MODS = path.join(__dirname, 'modSystem');
const {
    validateManifest,
    resolveLoadPlan,
} = require(path.join(MODS, 'manifest.cjs'));
const { createModApi, createModDataStore } = require(path.join(MODS, 'modApi.cjs'));
const {
    resolveModStorageDirs,
    measureDirectoryBytes,
    clearDirectoryContents,
} = require(path.join(MODS, 'modFiles.cjs'));
const { createModGuard } = require(path.join(MODS, 'guard.cjs'));
const { computeModDigest, shortDigest } = require(path.join(MODS, 'modDigest.cjs'));
const { verifyModSignature } = require(path.join(MODS, 'modSignature.cjs'));
const { createModSecrets } = require(path.join(MODS, 'modSecrets.cjs'));
const { createNetFetch } = require(path.join(MODS, 'netFetch.cjs'));
const { createZipInstall } = require(path.join(MODS, 'zipInstall.cjs'));
const shared = require(path.join(MODS, 'foliumShared.json'));

const FOLIUM_VERSION = shared.version;
const MANIFEST_NAME = 'mod.json';
const PORT_FILE = path.join(process.env.FOLIA_DATA_DIR || '', 'node-port');
const LOG_FILE = path.join(process.env.FOLIA_DATA_DIR || '', 'node.log');
const MAX_EVENTS = 500;
const MAX_BODY = 4 * 1024 * 1024;

/*
 * userData layout (identical to the desktop main process, so a mod finds its files where it
 * expects them):
 *   mods/<dir>/                    installed mods
 *   mods-data/<id>/mod-data.json   api.storage key/value file
 *   mods-data/<id>/files/          api.storage.paths.data
 *   mods-cache/<id>/               api.storage.paths.cache
 *   mod-system.json                enabled flags
 */
const userDataDir = process.env.FOLIA_DATA_DIR || path.join(os.homedir(), 'folia-userdata');
const modsRoot = process.env.FOLIA_MODS_DIR || path.join(userDataDir, 'mods');
const settingsPath = path.join(userDataDir, 'mod-system.json');

fs.mkdirSync(modsRoot, { recursive: true });
fs.mkdirSync(userDataDir, { recursive: true });

// --------------------------------------------------------------------- events / logging

const safeJson = (value) => {
    try {
        return JSON.stringify(value);
    } catch {
        return String(value);
    }
};

const serializeError = (error) => (
    error && typeof error === 'object' && typeof error.message === 'string'
        ? error.message
        : String(error)
);

let sequence = 0;
const events = [];
const eventWaiters = new Set();

const pushEvent = (payload) => {
    sequence += 1;
    events.push({ seq: sequence, json: safeJson(payload) });
    if (events.length > MAX_EVENTS) events.splice(0, events.length - MAX_EVENTS);
    for (const wake of [...eventWaiters]) wake();
};

const emitLog = (level, message, details) => {
    let detailText = '';
    if (details !== undefined) detailText = ` ${safeJson(details)}`;
    const line = `${new Date().toISOString()} ${level} ${message}${detailText}`;
    try {
        fs.mkdirSync(userDataDir, { recursive: true });
        fs.appendFileSync(LOG_FILE, `${line}\n`);
    } catch {
        // Logging must never take the host down.
    }
    pushEvent({ type: 'log', level, message: String(message), details: details ?? null, at: Date.now() });
};

// --------------------------------------------------------------------- settings

const readSettings = () => {
    try {
        const text = fs.readFileSync(settingsPath, 'utf8');
        const parsed = JSON.parse(text.charCodeAt(0) === 0xfeff ? text.slice(1) : text);
        if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) return parsed;
    } catch {
        // First run or a damaged file: start empty.
    }
    return { mods: {} };
};

const settings = readSettings();
if (!settings.mods || typeof settings.mods !== 'object') settings.mods = {};
if (typeof settings.systemEnabled !== 'boolean') settings.systemEnabled = true;

const writeSettings = () => {
    try {
        const temp = `${settingsPath}.tmp`;
        fs.writeFileSync(temp, JSON.stringify(settings, null, 2), 'utf8');
        fs.renameSync(temp, settingsPath);
    } catch (error) {
        emitLog('warn', `could not write mod settings: ${serializeError(error)}`);
    }
};

// Mods shipped inside the APK are on by default until the user toggles them.
const BUILTIN_MOD_IDS = new Set(['mod-market', 'vinyl-disc', 'visualizer-jump', 'listening-archive', 'lizi-stages']);
const FORCED_BUILTIN_IDS = new Set(['lizi-stages']);

const isEnabled = (modId) => {
    if (settings.systemEnabled !== true) return false;
    if (FORCED_BUILTIN_IDS.has(modId)) return true;
    const record = settings.mods[modId];
    if (record) return record.enabled === true;
    return BUILTIN_MOD_IDS.has(modId);
};

const writeEnabled = (modId, enabled, digest) => {
    settings.mods[modId] = { enabled: enabled === true, digest: digest ?? null };
    writeSettings();
};

/** The folders api.paths exposes to main entries, under the app's user data directory. */
const getUserFolder = (name) => {
    const folder = path.join(userDataDir, 'files', name);
    fs.mkdirSync(folder, { recursive: true });
    return folder;
};

let runtimeSnapshot = null;

// --------------------------------------------------------------------- secrets / guard / net

/*
 * Android has no OS keyring for safeStorage, so secrets stay in memory for this run (the
 * behaviour of modSecrets without encryption) instead of being written to disk in plain text.
 */
const secrets = createModSecrets({
    userDataDir,
    safeStorage: {
        isEncryptionAvailable: () => false,
        encryptString: () => { throw new Error('safeStorage-unavailable'); },
        decryptString: () => { throw new Error('safeStorage-unavailable'); },
    },
    platform: 'android',
    warn: (message) => emitLog('warn', message),
    log: (message) => emitLog('info', message),
    onChange: (modId, key) => pushEvent({ type: 'secret-changed', modId, key }),
});

const guard = createModGuard((report) => {
    emitLog('warn', `[${report.modId}] ${report.where} took ${Math.round(report.ms)}ms`);
});

const runtimes = new Map();
let discoveredCache = { entries: new Map(), broken: [] };

const netFetch = createNetFetch({
    requireLoadedMod: (modId) => {
        const runtime = runtimes.get(modId);
        if (!runtime) throw new Error('mod-not-loaded');
        return runtime;
    },
    serializeError,
});

// --------------------------------------------------------------------- discovery

const resolveModDirectory = (dirPath) => {
    if (fs.existsSync(path.join(dirPath, MANIFEST_NAME))) return dirPath;
    let names;
    try {
        names = fs.readdirSync(dirPath, { withFileTypes: true });
    } catch {
        return null;
    }
    const candidates = names
        .filter((entry) => entry.isDirectory() && !entry.name.startsWith('.'))
        .map((entry) => path.join(dirPath, entry.name))
        .filter((candidate) => fs.existsSync(path.join(candidate, MANIFEST_NAME)));
    return candidates.length === 1 ? candidates[0] : null;
};

const discoverMods = () => {
    const entries = new Map();
    const broken = [];
    let dirents;
    try {
        dirents = fs.readdirSync(modsRoot, { withFileTypes: true });
    } catch {
        return { entries, broken };
    }
    dirents.sort((left, right) => left.name.localeCompare(right.name));
    for (const dirent of dirents) {
        if (!dirent.isDirectory() || dirent.name.startsWith('.')) continue;
        const dirPath = resolveModDirectory(path.join(modsRoot, dirent.name));
        if (dirPath === null) {
            broken.push({ id: dirent.name, dirPath: path.join(modsRoot, dirent.name), error: 'manifest-missing' });
            continue;
        }
        let raw;
        try {
            const text = fs.readFileSync(path.join(dirPath, MANIFEST_NAME), 'utf8');
            raw = JSON.parse(text.charCodeAt(0) === 0xfeff ? text.slice(1) : text);
        } catch {
            broken.push({ id: dirent.name, dirPath, error: 'manifest-unreadable' });
            continue;
        }
        const validated = validateManifest(raw);
        if (!validated.ok) {
            broken.push({ id: dirent.name, dirPath, error: validated.errors.join('; ') });
            continue;
        }
        const manifest = validated.value;
        if (entries.has(manifest.id)) {
            broken.push({ id: manifest.id, dirPath, error: 'duplicate-mod-id' });
            continue;
        }
        entries.set(manifest.id, { id: manifest.id, dirPath, manifest });
    }
    return { entries, broken };
};

// --------------------------------------------------------------------- ESM / asar dependencies

const purgeCache = (dir) => {
    const prefix = path.resolve(dir) + path.sep;
    for (const key of Object.keys(require.cache)) {
        if (key.startsWith(prefix)) delete require.cache[key];
    }
};

const removeTree = (dir) => {
    try {
        fs.rmSync(dir, { recursive: true, force: true });
    } catch (error) {
        emitLog('warn', `could not remove ${dir}`, String(error));
    }
};

/*
 * Electron reads deps.<hash>.asar through its patched fs. Android's Node has no such patch, so
 * the archive is unpacked once and the CJS entries are pointed at the extracted directory.
 */
const prepareDependencies = (dir) => {
    let names;
    try {
        names = fs.readdirSync(dir).filter((name) => /^deps\..+\.asar$/.test(name));
    } catch {
        return;
    }
    if (names.length === 0) return;
    const asarName = names[0];
    const depsDir = path.join(dir, 'deps');
    const marker = path.join(depsDir, '.folia-asar');
    try {
        if (fs.existsSync(marker) && fs.readFileSync(marker, 'utf8') === asarName) {
            rewriteAsarReferences(dir, asarName);
            return;
        }
        removeTree(depsDir);
        emitLog('info', `unpacking ${asarName}`);
        const result = extractAsar(path.join(dir, asarName), depsDir);
        fs.writeFileSync(marker, asarName);
        emitLog('info', `unpacked ${asarName}`, result);
    } catch (error) {
        emitLog('error', `could not unpack ${asarName}`, String(error));
        throw error;
    }
    rewriteAsarReferences(dir, asarName);
};

const rewriteAsarReferences = (dir, asarName) => {
    for (const name of fs.readdirSync(dir)) {
        if (!name.endsWith('.cjs')) continue;
        const file = path.join(dir, name);
        try {
            const text = fs.readFileSync(file, 'utf8');
            if (!text.includes(asarName)) continue;
            fs.writeFileSync(file, text.split(asarName).join('deps'));
            emitLog('info', `rewrote ${name} for ${asarName}`);
        } catch (error) {
            emitLog('warn', `could not rewrite ${name}`, String(error));
        }
    }
};

// --------------------------------------------------------------------- mod runtime

const hostInfo = {
    folium: { major: FOLIUM_VERSION.major, minor: FOLIUM_VERSION.minor },
    folia: null,
    platform: 'android',
};

const buildModRuntime = ({ id, dirPath, manifest }) => {
    const dirs = resolveModStorageDirs(userDataDir, id);
    const disposers = [];
    const rpcHandlers = new Map();
    let unloaded = false;

    const context = {
        modId: id,
        manifest,
        dataStore: createModDataStore(dirs.dataDir),
        dataDir: dirs.dataDir,
        filesDir: dirs.filesDir,
        cacheDir: dirs.cacheDir,
        hostInfo,
        getUserFolder,
        emitLog: (level, message, details) => emitLog(level, `[${id}] ${message}`, details),
        getPlaybackSnapshot: () => runtimeSnapshot,
        registerDisposer: (disposer) => {
            if (unloaded || typeof disposer !== 'function') return;
            disposers.push(disposer);
        },
        registerRpc: (name, handler) => {
            if (rpcHandlers.has(name)) throw new Error(`duplicate rpc handler "${name}"`);
            rpcHandlers.set(name, handler);
        },
        sendToClient: (name, json) => {
            if (!unloaded) pushEvent({ type: 'rpc-message', modId: id, name, json });
        },
        secrets: {
            get: (key) => secrets.get(id, key),
            has: (key) => secrets.has(id, key),
            set: (key, value) => secrets.set(id, key, value),
            subscribe: (listener) => {
                if (typeof listener !== 'function') {
                    throw new TypeError('secrets.subscribe requires a listener function');
                }
                if (unloaded) return () => undefined;
                return secrets.subscribe(id, (key) => guard.call(id, 'secrets.subscribe listener', () => listener(key)));
            },
        },
        // Android has no offscreen frame pipeline, so video export is honestly refused.
        requestExport: () => Promise.reject(new Error('render-export-unavailable:android')),
    };

    const api = createModApi(context);
    const runDisposer = (disposer) => guard.call(id, 'deactivate handler', disposer);

    const keepDisposer = (returned) => {
        if (typeof returned !== 'function') return;
        if (unloaded) {
            runDisposer(returned);
            return;
        }
        disposers.push(returned);
    };

    const load = (onActivationRejected) => {
        if (!manifest.main) return;
        const entryPath = path.join(dirPath, manifest.main);
        purgeCache(dirPath);
        let factory;
        if (entryPath.endsWith('.mjs')) {
            // Dynamic ESM entries are activated from a resumed promise; the loader awaits it.
            const pending = import(pathToFileURL(entryPath).href).then((module) => module.default);
            pending.then((resolved) => {
                if (typeof resolved !== 'function') {
                    throw new Error(`mod main must export a function, got ${typeof resolved}`);
                }
                const activation = guard.call(id, 'activate', () => resolved(api), true);
                if (activation && typeof activation.then === 'function') {
                    activation.then(keepDisposer, onActivationRejected);
                } else {
                    keepDisposer(activation);
                }
            }, onActivationRejected);
            return pending;
        }
        factory = require(entryPath);
        if (typeof factory !== 'function') {
            throw new Error(`mod main must export a function, got ${typeof factory}`);
        }
        const activation = guard.call(id, 'activate', () => factory(api), true);
        if (activation && typeof activation.then === 'function') {
            activation.then(keepDisposer, onActivationRejected);
            return;
        }
        keepDisposer(activation);
    };

    const unload = () => {
        unloaded = true;
        while (disposers.length > 0) runDisposer(disposers.pop());
        rpcHandlers.clear();
    };

    return {
        manifest,
        dirPath,
        load,
        unload,
        rpcHandler: (name) => rpcHandlers.get(name),
    };
};

// --------------------------------------------------------------------- list

const publicState = (item, status, error, digest) => {
    const manifest = item.manifest ?? null;
    return {
        id: item.id,
        name: manifest ? manifest.name : item.id,
        version: manifest ? manifest.version : '0.0.0',
        author: manifest ? manifest.author ?? '' : '',
        description: manifest ? manifest.description ?? '' : '',
        permissions: manifest && Array.isArray(manifest.permissions) ? manifest.permissions : [],
        status,
        error: error ?? null,
        enabled: isEnabled(item.id),
        trustStale: false,
        signature: manifest
            ? verifyModSignature(item.dirPath, manifest)
            : { status: 'unsigned', keyId: '', keyLabel: '', reason: null },
        devSource: false,
        experimental: manifest && Array.isArray(manifest.experimental) ? manifest.experimental : [],
        embedOrigins: manifest && Array.isArray(manifest.embedOrigins) ? manifest.embedOrigins : [],
        folia: manifest ? manifest.folia ?? null : null,
        hasMain: Boolean(manifest && manifest.main),
        // Same-origin path read by ModRouteProcessor from the mod's private directory.
        clientUrl: status === 'loaded' && manifest && manifest.client
            ? `/mods/${encodeURIComponent(manifest.id)}/${digest ? shortDigest(digest) : 'unknown'}/${manifest.client}`
            : null,
        loadOrder: 0,
        warnings: [],
    };
};

const buildList = () => {
    discoveredCache = discoverMods();
    const mods = [];
    discoveredCache.entries.forEach((item) => {
        if (!isEnabled(item.id)) {
            mods.push(publicState(item, 'disabled', null, null));
            return;
        }
        const digest = computeModDigest(item.dirPath);
        const runtime = runtimes.get(item.id);
        if (!runtime) {
            mods.push(publicState(item, 'error', 'mod-not-loaded', digest));
            return;
        }
        mods.push(publicState(item, 'loaded', null, digest));
    });
    discoveredCache.broken.forEach((item) => {
        mods.push(publicState({ id: item.id, dirPath: item.dirPath, manifest: null }, 'error', item.error, null));
    });
    return {
        mods,
        ffmpeg: ffmpegStatus(),
        directories: [modsRoot],
        startSkipped: false,
    };
};

// --------------------------------------------------------------------- ffmpeg

// ffmpeg is packaged as ffmpeg-kit inside the APK; the app reports which build it carries.
const ffmpegStatus = () => ({
    available: process.env.FOLIA_FFMPEG_AVAILABLE === '1',
    path: process.env.FOLIA_FFMPEG_PATH ?? null,
    version: process.env.FOLIA_FFMPEG_VERSION ?? null,
    candidates: [],
});

// --------------------------------------------------------------------- load

const loadAll = () => {
    for (const runtime of runtimes.values()) runtime.unload();
    runtimes.clear();
    discoveredCache = discoverMods();
    const { entries } = discoveredCache;

    const enabledManifests = new Map();
    entries.forEach((item, id) => {
        if (isEnabled(id)) enabledManifests.set(id, item.manifest);
    });
    const plan = resolveLoadPlan(enabledManifests, {
        source: 'android',
        isEnabled: (id) => isEnabled(id),
    });

    const pending = [];
    plan.order.forEach((id) => {
        const item = entries.get(id);
        if (!item) return;
        try {
            const runtime = buildModRuntime(item);
            runtimes.set(id, runtime);
            const loaded = runtime.load((error) => {
                emitLog('error', `[${id}] async activation failed: ${serializeError(error)}`);
            });
            if (loaded && typeof loaded.then === 'function') pending.push(loaded);
            emitLog('info', `loaded ${id}@${item.manifest.version}`);
        } catch (error) {
            runtimes.delete(id);
            emitLog('error', `failed to load ${id}: ${serializeError(error)}`);
        }
    });
    plan.failures.forEach((messages, id) => {
        emitLog('warn', `[${id}] not loaded: ${messages.join('; ')}`);
    });

    zipInstall.pruneStagingDirectory();
    return buildList();
};

// --------------------------------------------------------------------- installer

const zipInstall = createZipInstall({
    app: { getPath: () => userDataDir },
    isModSystemEnabled: () => true,
    loadAll: () => loadAll().mods,
    emitLog: (modId, level, message) => emitLog(level, message === undefined ? String(level ?? '') : `[${modId}] ${message}`),
    serializeError,
});

// --------------------------------------------------------------------- operations

const requireRuntime = (modId) => {
    const runtime = runtimes.get(modId);
    if (runtime) return { runtime };
    return {
        error: { ok: false, error: discoveredCache.entries.has(modId) ? 'mod-not-loaded' : 'mod-not-found' },
    };
};

const operations = {
    list: () => buildList(),

    'set-system-enabled': ({ enabled }) => {
        settings.systemEnabled = enabled === true;
        writeSettings();
        const list = loadAll();
        pushEvent({ type: 'state-changed', list });
        return { ok: true, list };
    },

    reload: () => {
        const list = loadAll();
        pushEvent({ type: 'state-changed', list });
        return { ok: true, list };
    },

    'set-enabled': ({ id, enabled }) => {
        const item = discoveredCache.entries.get(id);
        if (!item) return { ok: false, error: `mod-not-found:${id}` };
        writeEnabled(id, enabled === true, computeModDigest(item.dirPath));
        const list = loadAll();
        pushEvent({ type: 'state-changed', list });
        return { ok: true, list };
    },

    'install-zip': async ({ zipPath }) => {
        const result = await zipInstall.installModFromZip(zipPath);
        if (result && result.ok) {
            const item = discoverMods().entries.get(result.id);
            if (item) writeEnabled(result.id, true, computeModDigest(item.dirPath));
            const list = loadAll();
            pushEvent({ type: 'state-changed', list });
            return { ok: true, id: result.id, mods: list };
        }
        return result;
    },

    rpc: async ({ modId, name, args }) => {
        const { runtime, error } = requireRuntime(modId);
        if (error) return error;
        const handler = runtime.rpcHandler(name);
        if (typeof handler !== 'function') return { ok: false, error: `rpc-not-found:${name}` };
        try {
            const result = await guard.call(modId, `rpc ${name}`, () => handler(...(Array.isArray(args) ? args : [])), true);
            return { ok: true, result: result === undefined ? null : safeJson(result) };
        } catch (caught) {
            return { ok: false, error: serializeError(caught) };
        }
    },

    storage: async ({ modId, op, key, value }) => {
        const { error } = requireRuntime(modId);
        if (error) return error;
        const dirs = resolveModStorageDirs(userDataDir, modId);
        const store = createModDataStore(dirs.dataDir);
        try {
            switch (op) {
                case 'get': return { ok: true, result: (await store.get(key)) ?? null };
                case 'set': await store.set(key, value); return { ok: true, result: null };
                case 'has': return { ok: true, result: await store.has(key) };
                case 'delete': await store.delete(key); return { ok: true, result: null };
                case 'keys': return { ok: true, result: await store.keys() };
                default: return { ok: false, error: `storage-unknown-operation:${op}` };
            }
        } catch (caught) {
            return { ok: false, error: serializeError(caught) };
        }
    },

    secrets: async ({ modId, op, key, value }) => {
        try {
            switch (op) {
                case 'get': return { ok: true, result: await secrets.get(modId, key) };
                case 'has': return { ok: true, result: await secrets.has(modId, key) };
                case 'set': await secrets.set(modId, key, value ?? null); return { ok: true, result: null };
                case 'declare': secrets.declare(modId, Array.isArray(value) ? value : []); return { ok: true, result: null };
                default: return { ok: false, error: `secrets-unknown-operation:${op}` };
            }
        } catch (caught) {
            return { ok: false, error: serializeError(caught) };
        }
    },

    'net-fetch': ({ modId, url, init }) => netFetch.invokeModNetFetch(modId, url, init),

    'device-metrics': () => ({ metrics: null }),

    'storage-usage': async ({ modId }) => {
        const dirs = resolveModStorageDirs(userDataDir, modId);
        const data = await measureDirectoryBytes(dirs.filesDir);
        const cache = await measureDirectoryBytes(dirs.cacheDir);
        return { ok: true, result: { data, cache, total: data + cache } };
    },

    'clear-cache': async ({ modId }) => {
        await clearDirectoryContents(resolveModStorageDirs(userDataDir, modId).cacheDir);
        return { ok: true, result: null };
    },

    'call-stats': ({ modId }) => ({ ok: true, result: guard.getStats(modId) }),

    'ffmpeg-status': () => ({ ok: true, result: ffmpegStatus() }),

    'open-directory': () => ({ ok: false, error: 'open-directory-unsupported' }),
    'pick-file': () => ({ ok: false, error: 'pick-file-unsupported' }),
    'restore-file': ({ filePath }) => ({ ok: true, result: filePath ?? null }),
    'release-file': () => ({ ok: true, result: null }),

    'push-runtime-snapshot': ({ snapshot }) => {
        runtimeSnapshot = snapshot ?? null;
        return { ok: true, result: null };
    },

    'start-settled': () => ({ ok: true, result: null }),
    'export-cancel': () => ({ ok: false, error: 'export-unavailable:android' }),
};

const handleRequest = async (message) => {
    const requestId = message && message.id;
    const op = message && message.op;
    const args = message && typeof message.args === 'object' && message.args !== null ? message.args : {};
    const operation = typeof op === 'string' ? operations[op] : undefined;
    if (typeof operation !== 'function') return { id: requestId, ok: false, error: `host-unknown-operation:${op}` };
    try {
        const value = await operation(args);
        const payload = value && typeof value === 'object' && Object.hasOwn(value, 'ok')
            ? value
            : { ok: true, result: value === undefined ? null : value };
        // `id` comes last: an install result carries its own `id` (the mod id).
        return { ...payload, id: requestId };
    } catch (error) {
        return { id: requestId, ok: false, error: serializeError(error) };
    }
};

// --------------------------------------------------------------------- loopback transport

const readBody = (req) => new Promise((resolve, reject) => {
    let size = 0;
    const chunks = [];
    req.on('data', (chunk) => {
        size += chunk.length;
        if (size > MAX_BODY) {
            reject(new Error('request body is too large'));
            req.destroy();
            return;
        }
        chunks.push(chunk);
    });
    req.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
    req.on('error', reject);
});

const writeJson = (res, status, value) => {
    res.writeHead(status, { 'content-type': 'application/json; charset=utf-8' });
    res.end(safeJson(value));
};

const serveEvents = (res, url) => {
    const since = Number(url.searchParams.get('since') || 0);
    const waitMs = Math.min(15000, Math.max(0, Number(url.searchParams.get('wait') || 0)));
    const reply = () => writeJson(res, 200, {
        events: events.filter((event) => event.seq > since),
        next: sequence,
    });
    if (waitMs === 0 || events.some((event) => event.seq > since)) {
        reply();
        return;
    }
    let timer = null;
    let closed = false;
    const wake = () => {
        if (closed) return;
        closed = true;
        eventWaiters.delete(wake);
        if (timer) clearTimeout(timer);
        reply();
    };
    eventWaiters.add(wake);
    timer = setTimeout(wake, waitMs);
    res.on('close', () => {
        closed = true;
        eventWaiters.delete(wake);
        if (timer) clearTimeout(timer);
    });
};

const createServer = () => http.createServer((req, res) => {
    const url = new URL(req.url || '/', 'http://127.0.0.1');
    if (req.method === 'GET' && url.pathname === '/health') {
        writeJson(res, 200, { ok: true, version: process.version });
        return;
    }
    if (req.method === 'GET' && url.pathname === '/events') {
        serveEvents(res, url);
        return;
    }
    if (req.method === 'POST' && (url.pathname === '/host' || url.pathname === '/reload')) {
        readBody(req).then(async (text) => {
            let message;
            try {
                message = url.pathname === '/reload' ? { op: 'reload', args: {} } : JSON.parse(text);
            } catch (error) {
                writeJson(res, 400, { ok: false, error: `bad request: ${serializeError(error)}` });
                return;
            }
            writeJson(res, 200, await handleRequest(message));
        }).catch((error) => writeJson(res, 500, { ok: false, error: serializeError(error) }));
        return;
    }
    writeJson(res, 404, { ok: false, error: 'not-found' });
});

process.on('uncaughtException', (error) => {
    emitLog('error', 'uncaught exception', error instanceof Error ? error.stack || error.message : String(error));
});
process.on('unhandledRejection', (error) => {
    emitLog('error', 'unhandled rejection', error instanceof Error ? error.stack || error.message : String(error));
});

const start = async () => {
    fs.mkdirSync(modsRoot, { recursive: true });
    try {
        fs.unlinkSync(PORT_FILE);
    } catch {
        // No stale port file.
    }
    const server = createServer();
    await new Promise((resolve, reject) => {
        server.once('error', reject);
        server.listen(0, '127.0.0.1', resolve);
    });
    const address = server.address();
    const port = address && typeof address === 'object' ? address.port : 0;
    // Loading can take a while (large mods, asar extraction); the port file is written only
    // after the first load pass so a caller that sees it knows the host is usable.
    loadAll();
    fs.writeFileSync(PORT_FILE, String(port));
    appendListening(port);
};

const appendListening = (port) => {
    emitLog('info', `android mod host listening on 127.0.0.1:${port} (node ${process.version})`);
};

module.exports = { start, operations };
