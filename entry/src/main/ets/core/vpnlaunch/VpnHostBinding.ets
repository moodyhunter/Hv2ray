// SPDX-License-Identifier: GPL-3.0-or-later

/**
 * 主进程绑定 :vpn 扩展进程（VpnAbility）的机制，参考 ArkClash ADR-0038 与
 * docs/plan-vpn-process-restart.md §6 的 C1'。
 *
 * 为什么绑定（memmgr 的回收优先级公式，设备实测取证见 plan §3）：
 *   - 无绑定的 extension 进程回收优先级固定 500（memmgr SetConnectExtensionProcPrio：
 *     extension = min(绑定方优先级)+100，无绑定按 400 算），**永远先于普通后台应用（400）被杀**。
 *     本机实测：应用退后台后 :vpn 被 memmgrservice 以 LowMemoryKill / SYSTEM_CAMERA_QUICK_KILL
 *     杀掉，SIGKILL 不走 onDestroy，主进程毫无察觉，界面状态停在陈旧的"已启动"。
 *   - 绑定之后 :vpn 降到 min(主进程优先级)+100：主进程持 taskKeeping 长时任务在 200 档 → :vpn 到
 *     300；前台时主进程 0 → :vpn 100。被杀概率大幅下降。
 *   - 副产品：绑定断开回调（onDisconnect）成为":vpn 死了"的推送信号（ArkClash 他仓实测 40–70ms
 *     送达）。本期只落日志，恢复逻辑（期望状态 + 自动补启动）是后续的方案 A/B。
 *
 * 两个别记错的点：
 *   - onConnect/onDisconnect 是**未文档化行为**：VpnExtensionAbility 的类型声明里没有这两个
 *     回调，系统按约定调用（ArkClash 在 API 26 真机成立；官方错误码表有 16000002 Incorrect
 *     ability type，跨版本有风险——所以绑定失败绝不能弄坏启动路径，本文件全部失败只落日志）。
 *   - connectServiceExtensionAbility 只在 UIExtensionContext / UIAbilityContext /
 *     AppServiceExtensionContext 上，ApplicationContext 与基类 Context 没有——所以 hostContext
 *     必须由 EntryAbility 冷启动时注入 this.context（UIAbilityContext）。
 */
import { common, Want } from '@kit.AbilityKit';
import { BUNDLE_NAME } from 'BuildProfile';
import Logger from '../../utils/Logging';
import { VPN_ABILITY_NAME } from './LaunchModel';

const TAG = 'vpnlaunch/VpnHostBinding';

export namespace VpnHostBinding {
    let hostContext: common.UIAbilityContext | undefined = undefined;
    /** connectServiceExtensionAbility 的返回值；-1 = 当前没有连接。 */
    let connectionId: number = -1;
    let bound: boolean = false;

    /** EntryAbility 冷启动时注入一次；绑定 API 只挂在 UIAbilityContext 上（见文件头）。 */
    export function setHostContext(context: common.UIAbilityContext): void {
        hostContext = context;
    }

    /**
     * 绑定 :vpn 扩展。幂等：已绑定先释放旧连接——重启路径上 start() 开头的 stopExtensionOnly()
     * 不走 stop()，旧连接可能还挂着，靠这里兜住。失败只落日志：**绑定失败不影响 VPN 启动**。
     */
    export function bind(): void {
        if (bound) {
            void release();
        }
        if (hostContext === undefined) {
            // 已知缺口：EntryAbility.onCreate 之前不会有启动事件，走到这里说明注入没发生。
            Logger.Warn(TAG, 'host context not injected, skip binding the vpn extension');
            return;
        }
        // want 不携带启动配置：只在 VPN 已启动成功后绑定，不触发"绑定拉起扩展"的路径；
        // 即使发生（边缘），VpnAbility 对空参数的现有行为原样兜住（Crashed → cleanupVpn）。
        const want: Want = {
            bundleName: BUNDLE_NAME,
            abilityName: VPN_ABILITY_NAME
        };
        // 回调照 ArkClash 的零参写法（接口声明带参数，少写的参数在赋值时兼容）。
        const options: common.ConnectOptions = {
            onConnect: (): void => {
                Logger.Info(TAG, 'host bound to VpnAbility');
            },
            onDisconnect: (): void => {
                // :vpn 进程已经不在了（被杀或主动退出）——这是"死了"的推送信号。
                // 本期只落日志：界面状态仍会停在陈旧的"已启动"，恢复是方案 A/B 的事。
                Logger.Warn(TAG, 'host binding lost: the :vpn process is gone');
                clearState();
            },
            onFailed: (code: number): void => {
                Logger.Error(TAG, `failed to bind the vpn extension, code ${code}`);
                clearState();
            }
        };
        try {
            connectionId = hostContext.connectServiceExtensionAbility(want, options);
            bound = true;
        } catch (error) {
            connectionId = -1;
            bound = false;
            Logger.Error(TAG, `connectServiceExtensionAbility threw: ${JSON.stringify(error)}`);
        }
    }

    /** 解绑。未绑定直接返回；"宿主已经退出时连接也已失效"——解绑的错吞掉，只落日志。 */
    export async function release(): Promise<void> {
        if (!bound || hostContext === undefined) {
            return;
        }
        const id = connectionId;
        clearState();
        try {
            await hostContext.disconnectServiceExtensionAbility(id);
        } catch (error) {
            Logger.Warn(TAG, `failed to disconnect the host binding: ${JSON.stringify(error)}`);
        }
    }

    function clearState(): void {
        connectionId = -1;
        bound = false;
    }
}