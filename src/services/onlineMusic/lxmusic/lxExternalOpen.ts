import { Capacitor, registerPlugin } from '@capacitor/core';
import { importLxSourceFromFile, type ImportResult } from './lxImportService';
import { lxSourceStore } from './lxSourceStore';

// src/services/onlineMusic/lxmusic/lxExternalOpen.ts
// 「用 Folia 打开 .js」：原生把文件文本暂存起来，网页启动/回前台后取走并走洛雪音源导入链路。

type ExternalSourceScript = { name?: string; text?: string } | null | undefined;
const FoliaNative = registerPlugin<{ takeExternalSourceScript: () => Promise<ExternalSourceScript> }>('FoliaNative');

export const consumePendingLxSourceScript = async (): Promise<ImportResult | null> => {
    if (!Capacitor.isNativePlatform()) return null;
    try {
        const pending = await FoliaNative.takeExternalSourceScript();
        if (!pending?.text) return null;
        await lxSourceStore.init();
        return await importLxSourceFromFile(new File([pending.text], pending.name || 'lx-source.js', { type: 'text/javascript' }));
    } catch (error) {
        return { ok: false, error: error instanceof Error ? error.message : String(error) };
    }
};
