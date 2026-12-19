import { createHash } from 'node:crypto';
import { copyFile, mkdir, readFile, rename, rm, stat, writeFile } from 'node:fs/promises';
import { existsSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { AUTOMIX_MODELS, MODEL_MIRRORS, isVerifiedModel } from './automixModelManifest.mjs';

// scripts/fetchIosModels.mjs
// 把 iOS 原生推理要的两份 ONNX 权重放进 ios/App/App/automix-models/（xcodeproj 里是一个
// folder reference，会原样进 App.app/automix-models/，见 docs/ios.md 的说明）。
//
// 为什么单独放一个目录，而不是 ios/App/App/public/models：
//   `cap sync ios` 的 copyWebDir 会先 remove(public) 再整份复制 dist —— 放在 public 里的
//   权重每同步一次就没了。automix-models/ 不在 Capacitor 的管辖范围里，同步不会碰它。
//
// 不重复下载：android/app/src/main/assets/models/ 里已经有同名文件时，先校验再直接复制；
// 两边都缺才走镜像下载（清单与 Android 共用 automixModelManifest.mjs）。
//
// 用法：
//   node scripts/fetchIosModels.mjs              # 准备好两份权重（npm run cap:sync:ios 会自动跑）
//   node scripts/fetchIosModels.mjs --check-only # 只校验存在 / 字节数 / SHA-256，缺失就非零退出
//
// 产物被 .gitignore 忽略，不进仓库。

const HERE = dirname(fileURLToPath(import.meta.url));
const ROOT = join(HERE, '..');
const TARGET = join(ROOT, 'ios', 'App', 'App', 'automix-models');
const ANDROID = join(ROOT, 'android', 'app', 'src', 'main', 'assets', 'models');
const checkOnly = process.argv.includes('--check-only');

/** 首字节的等待上限；传输本身另有预算。 */
const RESPOND_TIMEOUT_MS = 30_000;
const TRANSFER_TIMEOUT_MS = 20 * 60_000;
const ATTEMPTS = 3;

const sha256 = (buffer) => createHash('sha256').update(buffer).digest('hex');
const reason = (error) => error?.cause?.message || error?.message || String(error);

/** 读文件并校验大小 + SHA-256；不存在或不对返回 null。 */
const readVerified = async (path, model) => {
    if (!existsSync(path)) return null;
    const info = await stat(path);
    if (info.size !== model.bytes) return null;
    const buffer = await readFile(path);
    return isVerifiedModel(buffer, model) ? buffer : null;
};

const fetchOnce = async (url, model) => {
    const controller = new AbortController();
    let deadline = setTimeout(() => controller.abort(new Error('no response')), RESPOND_TIMEOUT_MS);
    try {
        const response = await fetch(url, { redirect: 'follow', signal: controller.signal });
        clearTimeout(deadline);
        deadline = setTimeout(() => controller.abort(new Error('transfer stalled')), TRANSFER_TIMEOUT_MS);
        if (!response.ok) throw new Error(`${response.status} ${response.statusText}`);
        const buffer = Buffer.from(await response.arrayBuffer());
        if (!isVerifiedModel(buffer, model)) {
            throw new Error(`${buffer.length} bytes, sha256 ${sha256(buffer).slice(0, 12)}`
                + ` (wanted ${model.bytes}, ${model.sha256.slice(0, 12)})`);
        }
        return buffer;
    } finally {
        clearTimeout(deadline);
    }
};

const download = async (url, model) => {
    let last;
    for (let attempt = 1; attempt <= ATTEMPTS; attempt += 1) {
        try {
            return await fetchOnce(url, model);
        } catch (error) {
            last = error;
            if (attempt < ATTEMPTS) await new Promise(resolve => setTimeout(resolve, 2000 * attempt));
        }
    }
    throw last;
};

/** 先写 .part 再改名：中途被打断不会留下一个「大小刚好对」的残件。 */
const writeVerified = async (target, buffer) => {
    const part = `${target}.part`;
    await writeFile(part, buffer);
    await rename(part, target);
};

const main = async () => {
    if (!checkOnly) await mkdir(TARGET, { recursive: true });
    const failures = [];
    let totalBytes = 0;

    for (const model of AUTOMIX_MODELS) {
        const target = join(TARGET, model.file);

        if (await readVerified(target, model)) {
            console.log(`[ios-models] ${model.file} present and verified (${model.bytes} bytes, sha256 ${model.sha256.slice(0, 12)}…)`);
            totalBytes += model.bytes;
            continue;
        }

        if (checkOnly) {
            // 分清楚「不在」「字节数不对」「SHA 不对」，CI 日志里才看得出是没 fetch 还是拿错了。
            if (!existsSync(target)) {
                failures.push(`${model.file}: missing at ios/App/App/automix-models/${model.file}`);
            } else {
                const info = await stat(target);
                const actual = info.size === model.bytes ? sha256(await readFile(target)) : null;
                failures.push(`${model.file}: ${info.size} bytes (wanted ${model.bytes})`
                    + `${actual ? `, sha256 ${actual.slice(0, 12)}…` : ''}`);
            }
            continue;
        }

        if (existsSync(target)) {
            const info = await stat(target);
            console.warn(`[ios-models] ${model.file} 存在但校验不通过（${info.size} bytes），重新准备`);
        }

        // 复用 Android 那份：大小 / sha256 都对得上才复制，免得把半份文件带进 IPA。
        const androidSource = join(ANDROID, model.file);
        const androidBuffer = await readVerified(androidSource, model);
        if (androidBuffer) {
            await writeVerified(target, androidBuffer);
            console.log(`[ios-models] ${model.file} copied from android assets, verified (${model.bytes} bytes)`);
            totalBytes += model.bytes;
            continue;
        }

        console.log(`[ios-models] fetching ${model.file} (${(model.bytes / 1e6).toFixed(0)}MB)`);
        const mirrorFailures = [];
        let written = false;
        for (const template of MODEL_MIRRORS) {
            const url = template.replace('{file}', model.file);
            try {
                const buffer = await download(url, model);
                await writeVerified(target, buffer);
                console.log(`[ios-models] ${model.file} verified and written, from ${new URL(url).host}`);
                totalBytes += model.bytes;
                written = true;
                break;
            } catch (error) {
                mirrorFailures.push(`${new URL(url).host}: ${reason(error)}`);
            }
        }
        for (const failure of mirrorFailures) console.warn(`[ios-models]   skipped ${failure}`);
        if (!written) {
            await rm(`${target}.part`, { force: true });
            failures.push(`${model.file}: could not get a good copy`);
        }
    }

    if (failures.length) {
        for (const failure of failures) console.error(`[ios-models] ${failure}`);
        if (checkOnly) {
            console.error('[ios-models] 模型未就绪：先运行 `node scripts/fetchIosModels.mjs`（或 `npm run cap:sync:ios`），再构建 iOS。');
        }
        process.exit(1);
    }
    console.log(`[ios-models] ${AUTOMIX_MODELS.length} models ready in ios/App/App/automix-models (${(totalBytes / 1e6).toFixed(1)} MB)`);
};

await main();
