import type { ProviderAccountSummary } from '../../../types/onlineMusic';

// src/library/core/account/onlineProviderAccountView.ts
// 在线 provider 的账户视图（纯规则）：首页与账户切换器共用。P3.3 从 components/app/home 挪进 core，
// 任何 suite 的首页都按它决定显示列表、登录入口还是「无账户」面板。

/** `accountless`: a provider with no account at all (a Folium mod source), so no library to show either. */
export type OnlineProviderAccountView = 'resolving' | 'guest' | 'authenticated' | 'accountless';

const isAccountless = (provider: ProviderAccountSummary | undefined) => provider?.requiresAccount === false;

// Keeps an unresolved account distinct from a confirmed anonymous session during startup hydration.
// An accountless provider never gets an account entry, so its status stays 'unknown' for good; it is
// settled first, before that would read as an account still resolving.
export const resolveOnlineProviderAccountView = ({
    provider,
    hasUser,
    platformAvailable,
}: {
    provider?: ProviderAccountSummary;
    hasUser: boolean;
    platformAvailable: boolean;
}): OnlineProviderAccountView => {
    if (isAccountless(provider)) {
        // 洛雪没有登录账户，但有公开曲库（搜索由各平台公开接口、本地保存的歌单/榜单/专辑墙）。
        // 网格首页必须让它进入带列表的分支，不能当作只有搜索的模组音源。
        return provider?.providerId === 'lxmusic' ? 'authenticated' : 'accountless';
    }
    if (hasUser) return 'authenticated';
    if (platformAvailable && (provider?.hydration === 'loading' || provider?.status === 'unknown')) return 'resolving';
    return 'guest';
};

/** Whether picking the provider switches to it now (signed in, or nothing to sign in to) rather than signing in first. */
export const canSwitchToProviderDirectly = (provider: ProviderAccountSummary): boolean => (
    provider.status === 'authenticated' || isAccountless(provider)
);
