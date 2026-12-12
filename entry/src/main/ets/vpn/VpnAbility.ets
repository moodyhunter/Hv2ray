// SPDX-License-Identifier: GPL-3.0-or-later
import { vpnExtension, VpnExtensionAbility } from '@kit.NetworkKit';
import { Want } from '@kit.AbilityKit';
import { rpc } from '@kit.IPCKit';
import Logger from '../utils/Logging';
import native from 'libnative.so';
import { KernelEventType, Stat } from '../utils/Common';
import { CommonEventUtils } from '../utils/CommonEventUtils';
import { BUNDLE_NAME } from 'BuildProfile';
import { GeoStore } from '../core/geo/GeoStore';
import { VCoreManager } from './VCoreManager';
import {
    LAUNCH_PAYLOAD_PARAM,
    parseLaunchPayload,
    TUN_FD_PLACEHOLDER,
    VPN_ABILITY_NAME
} from '../core/vpnlaunch/LaunchModel';

const TAG = "Hv2ray-VpnAbility";
const TUN_IP = "198.18.0.1";

/**
 * 主进程绑定用的空 RemoteObject：descriptor 只是个身份串，不承载任何 IPC 业务。
 * 为什么有下面 onConnect/onDisconnect 这两个"多出来的"回调：系统按约定调用
 * VpnExtensionAbility 类型声明里**没有**的这两个方法（未文档化行为，ArkClash 在
 * API 26 真机验证成立）。绑定本身只为两件事：把 :vpn 的 memmgr 回收优先级从 500
 * 降到 min(主进程)+100，以及让主进程的 onDisconnect 成为":vpn 死了"的推送信号。
 * 详见 core/vpnlaunch/VpnHostBinding.ets 的文件头。
 */
class HostBinding extends rpc.RemoteObject {
    constructor() {
        super('me.moody.hv2ray.vpn.host');
    }
}

export class VpnAbility extends VpnExtensionAbility {
    private vpnConnection: vpnExtension.VpnConnection = null!;
    private kernelCrashed: boolean = false;

    /**
     * 启动参数只在主能力调用 startVpnExtensionAbility 时才会带上：系统按 wantAgent
     * 重新拉起 VpnAbility 时 want 里什么都没有。没有配置就不要把空串交给内核，
     * 它只会回一句看不懂的 "infra/conf/v5cfg: unable to load json > EOF"。
     */
    private parseStartParams(want: Want): VCoreManager.StartVCoreParams | undefined {
        const raw = want.parameters?.[LAUNCH_PAYLOAD_PARAM] as string | undefined;
        if (raw === undefined || raw.length === 0) {
            Logger.Error(TAG, `VpnAbility started without start parameters`);
            return undefined;
        }
        // 解正文与"config 为空就不算有配置"的判定在 LaunchModel 里，写侧与读侧同一份。
        const params = parseLaunchPayload(raw);
        if (params === undefined) {
            Logger.Error(TAG, `VpnAbility started with an unusable configuration`);
            return undefined;
        }
        return params;
    }

    /**
     * 冷启动那一步在 VpnAbility 这一侧的对应物：目标不存在才创建（语义在 core/geo/GeoAssets.ets，
     * 不在这里重复判定）。
     *
     * 失败只落日志、**不 reject**：geo 缺失最多是两条直连规则落空，而"缺 geo 文件时内核到底会不会
     * 起不来"还没在真机上验过——真在这里 reject，用户看到的就是"VPN 打不开"，比"部分域名没直连"更糟，
     * 而且把一份数据问题说成了连接问题。
     */
    private async prepareGeoAssets(): Promise<void> {
        try {
            const result = await GeoStore.ensureGeoAssets(this.context);
            Logger.Info(TAG, `geo assets ready, ${result.copiedCount} created, ${result.failedCount} failed`);
            for (const failure of result.failures) {
                Logger.Error(TAG, `geo asset: ${failure}`);
            }
        } catch (error) {
            // 兜底：GeoStore 已经 catch 住每一条 IO 失败，这里不让一次意外抛进上面的 catch——
            // 那里会发 Crashed 事件，Home 页会为它弹一个对话框。
            Logger.Error(TAG, `failed to prepare the geo assets: ${JSON.stringify(error)}`);
        }
    }

