import type { ModMarketEntry } from '../types';

// src/mods/ios/animationModsFilter.ts
// iOS 端只展示歌词动画类模组。规则照 Folia-Lite 的模组市场过滤：允许歌词动画 / 背景 / 壁纸标签，
// 排除带 Node 主进程入口的模组，以及挂着 visualizer 标签却不是动画的工具类模组。
// 仅 iOS 的模组目录视图调用，Android 与桌面的模组列表不受影响。

const ANIMATION_TAGS = new Set([
    'visualizer', 'visualizer-mode', 'lyrics-animation', 'lyric-animation',
    'background', 'backgrounds', 'wallpaper',
    '歌词动画', '背景', '壁纸', '动画',
]);

const TOOL_MOD_IDS = new Set([
    'k3panel',
    'bpm-style-director',
    'lyric-style-switcher',
    'antialias-ssaa-msaa',
    'random-pool-plus',
    'huajian',
    'lyric-ai-director-plus',
    'all-mode-director',
]);

export type AnimationModCandidate = Pick<ModMarketEntry, 'id' | 'category' | 'tags' | 'hasMain'>;

export const isIosAnimationMod = (mod: AnimationModCandidate): boolean => {
    if (mod.hasMain || TOOL_MOD_IDS.has(mod.id)) return false;
    const tags = mod.tags.map(tag => tag.trim().toLowerCase());
    const category = (mod.category ?? '').trim().toLowerCase();
    return tags.some(tag => ANIMATION_TAGS.has(tag)) || ANIMATION_TAGS.has(category);
};

export const filterIosAnimationMods = <T extends AnimationModCandidate>(mods: readonly T[]): T[] => (
    mods.filter(isIosAnimationMod)
);
