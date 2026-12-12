// SPDX-License-Identifier: GPL-3.0-or-later
import { AbilityConstant, ConfigurationConstant, UIAbility, Want, wantAgent } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { BUNDLE_NAME } from 'BuildProfile';
import Logger from '../utils/Logging';
import backgroundTaskManager from '@ohos.resourceschedule.backgroundTaskManager';
import { ConfigManager } from '../core/config/ConfigManager';
import { GeoStore } from '../core/geo/GeoStore';
import { VpnHostBinding } from '../core/vpnlaunch/VpnHostBinding';
import { VPN_ABILITY_NAME } from '../core/vpnlaunch/LaunchModel';

const TAG = "Hv2ray-EntryAbility";

export default class EntryAbility extends UIAbility {
    async onCreate(_want: Want, _launchParam: AbilityConstant.LaunchParam) {
        try {
            this.context.getApplicationContext()
                .setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
        } catch (error) {
            Logger.Error(TAG, `setColorMode failed?`);
        }
        Logger.Info(TAG, "onCreate");
        // 把 UIAbilityContext 注入宿主绑定模块：connectServiceExtensionAbility 只在
        // UIAbilityContext 这一级的 context 上，ApplicationContext / 基类 Context 都没有。
        // 已知缺口：应用冷启动而 VPN 已在跑（上一会话遗留的 :vpn）时没有新的启动事件，
        // 这一次冷启动不会挂上绑定，要等下一次 start/stop——等方案 A 的期望状态补上。
        VpnHostBinding.setHostContext(this.context);
        await ConfigManager.loadConfigurations();
        await ConfigManager.saveConfigurations();
        await this.prepareGeoAssets();
        await this.startBackgroundRunning();
    }

    /**
     * 把包里预置的 geosite / geoip 补到沙箱那两条固定路径。语义在 core/geo/GeoAssets.ets：
     * **目标不存在才创建**，已存在就完全不碰（不比对版本、不随应用升级重拷），唯一的更新出口是设置页那个按钮。
     *
     * 放在冷启动而不是"点启动 VPN 时"：路由规则里那两条 geo 直连规则（core/config/Generation.ets）
     * 按常量指这两个文件，缺文件的表现是静默的"国内域名没走直连"，越晚补越难归因。
     *
     * 失败只落日志、**不弹窗也不阻断启动**（照 VpnLauncher 的做法）：geo 缺失最多是那两条规则落空，
     * 而"缺 geo 文件时内核到底会怎样"还没在真机上验过，不在这里替它做决定。
     */
    private async prepareGeoAssets(): Promise<void> {
        try {
            const result = await GeoStore.ensureGeoAssets(this.context);
            Logger.Info(TAG, `geo assets ready, ${result.copiedCount} created, ${result.failedCount} failed`);
            for (const failure of result.failures) {
                Logger.Error(TAG, `geo asset: ${failure}`);
            }
        } catch (error) {
            // GeoStore 内部已经兜住了每一条 IO 失败，这里只是不让一次意外抛断冷启动——
            // 抛出去等于 onCreate 失败，而那跟"少一份 geo 数据"完全不成比例。
            Logger.Error(TAG, `failed to prepare the geo assets: ${JSON.stringify(error)}`);
        }
    }

    async onWindowStageCreate(windowStage: window.WindowStage): Promise<void> {
        Logger.Info(TAG, "onWindowStageCreate");
        await windowStage.loadContent('pages/Index')
            .catch((e: BusinessError) => {
                Logger.Error(TAG, `Failed to load the content, error: ${JSON.stringify(e)}`);
            });

        try {
            let mainWindow = await windowStage.getMainWindow();
            mainWindow.setWindowDecorVisible(false);
            mainWindow.setWindowDecorHeight(60);
        } catch (error) {
            Logger.Error(TAG, `failed to set window properties: ${JSON.stringify(error)}`)
        }
    }

    onWindowStageDestroy(): void {
        Logger.Info(TAG, "onWindowStageDestroy");
    }

    onForeground(): void {
        // Ability has brought to foreground
        Logger.Info(TAG, "onForeground");
    }

    onBackground(): void {
        // Ability has back to background
        Logger.Info(TAG, "onBackground");
    }

    async onPrepareToTerminateAsync(): Promise<boolean> {
        return true;
    }

    private async startBackgroundRunning() {
        Logger.Info(TAG, `startBackgroundRunning`);
        try {
            const WANT_AGENT_INFO: wantAgent.WantAgentInfo = {
                wants: [{ bundleName: BUNDLE_NAME, abilityName: VPN_ABILITY_NAME }],
                actionType: wantAgent.OperationType.START_ABILITY,
                requestCode: 0,
                wantAgentFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
            };
            let wantAgentObj = await wantAgent.getWantAgent(WANT_AGENT_INFO);
            let req = new backgroundTaskManager.ContinuousTaskRequest();
            req.backgroundTaskModes = [backgroundTaskManager.BackgroundTaskMode.MODE_TASK_KEEPING];
            req.backgroundTaskSubmodes = [backgroundTaskManager.BackgroundTaskSubmode.SUBMODE_NORMAL_NOTIFICATION];
            req.wantAgent = wantAgentObj;

            let res = await backgroundTaskManager.startBackgroundRunning(this.context, req);
            Logger.Info(TAG, `startBackgroundRunning: succeeded: ${JSON.stringify(res)}`);
        } catch (error) {
            let e = error as BusinessError;
            Logger.Error(TAG, `startBackgroundRunning: failed. code is ${e.code} message is ${e.message}`);
        }
    }
}
