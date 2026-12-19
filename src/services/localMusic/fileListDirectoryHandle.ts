// src/services/localMusic/fileListDirectoryHandle.ts
// Apple 浏览器没有 showDirectoryPicker 时的目录导入适配：把 webkitdirectory 选出的 FileList
// 包成 File System Access API 同形的目录句柄，让现有的扫描、歌词、封面和播放链路照常使用。

export type VirtualDirectoryEntry = {
    relativePath: string;
    file: File;
};

class VirtualFileListFileHandle {
    readonly kind = 'file' as const;

    constructor(readonly name: string, private readonly source: File) {}

    getFile(): Promise<File> {
        return Promise.resolve(this.source);
    }
}

export class VirtualFileListDirectoryHandle {
    readonly kind = 'directory' as const;
    readonly __foliaFileListDirectory = true;

    constructor(readonly name: string, readonly entries: VirtualDirectoryEntry[]) {}

    async *values(): AsyncGenerator<VirtualFileListFileHandle | VirtualFileListDirectoryHandle> {
        await Promise.resolve();
        const directories = new Map<string, VirtualDirectoryEntry[]>();
        for (const entry of this.entries) {
            const slash = entry.relativePath.indexOf('/');
            if (slash < 0) {
                yield new VirtualFileListFileHandle(entry.relativePath, entry.file);
                continue;
            }
            const head = entry.relativePath.slice(0, slash);
            const rest = entry.relativePath.slice(slash + 1);
            const bucket = directories.get(head);
            if (bucket) bucket.push({ relativePath: rest, file: entry.file });
            else directories.set(head, [{ relativePath: rest, file: entry.file }]);
        }
        for (const [folderName, entries] of directories) {
            yield new VirtualFileListDirectoryHandle(folderName, entries);
        }
    }

    getFileHandle(name: string): Promise<VirtualFileListFileHandle> {
        const entry = this.entries.find(candidate => !candidate.relativePath.includes('/') && candidate.relativePath === name);
        if (!entry) return Promise.reject(new DOMException(`File not found: ${name}`, 'NotFoundError'));
        return Promise.resolve(new VirtualFileListFileHandle(entry.relativePath, entry.file));
    }

    getDirectoryHandle(name: string): Promise<VirtualFileListDirectoryHandle> {
        const prefix = `${name}/`;
        const entries = this.entries
            .filter(entry => entry.relativePath.startsWith(prefix))
            .map(entry => ({ relativePath: entry.relativePath.slice(prefix.length), file: entry.file }));
        if (entries.length === 0) return Promise.reject(new DOMException(`Directory not found: ${name}`, 'NotFoundError'));
        return Promise.resolve(new VirtualFileListDirectoryHandle(name, entries));
    }

    queryPermission(): Promise<PermissionState> {
        return Promise.resolve('granted');
    }

    requestPermission(): Promise<PermissionState> {
        return Promise.resolve('granted');
    }

    isSameEntry(other: FileSystemHandle): Promise<boolean> {
        return Promise.resolve(other instanceof VirtualFileListDirectoryHandle && other.name === this.name);
    }
}

export const isVirtualFileListDirectory = (value: unknown): value is VirtualFileListDirectoryHandle => (
    Boolean(value) && (value as { __foliaFileListDirectory?: unknown }).__foliaFileListDirectory === true
);

/** 从 IndexedDB 取回的类实例会退化成普通对象，这里按源文件列表重新建回可遍历的句柄。 */
export const restoreVirtualDirectoryHandle = (value: unknown): FileSystemDirectoryHandle | null => {
    if (!isVirtualFileListDirectory(value)) return null;
    const raw = value as unknown as { name?: unknown; entries?: unknown };
    if (typeof raw.name !== 'string' || !Array.isArray(raw.entries)) return null;
    const entries = raw.entries.filter((entry): entry is VirtualDirectoryEntry => (
        Boolean(entry)
        && typeof (entry as VirtualDirectoryEntry).relativePath === 'string'
        && (entry as VirtualDirectoryEntry).file instanceof File
    ));
    return new VirtualFileListDirectoryHandle(
        raw.name,
        entries,
    ) as unknown as FileSystemDirectoryHandle;
};

export const supportsDirectoryInput = (): boolean => (
    typeof document !== 'undefined' && 'webkitdirectory' in document.createElement('input')
);

/**
 * 调起浏览器自带的文件夹选择器。iOS / Safari 的 webkitdirectory 返回带 webkitRelativePath 的 FileList；
 * 返回 null 表示用户取消。调用方保证代码运行在用户手势里。
 */
export const pickVirtualDirectoryHandle = (): Promise<VirtualFileListDirectoryHandle | null> => new Promise((resolve) => {
    if (!supportsDirectoryInput()) {
        resolve(null);
        return;
    }
    const input = document.createElement('input');
    input.type = 'file';
    input.multiple = true;
    input.setAttribute('webkitdirectory', '');
    input.setAttribute('directory', '');
    input.style.position = 'fixed';
    input.style.left = '-9999px';
    input.style.top = '0';
    input.style.opacity = '0';
    document.body.appendChild(input);
    let settled = false;
    let focusTimer: number | undefined;
    const cleanup = () => {
        if (focusTimer !== undefined) window.clearTimeout(focusTimer);
        window.removeEventListener('focus', onFocus);
        input.remove();
    };
    const finish = (value: VirtualFileListDirectoryHandle | null) => {
        if (settled) return;
        settled = true;
        cleanup();
        resolve(value);
    };
    const onFocus = () => {
        if (focusTimer !== undefined) window.clearTimeout(focusTimer);
        focusTimer = window.setTimeout(() => {
            if (!input.files || input.files.length === 0) finish(null);
        }, 700);
    };
    input.addEventListener('change', () => {
        const files = Array.from(input.files ?? []);
        if (files.length === 0) {
            finish(null);
            return;
        }
        const paths = files.map((file) => {
            const relative = (file as File & { webkitRelativePath?: string }).webkitRelativePath;
            return (relative && relative.trim()) || file.name;
        });
        const hasFolder = paths.some(path => path.includes('/'));
        const name = hasFolder ? paths[0].split('/')[0] : 'Imported folder';
        const entries = files.map((file, index) => {
            const path = paths[index];
            return { relativePath: hasFolder ? path.slice(path.indexOf('/') + 1) : path, file };
        });
        finish(new VirtualFileListDirectoryHandle(name, entries));
    });
    input.addEventListener('cancel', () => finish(null));
    window.addEventListener('focus', onFocus, { once: true });
    input.click();
});
