import { describe, expect, it } from 'vitest';
import type { AnimationModCandidate } from '@/mods/ios/animationModsFilter';
import { filterIosAnimationMods, isIosAnimationMod } from '@/mods/ios/animationModsFilter';

// 当前文件：校验 iOS 模组目录只保留 Folia-Lite 同款白名单里的动画类模组。

const mod = (overrides: Partial<AnimationModCandidate> = {}): AnimationModCandidate => ({
    id: 'demo',
    category: 'visualizer',
    tags: [],
    hasMain: false,
    ...overrides,
});

describe('iOS animation-only mods filter', () => {
    it('keeps lyric animation, background and wallpaper mods', () => {
        expect(isIosAnimationMod(mod())).toBe(true);
        expect(isIosAnimationMod(mod({ id: 'tagged', category: 'lyrics', tags: ['Lyrics-Animation'] }))).toBe(true);
        expect(isIosAnimationMod(mod({ id: 'bg', category: 'background', tags: [] }))).toBe(true);
        expect(isIosAnimationMod(mod({ id: 'wallpaper', category: 'other', tags: ['wallpaper'] }))).toBe(true);
        expect(isIosAnimationMod(mod({ id: 'cn', category: '其他', tags: ['歌词动画'] }))).toBe(true);
    });

    it('rejects tools that carry visualizer tags', () => {
        expect(isIosAnimationMod(mod({ id: 'k3panel' }))).toBe(false);
        expect(isIosAnimationMod(mod({ id: 'lyric-ai-director-plus', category: 'ai', tags: ['network', 'visualizer'] }))).toBe(false);
    });

    it('rejects main-process mods and non-animation categories', () => {
        expect(isIosAnimationMod(mod({ id: 'source', category: 'source', tags: ['visualizer'], hasMain: true }))).toBe(false);
        expect(isIosAnimationMod(mod({ id: 'interface', category: 'interface', tags: [] }))).toBe(false);
        expect(isIosAnimationMod(mod({ id: 'audio', category: 'audio', tags: ['equalizer'] }))).toBe(false);
    });

    it('filters a catalog while preserving order', () => {
        const entries = [
            mod({ id: 'first' }),
            mod({ id: 'other', category: 'interface' }),
            mod({ id: 'second', category: 'background' }),
        ];
        expect(filterIosAnimationMods(entries).map(entry => entry.id)).toEqual(['first', 'second']);
    });
});
