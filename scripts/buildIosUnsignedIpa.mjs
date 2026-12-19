import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, readFileSync, rmSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

// scripts/buildIosUnsignedIpa.mjs
// 在装有 Xcode 的 macOS 上把 ios/App 编成未签名 .ipa；签名与安装交给 Xcode、Sideloadly 或 AltStore。

const root = join(dirname(fileURLToPath(import.meta.url)), '..');

if (process.platform !== 'darwin') {
    console.error(`[ios] 构建 .ipa 需要 macOS + Xcode 26.0+，当前系统是 ${process.platform}`);
    process.exit(1);
}

const packageJson = JSON.parse(readFileSync(join(root, 'package.json'), 'utf8'));
const versionMatch = /^(\d+)\.(\d+)\.(\d+)(?:\.(\d+))?/.exec(String(packageJson.version));
const buildNumber = versionMatch
    ? Number(versionMatch[2]) * 1000000
        + Math.min(Number(versionMatch[3]), 99) * 10000
        + Math.min(Number(versionMatch[4] ?? 0), 99)
    : 1;
const outputDir = join(root, 'build', 'ios');
const derivedData = join(outputDir, 'DerivedData');
const payloadDir = join(outputDir, 'Payload');
const outputFile = join(outputDir, `Folia-${packageJson.version}-unsigned.ipa`);

mkdirSync(outputDir, { recursive: true });
rmSync(payloadDir, { recursive: true, force: true });
rmSync(outputFile, { force: true });

execFileSync('xcodebuild', [
    '-project', join(root, 'ios', 'App', 'App.xcodeproj'),
    '-scheme', 'App',
    '-configuration', 'Release',
    '-sdk', 'iphoneos',
    '-destination', 'generic/platform=iOS',
    '-derivedDataPath', derivedData,
    `MARKETING_VERSION=${packageJson.version}`,
    `CURRENT_PROJECT_VERSION=${buildNumber}`,
    'CODE_SIGNING_ALLOWED=NO',
    'CODE_SIGNING_REQUIRED=NO',
    'build',
], { cwd: root, stdio: 'inherit' });

const builtApp = join(derivedData, 'Build', 'Products', 'Release-iphoneos', 'App.app');
if (!existsSync(builtApp)) {
    console.error(`[ios] xcodebuild 结束但没有找到 ${builtApp}`);
    process.exit(1);
}

mkdirSync(payloadDir, { recursive: true });
// 用 ditto 复制 .app 并打包，保留 framework 符号链接与扩展属性。
execFileSync('ditto', [builtApp, join(payloadDir, 'App.app')], { stdio: 'inherit' });
execFileSync('ditto', ['-c', '-k', '--sequesterRsrc', '--keepParent', 'Payload', outputFile], {
    cwd: outputDir,
    stdio: 'inherit',
});

console.log(`[ios] 未签名 IPA: ${outputFile}`);
console.log('[ios] 安装前还需要用 Apple 开发者证书签名；免费 Apple ID 的签名会过期，需要重签。');
