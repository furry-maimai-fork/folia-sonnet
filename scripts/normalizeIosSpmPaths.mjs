import { readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

// scripts/normalizeIosSpmPaths.mjs
// Windows 上 cap sync 写出的本地 Swift 包路径是反斜杠，macOS 的 SwiftPM 不认；同步后统一成正斜杠。

const here = dirname(fileURLToPath(import.meta.url));
const manifest = join(here, '..', 'ios', 'App', 'CapApp-SPM', 'Package.swift');
const source = readFileSync(manifest, 'utf8');
const normalized = source.replace(/path: "([^"]+)"/g, (_, relativePath) => (
    `path: "${String(relativePath).replace(/\\/g, '/')}"`
));

if (normalized !== source) writeFileSync(manifest, normalized);
console.log('[ios] Package.swift 本地包路径已统一为 /');
