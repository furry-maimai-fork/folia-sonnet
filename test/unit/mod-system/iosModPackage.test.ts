import { describe, expect, it } from 'vitest';
import { strToU8, zipSync } from 'fflate';
import { parseIosModPackage, resolveModModulePath, rewriteModModuleSource } from '@/mods/ios/modPackage';

// 当前文件：校验 iOS 纯前端模组包的解析、客户端限制和相对 import 改写。

const entry = {
    id: 'demo-animation',
    version: '1.2.3',
    download: { url: 'https://example.com/a.zip', sha256: 'abc', size: 1 },
};

const buildZip = (manifest: Record<string, unknown>, extra: Record<string, string> = {}) => {
    const files: Record<string, Uint8Array> = {
        'demo-animation/mod.json': strToU8(JSON.stringify(manifest)),
        'demo-animation/client.mjs': strToU8("import { helper } from './helper.mjs'; export default function activate(folium) { helper(folium); }"),
        'demo-animation/helper.mjs': strToU8('export const helper = () => {};'),
        ...Object.fromEntries(Object.entries(extra).map(([path, value]) => [`demo-animation/${path}`, strToU8(value)])),
    };
    return zipSync(files);
};

describe('iOS mod package', () => {
    it('parses a client-only package and strips its top folder', () => {
        const bytes = buildZip({ folium: 1, id: entry.id, name: 'Demo', version: entry.version, client: 'client.mjs' });
        const installed = parseIosModPackage(bytes, entry);
        expect(installed.id).toBe(entry.id);
        expect(installed.files['client.mjs']).toBeInstanceOf(Uint8Array);
        expect(installed.files['helper.mjs']).toBeInstanceOf(Uint8Array);
        expect(installed.enabled).toBe(true);
    });

    it('rejects a package with a Node main entry', () => {
        const bytes = buildZip({ id: entry.id, version: entry.version, client: 'client.mjs', main: 'main.cjs' });
        expect(() => parseIosModPackage(bytes, entry)).toThrow('ios-mod-client-only-required');
    });

    it('rewrites relative JS imports and asset URLs', () => {
        const hasFile = (path: string) => ['helper.mjs', 'assets/font.woff2'].includes(path);
        expect(resolveModModulePath('./helper.mjs', 'client.mjs', hasFile)).toBe('helper.mjs');
        expect(resolveModModulePath('./assets/font.woff2', 'client.mjs', hasFile)).toBe('assets/font.woff2');
        const source = [
            "import { helper } from './helper.mjs';",
            "const font = new URL('./assets/font.woff2', import.meta.url);",
            'void helper(font);',
        ].join('\n');
        const rewritten = rewriteModModuleSource(source, 'client.mjs', {
            hasFile,
            moduleUrl: path => `blob:module/${path}`,
            assetUrl: path => `blob:asset/${path}`,
        });
        expect(rewritten).toContain("from 'blob:module/helper.mjs'");
        expect(rewritten).toContain('new URL("blob:asset/assets/font.woff2")');
    });
});