    private async doCreateVpn(want: Want): Promise<void> {
        this.kernelCrashed = false;

        const params = this.parseStartParams(want);
        if (!params) {
            CommonEventUtils.publishKernelErrorEvent(KernelEventType.Crashed, ['no configuration to start']);
            return Promise.reject();
        }

        try {
            let config: vpnExtension.VpnConfig = {
                addresses: [{ address: { address: TUN_IP, family: 1 }, prefixLength: 24 }],
                dnsAddresses: ['1.1.1.1'],
                blockedApplications: [BUNDLE_NAME]
            };
            const tunFd = await this.vpnConnection.create(config);
            Logger.Info(TAG, `Starting VPN on fd ${tunFd}`);

            this.vpnConnection.protectProcessNet();

            // 占位符与写它的一侧同源（LaunchModel.TUN_FD_PLACEHOLDER）。之前两边各写了一遍
            // 字面量，改一边就是静默的拿不到接口。
            params.config = params.config.replace(TUN_FD_PLACEHOLDER, 'fd:' + tunFd.toString());

            // 这一处**不是冗余调用**（与 EntryAbility.prepareGeoAssets 各调一次是刻意的）：
            // 用户可以直接在系统设置里打开 VPN，那条路径不经过 EntryAbility，此时沙箱里可能还没有
            // 那两个 .dat，而内核的配置里已经按常量指着它们了。两个进程是**同一个应用沙箱**
            // （VpnExtensionAbility 没有独立沙箱），所以重复调用只是多付一次 stat 与一次读预置。
            await this.prepareGeoAssets();

            if (VCoreManager.StartVCore(params)) {
                Logger.Warn(TAG, `StartVCore succeeded`);
                native.onStatisticsEvent((stats: Stat) => {
                    CommonEventUtils.publishStatsEvent(stats);
                });
                CommonEventUtils.publishKernelErrorEvent(KernelEventType.Started);
            } else {
                // 内核自己的错误内容由 StartVCore 作为 Crashed 事件发出去了。这里不能再补
                // 一发不带 message 的事件：Home 页会为每个 Crashed 弹一个对话框，空的那条
                // 只能落到 err_kernel_start_failed 那份兜底文案——等于白弹一个框。
                return Promise.reject();
            }
        } catch (e) {
            Logger.Error(TAG, `Failed to start VPN: ${e.message}`);
            CommonEventUtils.publishKernelErrorEvent(KernelEventType.Crashed, [`Failed to start VPN: ${e.message}`]);
            return Promise.reject();
        }
    }

    onCreate(want: Want): void {
        Logger.Info(TAG, `VpnAbility onCreate`);
        CommonEventUtils.publishKernelErrorEvent(KernelEventType.Starting);
        this.vpnConnection = vpnExtension.createVpnConnection(this.context);
        this.doCreateVpn(want)
            .catch(() => {
                this.kernelCrashed = true;
                this.cleanupVpn();
            });
    }

    /** 主进程 connectServiceExtensionAbility 成功时被系统调用；本类不承载业务，返回空实现即可。 */
    onConnect(_want: Want): rpc.RemoteObject {
        Logger.Info(TAG, `host binding connected`);
        return new HostBinding();
    }

    /** 绑定断开时系统调用；:vpn 侧无需处理——主进程那侧的 onDisconnect 才是死亡信号。 */
    onDisconnect(_want: Want): void {
    }

    private async cleanupVpn() {
        VCoreManager.StopVCore();
        const want: Want = {
            bundleName: BUNDLE_NAME,
            abilityName: VPN_ABILITY_NAME,
        };
        await this.vpnConnection.destroy()
            .catch(() => {
                Logger.Error(TAG, `failed to destroy vpnConnection`);
            });
        await vpnExtension.stopVpnExtensionAbility(want)
            .catch(() => {
                Logger.Error(TAG, `failed to stop VpnAbility`);
            });
    }

    async onDestroy() {
        if (!this.kernelCrashed) {
            CommonEventUtils.publishKernelErrorEvent(KernelEventType.Stopped);
        }
        VCoreManager.StopVCore();
        try {
            await this.vpnConnection.destroy()
        } catch (error) {
            Logger.Error(TAG, `failed to destroy vpnConnection: ${JSON.stringify(error)}`);
        }
        Logger.Info(TAG, `Stopped VPN`)
    }
}
