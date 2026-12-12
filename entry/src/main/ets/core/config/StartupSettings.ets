// SPDX-License-Identifier: GPL-3.0-or-later

/**
 * settings.json 里 `startup` 那一段的**磁盘形状与默认值**：启动行为（自动连哪一条、用什么模式）
 * 加上"上一次成功启动的是什么"。与 WgSettings.ets 是同一个切法——一个 ISerializable 子类，
 * 逐键白名单读写，任何输入都不抛，未知/坏值一律退回默认；解析与渲染仍然只在 ConfigModel 一处。
 *
 * 枚举的定义在 core/vpnlaunch/LaunchModel.ets（AutoConnectPolicy / StartupModePreference / LaunchMode），
 * 不在这里：它们是启动决策的一部分，VpnLauncher 与界面按那两个枚举问"该怎么启"。本文件只做一件事——
 * **把枚举与磁盘上的小写字符串对上**。所以这里是 core/config → core/vpnlaunch 的单向 import
 * （LaunchModel 那边反过来 import config 的 Config/ConfigTags/Generation/WgParams，没有回边，不成环）。
 *
 * 磁盘上的取值一律是小写串（"none" / "last" / "fixed"，"followLast" / "wgOnly" / "full"，
 * "full" / "wgOnly"）而不是枚举序号：这个文件是人也能打开改的，而序号在加一个枚举成员时会
 * 把磁盘上所有旧值整体挪位（AGENTS.md §0.4 那条"读侧的回退通道本身就是迁移通道"在这里没有
 * 便宜的实现）。四个映射函数与 StartupSettings 放在一起并且导出，是因为**读与写必须用同一张表**：
 * 各写一遍 switch 就是"存进去的和读出来的是两个值"那种最难归因的坏法。
 */
import { ISerializable } from "../common/ISerializable";
import { AutoConnectPolicy, LaunchMode, StartupModePreference } from "../vpnlaunch/LaunchModel";

/** 磁盘上的词汇。四个常量按上面那三组一一对应，改串就是改磁盘格式。 */
const AUTO_CONNECT_NONE = 'none';
const AUTO_CONNECT_LAST = 'last';
const AUTO_CONNECT_FIXED = 'fixed';
const MODE_FOLLOW_LAST = 'followLast';
const MODE_WG_ONLY = 'wgOnly';
const MODE_FULL = 'full';
/** lastMode 没有值时写的是空串——见 StartupSettings.doSerialize 的注释。 */
const LAST_MODE_UNKNOWN = '';

/** 自动连哪一条：磁盘串 → 枚举。认不出的值（人手改的、将来删掉的成员）退回"不自动连"。 */
export function autoConnectPolicyOf(text: string | undefined): AutoConnectPolicy {
    if (text === AUTO_CONNECT_LAST) {
        return AutoConnectPolicy.Last;
    }
    if (text === AUTO_CONNECT_FIXED) {
        return AutoConnectPolicy.Fixed;
    }
    return AutoConnectPolicy.None;
}

/** 自动连哪一条：枚举 → 磁盘串。与上面同一张表，别在这儿再写一个 switch。 */
export function autoConnectPolicyText(policy: AutoConnectPolicy): string {
    if (policy === AutoConnectPolicy.Last) {
        return AUTO_CONNECT_LAST;
    }
    if (policy === AutoConnectPolicy.Fixed) {
        return AUTO_CONNECT_FIXED;
    }
    return AUTO_CONNECT_NONE;
}

/** 启动用什么模式：磁盘串 → 枚举。认不出（含缺失）一律退回"跟着上次"。 */
export function startupModePreferenceOf(text: string | undefined): StartupModePreference {
    if (text === MODE_WG_ONLY) {
        return StartupModePreference.WgOnly;
    }
    if (text === MODE_FULL) {
        return StartupModePreference.Full;
    }
    return StartupModePreference.FollowLast;
}

/** 启动用什么模式：枚举 → 磁盘串。 */
export function startupModePreferenceText(mode: StartupModePreference): string {
    if (mode === StartupModePreference.WgOnly) {
        return MODE_WG_ONLY;
    }
    if (mode === StartupModePreference.Full) {
        return MODE_FULL;
    }
    return MODE_FOLLOW_LAST;
}

