// SPDX-License-Identifier: GPL-3.0-or-later

/**
 * 运行时与界面共用件的用例。这一层的模块都带系统 import（libnative / @kit.ArkTS / 资源），
 * 所以这些用例跑在测试进程里——但要写的东西本身不需要建 context、不需要沙箱文件：
 * 三段都是"错了就只在真机上以最难看的形式暴露"的纯处理：
 *   1. 内核错误串按 '>' 拆段（AGENTS.md 第 4 节：每个 Crashed 事件对应一个弹窗，
 *      发出空 message 就是一个空白对话框）；
 *   2. 端口/整数输入的谓词 Home 与 Settings 两处共用；
 *   3. 速率与时间的格式化（订阅页的"上次更新于"要能排序、不随区域设置变）。
 * 注意 import pages/PageCommon.ets 会在测试进程里构造那两个全局对象，
 * 它们各自订阅一个 commonEvent——订阅失败只记日志，不影响这里取值。
 */

import { describe, expect, it, TestType } from '@ohos/hypium';
import { splitKernelFault } from '../../../main/ets/vpn/KernelFault';
import { KernelEventType, Utils } from '../../../main/ets/utils/Common';
import { formatEpochMs, kernelStatusColor, kernelStatusLabel, prettyPrintBytes } from '../../../main/ets/pages/PageCommon';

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

    describe('inputPredicateTest', () => {
        it('accepts_only_unsigned_decimal_text', TestType.FUNCTION, (): void => {
            // Home 校验端口、Settings 校验 mtu/keepalive，两处用的是同一个谓词。
            expect(Utils.isUnsignedDecimal('8080')).assertTrue();
            expect(Utils.isUnsignedDecimal('0')).assertTrue();
            expect(Utils.isUnsignedDecimal('')).assertFalse();
            expect(Utils.isUnsignedDecimal('80a')).assertFalse();
            expect(Utils.isUnsignedDecimal('-1')).assertFalse();
            expect(Utils.isUnsignedDecimal(' 80')).assertFalse();
            expect(Utils.isUnsignedDecimal('8.0')).assertFalse();
        });
    });

    describe('pageFormatTest', () => {
        it('prints_byte_rates_with_the_right_unit', TestType.FUNCTION, (): void => {
            // 首页速率行直接拼这个串。
            expect(prettyPrintBytes(0)).assertEqual('0 B');
            expect(prettyPrintBytes(999)).assertEqual('999.00 B');
            expect(prettyPrintBytes(1024)).assertEqual('1.00 KB');
            expect(prettyPrintBytes(1536)).assertEqual('1.50 KB');
            expect(prettyPrintBytes(1024 * 1024)).assertEqual('1.00 MB');
            expect(prettyPrintBytes(3 * 1024 * 1024 * 1024)).assertEqual('3.00 GB');
        });

        it('formats_a_timestamp_that_sorts_and_ignores_the_locale', TestType.FUNCTION, (): void => {
            // 分组管理页的"上次更新于"用它；同一处按 0 判断"从未更新"。
            // 不用 toLocaleString：形状随语言变，用户没法据此排先后。
            expect(formatEpochMs(0)).assertEqual('');
            expect(formatEpochMs(-1)).assertEqual('');
            // 取本地时间的分量：不依赖设备所在时区，跨零点的补零也不能错。
            const at = new Date(2021, 2, 4, 5, 6, 7);
            expect(formatEpochMs(at.getTime())).assertEqual('2021-03-04 05:06');
            const later = new Date(2021, 10, 12, 23, 59, 0);
            expect(formatEpochMs(later.getTime())).assertEqual('2021-11-12 23:59');
        });

        it('maps_every_kernel_state_to_its_own_label_and_color', TestType.FUNCTION, (): void => {
            // 这两个 switch 没有 default：新增一个状态而忘了补分支，界面就是一块空白。
            const states: KernelEventType[] = [
                KernelEventType.Starting,
                KernelEventType.Started,
                KernelEventType.Crashed,
                KernelEventType.Stopped
            ];
            for (const state of states) {
                expect(kernelStatusLabel(state) !== undefined).assertTrue();
                expect(kernelStatusColor(state) !== undefined).assertTrue();
            }
        });
    });
}
