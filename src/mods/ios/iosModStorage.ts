import type { InstalledIosMod } from './modPackage';

// src/mods/ios/iosModStorage.ts
// iOS 纯网页模组的持久化：IndexedDB 保存包文件、启用状态和模组自己的键值存储。

const DB_NAME = 'folia-ios-mods';
const DB_VERSION = 1;
const MODS_STORE = 'mods';
const KV_STORE = 'kv';

let dbPromise: Promise<IDBDatabase> | null = null;

const openDb = (): Promise<IDBDatabase> => {
    if (dbPromise) return dbPromise;
    dbPromise = new Promise<IDBDatabase>((resolve, reject) => {
        const request = indexedDB.open(DB_NAME, DB_VERSION);
        request.onupgradeneeded = () => {
            const db = request.result;
            if (!db.objectStoreNames.contains(MODS_STORE)) db.createObjectStore(MODS_STORE, { keyPath: 'id' });
            if (!db.objectStoreNames.contains(KV_STORE)) db.createObjectStore(KV_STORE, { keyPath: 'modId' });
        };
        request.onsuccess = () => resolve(request.result);
        request.onerror = () => reject(request.error ?? new Error('ios-mods-db-open-failed'));
        request.onblocked = () => reject(new Error('ios-mods-db-blocked'));
    });
    return dbPromise;
};

const requestResult = <T>(request: IDBRequest<T>): Promise<T> => new Promise((resolve, reject) => {
    request.onsuccess = () => resolve(request.result);
    request.onerror = () => reject(request.error ?? new Error('ios-mods-db-request-failed'));
});

const transactionDone = (transaction: IDBTransaction): Promise<void> => new Promise((resolve, reject) => {
    transaction.oncomplete = () => resolve();
    transaction.onerror = () => reject(transaction.error ?? new Error('ios-mods-db-transaction-failed'));
    transaction.onabort = () => reject(transaction.error ?? new Error('ios-mods-db-transaction-aborted'));
});

export const readInstalledIosMods = async (): Promise<InstalledIosMod[]> => {
    const db = await openDb();
    const transaction = db.transaction(MODS_STORE, 'readonly');
    const rows = await requestResult(transaction.objectStore(MODS_STORE).getAll() as IDBRequest<InstalledIosMod[]>);
    await transactionDone(transaction);
    return rows.sort((left, right) => left.id.localeCompare(right.id));
};

export const writeInstalledIosMod = async (record: InstalledIosMod): Promise<void> => {
    const db = await openDb();
    const transaction = db.transaction(MODS_STORE, 'readwrite');
    transaction.objectStore(MODS_STORE).put(record);
    await transactionDone(transaction);
};

export const removeInstalledIosMod = async (modId: string): Promise<void> => {
    const db = await openDb();
    const transaction = db.transaction(MODS_STORE, 'readwrite');
    transaction.objectStore(MODS_STORE).delete(modId);
    await transactionDone(transaction);
};

export const readIosModStorage = async (modId: string): Promise<Record<string, unknown>> => {
    const db = await openDb();
    const transaction = db.transaction(KV_STORE, 'readonly');
    const row = await requestResult(transaction.objectStore(KV_STORE).get(modId) as IDBRequest<{ modId: string; data?: Record<string, unknown> } | undefined>);
    await transactionDone(transaction);
    return row?.data ?? {};
};

export const writeIosModStorage = async (modId: string, data: Record<string, unknown>): Promise<void> => {
    const db = await openDb();
    const transaction = db.transaction(KV_STORE, 'readwrite');
    transaction.objectStore(KV_STORE).put({ modId, data });
    await transactionDone(transaction);
};

export const clearIosModStorage = async (modId: string): Promise<void> => {
    const db = await openDb();
    const transaction = db.transaction(KV_STORE, 'readwrite');
    transaction.objectStore(KV_STORE).delete(modId);
    await transactionDone(transaction);
};
