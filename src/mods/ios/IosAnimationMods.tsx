import React, { useCallback, useEffect, useMemo, useState } from 'react';
import { RefreshCw, Sparkles } from 'lucide-react';
import { useTranslation } from 'react-i18next';
import { Button } from '../../components/ui/Button';
import { createAndroidMarketBridge } from '../android/androidMarket';
import type { ModMarketCatalog } from '../types';
import { filterIosAnimationMods } from './animationModsFilter';

// src/mods/ios/IosAnimationMods.tsx
// iOS 模组窗口的只读目录：iOS 没有 Node / 文件系统模组宿主，不复用桌面和 Android 的完整工作台。
// 市场数据复用 Android 原生市场桥的只读部分（catalogue / readme 都走 createNativeFetch），
// 列表只保留歌词动画类模组，安装与启用仍由桌面端或 Android 端负责。

const market = createAndroidMarketBridge();

type IosAnimationModsProps = {
    fill?: boolean;
};

export const IOS_ANIMATION_MODS_ATTR = 'data-ios-animation-mods';

export const IosAnimationMods: React.FC<IosAnimationModsProps> = ({ fill = false }) => {
    const { t } = useTranslation();
    const [catalog, setCatalog] = useState<ModMarketCatalog | null>(null);
    const [loading, setLoading] = useState(false);
    const [error, setError] = useState<string | null>(null);

    const load = useCallback(async (force: boolean) => {
        setLoading(true);
        try {
            const answer = await market.getMarketCatalog({ force });
            if (answer.ok) {
                setCatalog(answer.catalog);
                setError(answer.stale ? answer.error ?? 'market-stale' : null);
            } else {
                setError(answer.error);
            }
        } finally {
            setLoading(false);
        }
    }, []);

    useEffect(() => {
        void load(false);
    }, [load]);

    const mods = useMemo(() => filterIosAnimationMods(catalog?.mods ?? []), [catalog]);

    return (
        <div {...{ [IOS_ANIMATION_MODS_ATTR]: '' }} className={fill ? 'flex h-full min-h-0 flex-col' : 'flex flex-col'}>
            <div className="flex shrink-0 items-start justify-between gap-3 border-b border-[var(--st-line)] px-4 py-3">
                <div className="min-w-0">
                    <div className="text-sm font-semibold text-[var(--st-t1)]">{t('mods.windowTitle')}</div>
                    <p className="mt-0.5 text-[11.5px] leading-4 text-[color:var(--st-t3)]">{t('mods.iosAnimationOnly')}</p>
                </div>
                <Button
                    variant="fill"
                    size="sm"
                    icon={RefreshCw}
                    disabled={loading}
                    onClick={() => { void load(true); }}
                >
                    {t('mods.view.refreshMarket')}
                </Button>
            </div>

            <div className="st-scroll min-h-0 flex-1 overflow-y-auto p-3">
                {error ? (
                    <div className="mb-2 rounded-lg border border-[var(--st-line)] bg-[var(--st-fill)] px-3 py-2 text-[11.5px] leading-4 text-[color:var(--st-t3)]">
                        {t(catalog ? 'mods.view.marketStale' : 'mods.view.marketUnavailable')}
                    </div>
                ) : null}
                {loading && !catalog ? (
                    <div className="px-1 py-8 text-center text-xs text-[color:var(--st-t3)]">{t('mods.view.marketLoading')}</div>
                ) : null}
                {catalog && mods.length === 0 ? (
                    <div className="px-1 py-8 text-center text-xs text-[color:var(--st-t3)]">{t('mods.view.noResults')}</div>
                ) : null}

                <div className="grid grid-cols-1 gap-2.5 sm:grid-cols-2 xl:grid-cols-3">
                    {mods.map((mod) => (
                        <article
                            key={mod.id}
                            data-ios-animation-mod={mod.id}
                            className="flex min-w-0 flex-col overflow-hidden rounded-xl border border-[var(--st-line)] bg-[var(--st-card)]"
                        >
                            {mod.preview?.url ? (
                                <div className="aspect-video w-full shrink-0 overflow-hidden bg-[var(--st-fill)]">
                                    <img src={mod.preview.url} alt="" loading="lazy" draggable={false} className="h-full w-full object-cover" />
                                </div>
                            ) : (
                                <div className="flex aspect-video w-full shrink-0 items-center justify-center bg-[var(--st-fill)] text-[color:var(--st-t3)]">
                                    <Sparkles size={22} className="opacity-50" />
                                </div>
                            )}
                            <div className="flex min-w-0 flex-1 flex-col gap-1.5 p-3">
                                <div className="flex items-start justify-between gap-2">
                                    <h3 className="min-w-0 truncate text-[13px] font-semibold text-[var(--st-t1)]">{mod.name}</h3>
                                    <span className="shrink-0 text-[10px] text-[color:var(--st-t3)]">v{mod.version}</span>
                                </div>
                                {mod.author || mod.owners[0]?.login ? (
                                    <p className="truncate text-[11px] text-[color:var(--st-t3)]">{mod.author ?? mod.owners[0]?.login}</p>
                                ) : null}
                                {mod.description ? (
                                    <p className="line-clamp-3 text-xs leading-5 text-[color:var(--st-t2)]">{mod.description}</p>
                                ) : null}
                                <div className="mt-auto flex flex-wrap gap-1 pt-1.5">
                                    {mod.category ? (
                                        <span className="rounded-md bg-[var(--st-fill)] px-1.5 py-0.5 text-[10px] text-[color:var(--st-t3)]">{mod.category}</span>
                                    ) : null}
                                    {mod.tags.slice(0, 3).map((tag) => (
                                        <span key={tag} className="rounded-md bg-[var(--st-fill)] px-1.5 py-0.5 text-[10px] text-[color:var(--st-t3)]">
                                            #{tag}
                                        </span>
                                    ))}
                                </div>
                            </div>
                        </article>
                    ))}
                </div>
            </div>
        </div>
    );
};

export default IosAnimationMods;
