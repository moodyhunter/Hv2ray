import native from 'libnative.so';
import { KernelEventType } from '../utils/Common';
import { CommonEventUtils } from '../utils/CommonEventUtils';
import { ILaunchPayload } from '../core/vpnlaunch/LaunchModel';
import { splitKernelFault } from './KernelFault';

export namespace VCoreManager {
    /**
     * 载荷的形状只在 core/vpnlaunch/LaunchModel.ets 定义一次：写它的是 VpnLauncher，
     * 读它的是 VpnAbility，字段名与顺序就是下面 native.startVCore 的四个参数。
     */
    export type StartVCoreParams = ILaunchPayload;
    export function StartVCore(params: StartVCoreParams): boolean {
        try {
            native.startVCore(params.config, params.statsPort, params.directTag, params.proxyTag);
        } catch (e) {
            // 拆段的规则在 vpn/KernelFault.ets：那边保证发出去的一定是 string[]，
            // 这里的职责只是把它广播出去。
            CommonEventUtils.publishKernelErrorEvent(KernelEventType.Crashed, splitKernelFault(e.message as string));
            return false;
        }

        return true;
    }

    export function StopVCore() {
        native.stopVCore()
    }
}