// SPDX-License-Identifier: GPL-3.0-or-later

/**
 * 内核错误串的拆分规则。和 WgParams / ConfigRecords 同一个理由（这一层的界线是"不 import
 * 系统 API"，与后缀无关）：
 * vpn/VCoreManager.ets 要 import libnative.so，用例进不去；而这段字符串处理恰恰决定了
 * 弹窗里写几行（AGENTS.md 第 4 节：每个 Crashed 事件对应一个弹窗；message 里一段都没有时
 * Home 页用 err_kernel_start_failed 兜底，不弹空白框）。所以判定留在这里，副作用留在 VCoreManager。
 */

/**
 * 内核的错误串按 '>' 分段（形如 `infra/conf/v5cfg: unable to load json > EOF`）。
 * 返回值一定是 string[]：Home 页拿到的是 message.join('\n')，把原始串直接传过去，
 * 那段代码连 join 都调不出来。空段一律丢掉——一段空串就是一行空白。
 */
export function splitKernelFault(message: string | undefined): string[] {
    const segments: string[] = [];
    if (message === undefined) {
        return segments;
    }
    for (const raw of message.split('>')) {
        const segment = raw.trim();
        if (segment.length > 0) {
            segments.push(segment);
        }
    }
    return segments;
}
