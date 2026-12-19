import { beforeEach, describe, expect, it, vi } from 'vitest';

const capacitorState = vi.hoisted(() => ({
    native: false,
    platform: 'web',
}));

vi.mock('@capacitor/core', () => ({
    Capacitor: {
        isNativePlatform: () => capacitorState.native,
        getPlatform: () => capacitorState.platform,
    },
}));

import {
    hasNativeHttp,
    installNativeAndroidBridge,
    nativeHttpRequest,
} from '@/services/nativeAndroidBridge';
import { isCapacitorIOS } from '@/platform/runtime';

// 当前文件：验证 iOS 壳装上同一套内置登录桥，并让原生 HTTP 请求返回可读的响应。

const makeWindow = () => {
    const posted: unknown[] = [];
    const listeners = new Map<string, Set<(event: { data?: unknown; source?: unknown }) => void>>();
    return {
        posted,
        window: {
            location: { href: 'capacitor://localhost/' },
            Capacitor: { Plugins: {} as Record<string, unknown> },
            fetch: vi.fn(),
            setTimeout,
            clearTimeout,
            addEventListener(type: string, listener: (event: { data?: unknown; source?: unknown }) => void) {
                const set = listeners.get(type) ?? new Set();
                set.add(listener);
                listeners.set(type, set);
            },
            removeEventListener(type: string, listener: (event: { data?: unknown; source?: unknown }) => void) {
                listeners.get(type)?.delete(listener);
            },
            postMessage(message: unknown) {
                posted.push(message);
            },
        },
    };
};

describe('native Capacitor bridge on iOS', () => {
    beforeEach(() => {
        capacitorState.native = true;
        capacitorState.platform = 'ios';
        vi.resetModules();
    });

    it('installs on iOS and forwards native HTTP responses', async () => {
        const harness = makeWindow();
        const cookiesSet = vi.fn().mockResolvedValue({ ok: true });
        const cookiesGetAll = vi.fn().mockResolvedValue({
            cookies: [{ name: 'MUSIC_U', value: 'test' }],
        });
        const plugin = {
            cookiesSet,
            cookiesGetAll,
            httpRequest: vi.fn().mockResolvedValue({
                status: 200,
                headers: [
                    { name: 'Content-Type', value: 'application/json' },
                    { name: 'Set-Cookie', value: 'MUSIC_U=test; Path=/' },
                ],
                bodyText: '{"ok":true}',
                byteLength: 11,
            }),
        };
        harness.window.Capacitor.Plugins.FoliaNative = plugin;
        vi.stubGlobal('window', harness.window);

        await installNativeAndroidBridge();

        expect(isCapacitorIOS()).toBe(true);
        expect(hasNativeHttp()).toBe(false);
        expect(harness.posted).toContainEqual(expect.objectContaining({
            type: 'FOLIA_BRIDGE_READY',
            extId: 'folia-native-android',
        }));

        const response = await nativeHttpRequest('https://music.163.com/api/test', {
            method: 'POST',
            headers: { 'Content-Type': 'application/json' },
            bodyText: '{"probe":1}',
        });
        expect(response.status).toBe(200);
        expect(await response.json()).toEqual({ ok: true });
        expect(response.headers.get('x-folia-set-cookie')).toContain('MUSIC_U=test');
        expect(plugin.httpRequest).toHaveBeenCalledWith(expect.objectContaining({
            url: 'https://music.163.com/api/test',
            method: 'POST',
            bodyText: '{"probe":1}',
        }));

        const chrome = (globalThis as unknown as {
            chrome: {
                cookies: {
                    set: (details: Record<string, unknown>) => Promise<unknown>;
                    getAll: (details: Record<string, unknown>) => Promise<unknown[]>;
                };
            };
        }).chrome;
        await chrome.cookies.set({ url: 'https://music.163.com/', name: 'MUSIC_U', value: 'test' });
        expect(cookiesSet).toHaveBeenCalledWith({
            url: 'https://music.163.com/',
            name: 'MUSIC_U',
            value: 'test',
        });
        await expect(chrome.cookies.getAll({ url: 'https://music.163.com/' })).resolves.toEqual([
            { name: 'MUSIC_U', value: 'test' },
        ]);

        vi.stubEnv('VITE_BODIAN_API_BASE', 'extension');
        const { getBodianTransportAvailability } = await import('@/services/onlineMusic/bodian/bodianTransport');
        expect(getBodianTransportAvailability()).toEqual({ configured: false, reason: 'runtime-unavailable' });
        vi.unstubAllEnvs();
    });
});
