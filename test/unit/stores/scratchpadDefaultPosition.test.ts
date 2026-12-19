import { describe, expect, it } from 'vitest';
import { SCRATCHPAD_HANDLE_POSITION_DEFAULT } from '@/stores/useScratchpadSettingsStore';

// 当前文件：速记簿悬浮标签的默认高度固定在靠近顶端的位置。

describe('scratchpad default handle position', () => {
    it('starts at 7 percent from the top', () => {
        expect(SCRATCHPAD_HANDLE_POSITION_DEFAULT).toBe(0.07);
    });
});
