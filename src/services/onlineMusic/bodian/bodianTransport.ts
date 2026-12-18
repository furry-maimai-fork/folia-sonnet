import { OnlineProviderError } from '../../../types/onlineMusic';
import type { BodianOperation, BodianParams, BodianResult } from 'bodian-music-api';
import { isFoliaExtensionBridgeConfigured, requestFoliaExtension } from '../../foliaExtensionBridge';
import { isCapacitorIOS } from '../../../platform/runtime';

// src/services/onlineMusic/bodian/bodianTransport.ts

export type { BodianOperation, BodianParams } from 'bodian-music-api';
export type BodianBridgeResult = BodianResult;

// What a request fails with where this page has no bridge at all, and where the bridge itself failed.
// bodianFailure.ts tells both apart by them.
export const BODIAN_NEEDS_BRIDGE = 'Bodian requires the desktop app';
export const BODIAN_BRIDGE_FAILED = 'Bodian desktop request failed';
export const BODIAN_LOCAL_BRIDGE_FAILED = 'Bodian local bridge request failed';

// 波点没有自己的后端服务器可以配：桌面端是 Electron 主进程里内置的那份 bodian-music-api，
// Android 是内置在 App 里的 src/nativeBridge/api/bodian.js（API 基址写成哨兵值 `extension`）。
// 两种情况下请求都不出本机 —— 这就是「本地登录」。
const getBodianApiBase = (): string => {
    const viteValue = typeof import.meta !== 'undefined' && import.meta.env?.MODE !== 'test'
        ? String((import.meta as ImportMeta & { env?: Record<string, string> }).env?.VITE_BODIAN_API_BASE || '')
        : '';
    const processValue = typeof process !== 'undefined'
        ? String(process.env?.VITE_BODIAN_API_BASE || '')
        : '';
    return (viteValue || processValue).trim().replace(/\/+$/, '');
};

const hasElectronBodian = (): boolean => (
    typeof window !== 'undefined' && typeof window.electron?.bodianRequest === 'function'
);

const useLocalBridge = (): boolean => isFoliaExtensionBridgeConfigured(getBodianApiBase());

export const getBodianTransportAvailability = () => {
    // 波点的音频直链是 Kuwo CDN，必须靠安卓 LocalAudioServer 回环代理带 CORS 才能播放。
    // iOS 前台版没有这座代理，隐藏平台入口，按 Web 上游的不可用状态回退。
    if (isCapacitorIOS()) return { configured: false, reason: 'runtime-unavailable' } as const;
    if (hasElectronBodian()) return { configured: true } as const;
    if (useLocalBridge()) return { configured: true } as const;
    return { configured: false, reason: 'runtime-unavailable' } as const;
};

export async function requestBodian<T = unknown>(operation: BodianOperation, params: BodianParams = {}): Promise<T> {
    // Omni consumers request 150/1000-row batches; Bodian serves at most 100 and returns its own cursor.
    const boundedParams = Number.isSafeInteger(params.limit) && Number(params.limit) > 100
        ? { ...params, limit: 100 } : params;

    if (hasElectronBodian()) {
        let result: BodianBridgeResult;
        try { result = await window.electron!.bodianRequest(operation, boundedParams); }
        // IPC 被拒是本地桌面进程的故障，不是网络故障。
        catch (error) { throw new OnlineProviderError('network', BODIAN_BRIDGE_FAILED, 'bodian', error); }
        // The package's code and sentence go on as they are: bodianFailure.ts says what they mean.
        if (!result.ok) throw new OnlineProviderError(result.error.code, result.error.message, 'bodian');
        return result.data as T;
    }

    if (useLocalBridge()) {
        let result: BodianBridgeResult | null = null;
        try {
            result = await requestFoliaExtension<BodianBridgeResult>({
                provider: 'bodian',
                operation,
                method: 'POST',
                params: boundedParams as Record<string, string | number | boolean | undefined>,
            });
        } catch (error) {
            throw new OnlineProviderError('network', BODIAN_LOCAL_BRIDGE_FAILED, 'bodian', error);
        }
        // 桥那侧理论上只会回 BodianResult，但 operation 拼错 / 路由没实现时回的是
        // `__foliaBridgeError` 那类形状，这里统一兜住，别让它流到 UI 里变成 undefined。
        if (!result || typeof result !== 'object' || typeof result.ok !== 'boolean') {
            throw new OnlineProviderError('invalid-response', 'Bodian local bridge returned an unexpected payload', 'bodian');
        }
        if (!result.ok) {
            throw new OnlineProviderError(result.error.code, result.error.message, 'bodian');
        }
        return result.data as T;
    }

    throw new OnlineProviderError('unavailable', BODIAN_NEEDS_BRIDGE, 'bodian');
}
