import { unzipSync } from 'fflate';
import { createNativeFetch } from '../nativeHttpFetch';

// src/services/fontMarket/iosFontArchive.ts
// iOS 没有 FoliaWallpaper 原生字体下载器；这里用 FoliaNative 的 URLSession 桥完成
// 详情页会话 → 取下载地址 → 下载 zip → 解出字体文件 → 交回 File 给网页注册字体。

const BASE = 'https://www.fonts.net.cn';
const USER_AGENT = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36';
const FONT_EXTENSIONS = ['ttf', 'otf', 'ttc', 'woff2', 'woff'];
const MAX_ARCHIVE_BYTES = 48 * 1024 * 1024;
const MAX_FONT_BYTES = 32 * 1024 * 1024;

type CachedFont = { fileName: string; mime: string; bytes: Uint8Array };
const cache = new Map<string, CachedFont>();

const mimeOf = (extension: string): string => (
    extension === 'otf' ? 'font/otf'
        : extension === 'ttc' ? 'font/collection'
            : extension === 'woff' ? 'font/woff'
                : extension === 'woff2' ? 'font/woff2'
                    : 'font/ttf'
);

const looksLikeFont = (bytes: Uint8Array): boolean => {
    if (bytes.length < 4) return false;
    const [a, b, c, d] = bytes;
    return (a === 0x00 && b === 0x01 && c === 0x00 && d === 0x00)
        || (a === 0x74 && b === 0x72 && c === 0x75 && d === 0x65)
        || (a === 0x4f && b === 0x54 && c === 0x54 && d === 0x4f)
        || (a === 0x74 && b === 0x74 && c === 0x63 && d === 0x66)
        || (a === 0x77 && b === 0x4f && c === 0x46 && (d === 0x46 || d === 0x32));
};

const pickFont = (zip: ReturnType<typeof unzipSync>): CachedFont | null => {
    const candidates: Array<{ fileName: string; extension: string; bytes: Uint8Array }> = [];
    for (const [path, bytes] of Object.entries(zip)) {
        if (path.endsWith('/')) continue;
        const fileName = path.split('/').pop() ?? '';
        const extension = fileName.includes('.') ? fileName.slice(fileName.lastIndexOf('.') + 1).toLowerCase() : '';
        if (!FONT_EXTENSIONS.includes(extension) || bytes.length === 0 || bytes.length > MAX_FONT_BYTES) continue;
        if (!looksLikeFont(bytes)) continue;
        candidates.push({ fileName, extension, bytes });
    }
    candidates.sort((left, right) => (
        FONT_EXTENSIONS.indexOf(left.extension) - FONT_EXTENSIONS.indexOf(right.extension)
        || left.fileName.length - right.fileName.length
    ));
    const picked = candidates[0];
    return picked ? { fileName: picked.fileName, mime: mimeOf(picked.extension), bytes: picked.bytes } : null;
};

/**
 * iOS / Web 的字体下载入口。成功时把字节保存在模块内，返回 `ios-font-market://` 路径供
 * readIosMarketFontFile 取回；真正的落盘由后续「用户上传字体」链路负责。
 */
export const downloadIosFontArchive = async (fontId: string): Promise<{
    downloaded: boolean;
    fileName: string;
    path: string;
    error: string | null;
}> => {
    const detailUrl = `${BASE}/font-${encodeURIComponent(fontId)}.html`;
    try {
        const sendText = createNativeFetch(30_000, 4 * 1024 * 1024);
        const detail = await sendText(detailUrl, {
            headers: { 'User-Agent': USER_AGENT, 'Accept-Language': 'zh-CN,zh;q=0.9' },
        });
        if (!detail.ok) return { downloaded: false, fileName: '', path: '', error: 'RequestFailed' };
        await detail.text();

        const sent = await sendText(`${BASE}/api/font-download/url`, {
            method: 'POST',
            headers: {
                'Content-Type': 'application/x-www-form-urlencoded; charset=UTF-8',
                'X-Requested-With': 'XMLHttpRequest',
                Referer: detailUrl,
                'User-Agent': USER_AGENT,
            },
            body: `fontId=${encodeURIComponent(fontId)}`,
        });
        if (!sent.ok) return { downloaded: false, fileName: '', path: '', error: 'RequestFailed' };
        const answer = JSON.parse(await sent.text()) as {
            success?: boolean; code?: string | null;
            url?: string; data?: { url?: string };
        };
        if (!answer.success) return { downloaded: false, fileName: '', path: '', error: answer.code ?? 'RequestFailed' };
        let archiveUrl = answer.url ?? answer.data?.url ?? '';
        if (archiveUrl.startsWith('//')) archiveUrl = `https:${archiveUrl}`;
        if (!archiveUrl) return { downloaded: false, fileName: '', path: '', error: 'RequestFailed' };

        const sendArchive = createNativeFetch(90_000, MAX_ARCHIVE_BYTES);
        const archive = await sendArchive(archiveUrl, {
            headers: { 'User-Agent': USER_AGENT, Referer: detailUrl },
        });
        if (!archive.ok) return { downloaded: false, fileName: '', path: '', error: 'ArchiveDownloadFailed' };
        const bytes = new Uint8Array(await archive.arrayBuffer());
        if (bytes.length === 0 || bytes.length > MAX_ARCHIVE_BYTES) {
            return { downloaded: false, fileName: '', path: '', error: 'ArchiveDownloadFailed' };
        }
        let zip: ReturnType<typeof unzipSync>;
        try {
            zip = unzipSync(bytes);
        } catch {
            return { downloaded: false, fileName: '', path: '', error: 'ArchiveDownloadFailed' };
        }
        const picked = pickFont(zip);
        if (!picked) return { downloaded: false, fileName: '', path: '', error: 'NoFontInArchive' };
        const path = `ios-font-market://${fontId}`;
        cache.set(path, picked);
        return { downloaded: true, fileName: picked.fileName, path, error: null };
    } catch (error) {
        console.warn('[IosFontMarket] failed to download font archive', error);
        return { downloaded: false, fileName: '', path: '', error: 'DownloadFailed' };
    }
};

export const readIosMarketFontFile = async (path: string, fileName?: string): Promise<{ file: File | null; error: string | null }> => {
    const picked = cache.get(path);
    if (!picked) return { file: null, error: '字体文件不存在' };
    const buffer = picked.bytes.buffer.slice(
        picked.bytes.byteOffset,
        picked.bytes.byteOffset + picked.bytes.byteLength,
    ) as ArrayBuffer;
    return {
        file: new File([buffer], fileName || picked.fileName, { type: picked.mime }),
        error: null,
    };
};
