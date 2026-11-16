// SPDX-License-Identifier: GPL-3.0-or-later

/**
 * 运行时与界面共用件的用例。这一层的模块都带系统 import（libnative / @kit.ArkTS / 资源），
 * 所以这些用例跑在测试进程里——但要写的东西本身不需要建 context、不需要沙箱文件：
 * 内核错误串的拆段就是"错了就只在真机上以最难看的形式暴露"的一段纯处理
 * （AGENTS.md 第 4 节：每个 Crashed 事件对应一个弹窗，发出空 message 就是一个空白对话框）。
 */

import { describe, expect, it, TestType } from '@ohos/hypium';
import { splitKernelFault } from '../../../main/ets/vpn/KernelFault';

export default function runtimeSupportTest() {
    describe('kernelFaultTest', () => {
        it('splits_a_kernel_fault_into_one_line_per_segment', TestType.FUNCTION, (): void => {
            // 对端是 Home 页的 message.join('\n')：这里给的一定要是 string[]，
            // 直接把 e.message 传过去，那段代码连 join 都调不出来。
            expect(JSON.stringify(splitKernelFault('infra/conf/v5cfg: unable to load json > EOF')))
                .assertEqual('["infra/conf/v5cfg: unable to load json","EOF"]');
            expect(JSON.stringify(splitKernelFault('  一条没有分隔符的错误 ')))
                .assertEqual('["一条没有分隔符的错误"]');
            // 空段一律丢掉：一段空串在弹窗里就是一行空白。
            expect(JSON.stringify(splitKernelFault('a > >  > b')))
                .assertEqual('["a","b"]');
            expect(JSON.stringify(splitKernelFault('')))
                .assertEqual('[]');
            // 内核事件没带 message 时也不能崩，更不能发出 undefined。
            expect(splitKernelFault(undefined).length)
                .assertEqual(0);
        });
    });
}
