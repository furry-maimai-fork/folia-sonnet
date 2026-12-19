import { describe, expect, it } from 'vitest';
import { omni } from '@/services/onlineMusic/omni';
import { getOnlineMusicProvider, listOnlineMusicProviders } from '@/services/onlineMusic/providerRegistry';
import { qishuiProvider } from '@/services/onlineMusic/qishuiProvider';

// test/unit/onlineMusic/qishuiLoginEntry.test.ts
// Qishui account login was removed from this fork: the provider is no longer registered, so it cannot appear
// in the login platform list or account switcher. Its public transport remains available to the lx square only.

describe('Qishui login removal', () => {
    it('is not registered as an account provider and exposes no login capability', () => {
        expect(getOnlineMusicProvider('qishui')).toBeUndefined();
        expect(listOnlineMusicProviders().map(provider => provider.id)).not.toContain('qishui');
        expect(qishuiProvider.capabilities.auth).toBe(false);
        expect(qishuiProvider.capabilities.userLibrary).toBe(false);
        expect(qishuiProvider.capabilities.likes).toBe(false);
        expect(qishuiProvider.auth).toBeUndefined();
    });

    it('cannot start a Qishui QR login through omni', async () => {
        await expect(omni.startLogin('qishui')).rejects.toMatchObject({ code: 'unsupported' });
    });
});
