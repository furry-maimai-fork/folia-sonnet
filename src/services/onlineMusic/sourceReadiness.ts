// src/services/onlineMusic/sourceReadiness.ts
// This fork keeps its music platforms built in and registered at startup instead of loading them as mods.
// They are therefore settled immediately; this keeps the upstream home UI's readiness contract intact.
export const builtinSourcesSettled = (): Promise<void> => Promise.resolve();
export const sourcesSettledNow = (): boolean => true;
export const subscribeSourcesSettled = (_listener: () => void): (() => void) => () => {};
export const setBuiltinSourcesSettled = (_promise: Promise<unknown>): void => {};
export const addSourcesSettledWait = (_promise: Promise<unknown>): void => {};
export const sourceRegistered = (_providerId: string, _ms?: number): Promise<void> => Promise.resolve();
export const isSourceEnabled = (providerId: string): boolean => {
    void providerId;
    return true;
};
export const sourceSwitchedOff = (_providerId: string): boolean => false;
export const isSourceMatchingOnly = (_providerId: string): boolean => false;
