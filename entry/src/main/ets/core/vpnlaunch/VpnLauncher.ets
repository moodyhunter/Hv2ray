// SPDX-License-Identifier: GPL-3.0-or-later

/**
 * 起停内核的唯一落点：这里做全部副作用——读连接文件、清内核的 access.log/error.log、
 * 组 Want、调 vpnExtension。决策全在 LaunchModel.ets（纯，用例不碰设备状态）。
 * 切法与 core/backup/ 的 Store / Model 一致。
 *
 * 之前这些散在三处：装配与启动在 HomeDetail 组件里，停止在 pages/components/HomeCommon 的
 * stopKernel()，占位符字面量在 HomeDetail 与 VpnAbility 各写一遍。
 */
import { vpnExtension } from '@kit.NetworkKit';
import { application, Want } from '@kit.AbilityKit';
import fs from '@ohos.file.fs';
import { BUNDLE_NAME } from 'BuildProfile';
import { ConfigManager } from '../config/ConfigManager';
import { VCoreManager } from '../../vpn/VCoreManager';
import Logger from '../../utils/Logging';
import { VpnHostBinding } from './VpnHostBinding';
import {
    assemble,
    ILaunchPayload,
    LAUNCH_PAYLOAD_PARAM,
    LaunchFailure,
    LaunchMode,
    VPN_ABILITY_NAME
} from './LaunchModel';

const TAG = 'vpnlaunch/VpnLauncher';
/**
 * 内核已在跑时先停再起，中间要留时间：VpnAbility.onDestroy 里停内核、销毁 TUN 是异步的，
 * 紧接着起会让新的会话拿不到接口。这条时序以前写在 HomeDetail 的按钮回调里。
 */
const RESTART_DELAY_MS = 500;

/** 启动没有发生时缺了什么。弹窗由界面决定，这里只给原因码。 */
export interface ILaunchOutcome {
    failure?: LaunchFailure;
}

export namespace VpnLauncher {
    /**
     * @param connId 选中的连接；空串就是没选中
     * @param isRestarting 调用方（界面）知道内核当前是不是 Started；这里只按它决定要不要延时
     */
    export async function start(connId: string, mode: LaunchMode, isRestarting: boolean): Promise<ILaunchOutcome> {
        if (connId.length === 0) {
            return { failure: LaunchFailure.NoConnectionSelected };
        }
        const connectionRoot = await ConfigManager.loadConnectionFromFile(connId);
        if (connectionRoot === undefined) {
            Logger.Error(TAG, `connection ${connId} has no readable configuration file`);
            return { failure: LaunchFailure.ConfigUnreadable };
        }

        const plan = assemble(connectionRoot, ConfigManager.wireGuard, mode);
        for (const note of plan.notes) {
            Logger.Warn(TAG, note);
        }
        if (plan.failure !== undefined) {
            // 没可用的配置就别先停掉正在跑的会话：那会把一次点击变成"VPN 掉了 + 一个空白错误"。
            return { failure: plan.failure };
        }
        const payload: ILaunchPayload = plan.payload as ILaunchPayload;

        // 每次启动前都断开上一次的 VpnAbility，否则 startVpnExtensionAbility 不会换配置。
        // 这里刻意不带 StopVCore：内核是在 VpnAbility 里起的，由它自己的 onDestroy 停。
        await stopExtensionOnly();
        if (isRestarting) {
            setTimeout((): void => {
                void launch(payload);
            }, RESTART_DELAY_MS);
        } else {
            await launch(payload);
        }
        return {};
    }

    /** 界面主动停止：内核与扩展能力都要停掉（原 HomeCommon.stopKernel）。 */
    export async function stop(): Promise<void> {
        VCoreManager.StopVCore();
        // 完整停止扩展前先解绑：已绑定的扩展未必随 stop 立即销毁（ArkClash 的经验），
        // 留着连接只会让绑定状态与真实进程状态脱节。
        await VpnHostBinding.release();
        await stopExtensionOnly();
    }

    /**
     * 顺序照旧：断开旧会话 →（重启时延时）→ 清日志 → 起。之前清日志写在界面里的
     * doStartKernel 开头，也就是 stop 之后，这里保持一样。
     */
    async function launch(payload: ILaunchPayload): Promise<void> {
        await prepareKernelLogFiles();
        await startExtension(payload);
    }

    async function startExtension(payload: ILaunchPayload): Promise<void> {
        // 键名走 LAUNCH_PAYLOAD_PARAM，读它的是 VpnAbility.parseStartParams。
        const parameters: Record<string, Object> = {};
        parameters[LAUNCH_PAYLOAD_PARAM] = JSON.stringify(payload);
        const want: Want = {
            bundleName: BUNDLE_NAME,
            abilityName: VPN_ABILITY_NAME,
            parameters: parameters
        };
        try {
            await vpnExtension.startVpnExtensionAbility(want);
        } catch (e) {
            Logger.Error(TAG, `failed to start VpnAbility: ${JSON.stringify(e)}`);
            return;
        }
        Logger.Info(TAG, `VpnAbility start requested`);
        // 启动成功后绑定 :vpn（memmgr 回收优先级 + 断开信号，见 VpnHostBinding 文件头）。
        // 重启路径上 start() 开头的 stopExtensionOnly() 不走 stop()、不解绑，旧连接可能还在
        // ——bind() 的幂等处理（已绑定先 release）覆盖这条路径。
        VpnHostBinding.bind();
    }

    async function stopExtensionOnly(): Promise<void> {
        try {
            await vpnExtension.stopVpnExtensionAbility({
                bundleName: BUNDLE_NAME,
                abilityName: VPN_ABILITY_NAME,
            });
        } catch (error) {
            Logger.Error(TAG, `failed to stop VpnAbility: ${JSON.stringify(error)}`);
        }
    }

    /**
     * 内核把日志写在这两个文件里，启动前删掉重建，保证看到的一定是这一次的。
     * filesDir 走 application.getApplicationContext()，与 ConfigManager 同源；
     * 之前是从 getUIContext().getHostContext() 拿的，所以这段只能待在界面里。
     */
    async function prepareKernelLogFiles(): Promise<void> {
        let filesDir: string;
        try {
            filesDir = application.getApplicationContext().filesDir;
        } catch (error) {
            Logger.Error(TAG, `failed to get filesDir, kernel logs are not reset: ${JSON.stringify(error)}`);
            return;
        }

        for (const name of ['error.log', 'access.log']) {
            const path = filesDir + '/' + name;
            try {
                await fs.unlink(path);
            } catch (e) {
                Logger.Error(TAG, `failed to remove ${name}: ${JSON.stringify(e)}`);
            }
            try {
                const file = await fs.open(path, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE);
                await fs.close(file);
            } catch (e) {
                Logger.Error(TAG, `failed to create ${name}: ${JSON.stringify(e)}`);
            }
        }
    }
}