/**
 * 上一次**成功**启动用的运行模式 → 磁盘串。没有上一次（undefined）写成空串：
 * 这个文件始终自描述（与 groups.json 里那个订阅槽同一个理由——读侧不必猜"没有这个键算什么"），
 * 所以缺值也是一种明确的取值，而不是少一个键。
 */
export function lastLaunchModeText(mode: LaunchMode | undefined): string {
    if (mode === LaunchMode.WgOnly) {
        return MODE_WG_ONLY;
    }
    if (mode === LaunchMode.FullVpn) {
        return MODE_FULL;
    }
    return LAST_MODE_UNKNOWN;
}

/**
 * 上一次成功启动用的运行模式：磁盘串 → 枚举。空串、认不出的值、缺失都是 undefined——
 * **"说不出上次的模式"与"上次的模式是某个默认值"必须是两回事**：跟着上次的那条策略要靠它决定
 * 没有上次时退回什么，猜一个默认值就等于把"从没启动过"伪装成"上次是这么起的"。
 */
export function lastLaunchModeOf(text: string | undefined): LaunchMode | undefined {
    if (text === MODE_WG_ONLY) {
        return LaunchMode.WgOnly;
    }
    if (text === MODE_FULL) {
        return LaunchMode.FullVpn;
    }
    return undefined;
}

/**
 * settings.json 里 `startup` 那一段的活状态。
 *
 * `lastConnectionId` / `lastMode` 是**上一次成功启动**的那一次，由 VpnLauncher 在启动成功之后
 * 经 ConfigManager.rememberLastLaunch 推进（语义照 Qv2ray 的 lastConnectedId）：启动失败不推进，
 * 所以"上次"必须是事实而不是意图。前三个字段是用户在设置页选的，走 saveStartupSettings。
 *
 * 默认值刻意是"什么都不做"（不自动连、跟着上次、没有上次）：新用户第一次打开这个开关时
 * 界面上说的必须是真的。
 */
export class StartupSettings extends ISerializable {
    autoConnect: AutoConnectPolicy = AutoConnectPolicy.None;
    fixedConnectionId: string = '';
    mode: StartupModePreference = StartupModePreference.FollowLast;
    lastConnectionId: string = '';
    lastMode: LaunchMode | undefined = undefined;

    constructor() {
        super('StartupSettings');
    }

    protected doSerialize(): object {
        const result: object = new Object();
        result['autoConnect'] = autoConnectPolicyText(this.autoConnect);
        result['fixedConnectionId'] = this.fixedConnectionId;
        result['mode'] = startupModePreferenceText(this.mode);
        result['lastConnectionId'] = this.lastConnectionId;
        result['lastMode'] = lastLaunchModeText(this.lastMode);
        return result;
    }

    protected doFill(input: object): void {
        // JSON.parse('null') 之类的形状在这里就会进来：在 null 上取属性是会抛的，而这条路的尽头是
        // EntryAbility.onCreate。用 !input 而不是逐个比 null / undefined（与 parseLaunchPayload 同一写法）。
        if (!input) {
            return;
        }
        if (typeof input['autoConnect'] === 'string') {
            this.autoConnect = autoConnectPolicyOf(input['autoConnect'] as string);
        }
        if (typeof input['fixedConnectionId'] === 'string') {
            this.fixedConnectionId = input['fixedConnectionId'] as string;
        }
        if (typeof input['mode'] === 'string') {
            this.mode = startupModePreferenceOf(input['mode'] as string);
        }
        if (typeof input['lastConnectionId'] === 'string') {
            this.lastConnectionId = input['lastConnectionId'] as string;
        }
        // lastMode 与其它字段不一样：缺失、不是字符串、认不出，三种都是 undefined
        // （"说不出上次的模式"与"上次的模式是某个默认值"是两回事，见 lastLaunchModeOf）。
        const rawLastMode: Object | undefined = input['lastMode'];
        this.lastMode = lastLaunchModeOf(typeof rawLastMode === 'string' ? rawLastMode as string : '');
    }
}