// SPDX-License-Identifier: GPL-3.0-or-later

/**
 * 启动内核所需的全部**决策**：一条连接的配置 + WireGuard 参数 + 运行模式 → 交给
 * VpnAbility 的那份 parameters。这里没有任何副作用——不读文件、不调 vpnExtension、
 * 不写日志、不 import 任何系统 API——整条装配因此能在不碰设备状态的情况下被用例覆盖
 * （entry/src/ohosTest/ets/test/LaunchPlan.test.ets）。副作用都在 VpnLauncher.ets，切法与 core/backup/ 的
 * Model / Store 一致。
 */
import { ConfigRoot } from "../config/Config";
import { DIRECT_OUTBOUND_TAG, PROXY_OUTBOUND_TAG, STATS_PORT_VALUE } from "../config/ConfigTags";
import { ConfigurationBuilder } from "../config/Generation";
import { IWgParams } from "../config/WgParams";

/**
 * 运行模式。取代之前一路从按钮传到 ConfigurationBuilder 的 isFullVpn 布尔：
 * 那个布尔的语义只体现在 addFreedomOutbound(prepend) 的参数上，读调用点看不出差别。
 * WgOnly 时 direct 出站排在最前，只有 WG 路由覆盖到的流量走 wg-outbound；
 * FullVpn 时其余流量都走选中的代理出站。
 */
export enum LaunchMode {
    FullVpn,
    WgOnly,
}

/**
 * TUN 入站的接口名占位符：主能力生成配置时写下它，VpnAbility 建好 TUN 后换成 "fd:<n>"。
 * 写入方与替换方必须是同一个值，之前这个串在 HomeDetail 和 VpnAbility 各写了一遍。
 */
export const TUN_FD_PLACEHOLDER = '<<FDXXX>>';

/**
 * 启动载荷在 want.parameters 里的键：写它的是 VpnLauncher.startExtension，读它的是
 * VpnAbility.parseStartParams。与占位符同一个规矩——两边各写一遍字面量，改一处就是
 * "系统按 wantAgent 重新拉起时什么参数都读不到"，而那只能真机发现。
 */
export const LAUNCH_PAYLOAD_PARAM = 'params';

/**
 * VPN 扩展能力的名字：module.json5 的 extensionAbilities、wantAgent 的 wants、
 * 起停两边的 abilityName 必须指向同一个它，所以这里留一份。
 */
export const VPN_ABILITY_NAME = 'VpnAbility';

/**
 * want.parameters['params'] 解出来的载荷。字段名与顺序就是 native.startVCore 的四个参数
 * （types/libnative/Index.d.ts、src/entry.cpp、vpn/VCoreManager.ets 三处同步），
 * 所以这里定义一次，VCoreManager.StartVCoreParams 用它做别名。
 */
export interface ILaunchPayload {
    config: string;
    statsPort: number;
    directTag: string;
    proxyTag: string;
}

/**
 * 为什么这次启动没有可用的配置。返回 code 不返回文案：文案归 UI（$r），
 * 与 core/backup/BackupModel.ets 的 BackupIssueCode 同一个做法。
 */
export enum LaunchFailure {
    /** 没有选中任何连接。 */
    NoConnectionSelected,
    /** 连接文件不存在或读不出、解不开。 */
    ConfigUnreadable,
    /**
     * 起 VPN 扩展能力的那一次**请求没发出去**（`vpnExtension.startVpnExtensionAbility` 抛了），
     * 所以配置装配得再好也没有任何东西被启动。
     *
     * **与之后异步到达的 `KernelEventType.Crashed` 不是一回事**：那一条是"扩展能力起来了、
     * 内核也起了、然后它自己崩了"，由 VpnAbility 经 CommonEventUtils 广播，界面那边单独弹一个
     * 带内核错误串的弹窗；这一条是"根本没起来"，只能由 `VpnLauncher.start()` 的返回值告诉调用方。
     * 两者都会表现成"VPN 没连上"，但归因与文案不同，合成一个成员就会丢信息。
     *
     * 加这个成员的原因是 F1：`startExtension()` 早就把失败折成了 false，可
     * `launchAndRemember()` 返回 void、`start()` 无条件 `return {}`，于是调用方拿到
     * `failure === undefined`——`Home.autoConnectOnStartup` 会为一次没发出去的请求打一条
     * "auto connected" 的日志。对照 Qv2ray 的 `QvConfigHandler::StartConnection`：它返回 false
     * 并弹 "Failed to start connection"。
     *
     * **重启路径上报不到这里**：`start(…, isRestarting: true)` 在把真正的那一次交给 500ms 定时器
     * 之后就已经返回 `{}` 了，那条路上的失败只剩日志（见 VpnLauncher.launchAndRemember 的注释）。
     */
    ExtensionStartFailed,
}

export interface ILaunchPlan {
    payload?: ILaunchPayload;
    failure?: LaunchFailure;
    /** 装配过程中折叠或跳过的东西（WG 未配置、非法 CIDR……），由调用方落日志。 */
    notes: string[];
}

/** 没有可用载荷时的结果，措辞与 sharelink 的 rejectLink 一致。 */
export function rejectLaunch(failure: LaunchFailure): ILaunchPlan {
    return { failure: failure, notes: [] };
}

/**
 * 把 want 里那份 JSON 正文解回载荷：写方是 VpnLauncher，读方是 VpnAbility。
 * 空串、解不开、顶层不是对象、config 为空都算"没有可用配置"——把它交给内核只会回一句
 * infra/conf/v5cfg: unable to load json > EOF，所以读侧必须在起内核之前挡住。
 * 这里任何输入都不许抛：调用它的是 VpnAbility 在系统 onCreate 里的那一步。
 */
export function parseLaunchPayload(raw: string | undefined): ILaunchPayload | undefined {
    if (raw === undefined || raw.length === 0) {
        return undefined;
    }
    try {
        const fields = JSON.parse(raw) as Record<string, Object>;
        if (!fields) {
            // 'null'、'0'、'""' 都走到这儿：在 null 上取属性是会抛的，先挡掉。
            return undefined;
        }
        const config = fields['config'];
        if (typeof config !== 'string' || config.length === 0) {
            return undefined;
        }
        const payload: ILaunchPayload = {
            config: config,
            statsPort: fields['statsPort'] as number,
            directTag: fields['directTag'] as string,
            proxyTag: fields['proxyTag'] as string,
        };
        return payload;
    } catch (error) {
        return undefined;
    }
}

/**
 * 自动连接用哪条连接。三态是照 Qv2ray 的 `Qv2rayAutoConnectionBehavior` 来的
 * （reference/Qv2ray/src/base/models/QvSettingsObject.hpp：AUTO_CONNECTION_NONE /
 * AUTO_CONNECTION_FIXED / AUTO_CONNECTION_LAST_CONNECTED）。
 *
 * **声明顺序与它的不一样**（它把 FIXED 排在 LAST_CONNECTED 前面，这里是 None / Last / Fixed），
 * 顺序按本仓的契约定死了：对照着 Qv2ray 读代码的人会觉得别扭，别"顺手改回去"。
 * 磁盘上存的是小写串而不是序号（映射在 core/config/StartupSettings.ets），所以改顺序不会
 * 挪位旧值——但 LaunchMode 不一样，它的序号会经由 `??` 那一路影响判断，见下。
 */
export enum AutoConnectPolicy {
    /** 不自动连任何连接。 */
    None,
    /** 连上次**成功**启动过的那一条。 */
    Last,
    /** 永远连固定的那一条。 */
    Fixed,
}

/**
 * 本次启动用哪种运行模式。
 *
 * Qv2ray 没有这一维（它只有"连哪条"，没有 FullVpn / WgOnly 之分），所以
 * `FollowLast` 与另两个值是本仓自己的设计，别把它们当成照抄 Qv2ray 的部分。
 */
export enum StartupModePreference {
    /** 跟着上一次成功启动的模式走；没有上次时退回 WgOnly（见 resolveLaunchMode）。 */
    FollowLast,
    /** 固定 WgOnly。 */
    WgOnly,
    /** 固定 FullVpn。 */
    Full,
}

/**
 * 决定这一次用哪种运行模式。
 *
 * FollowLast 且**没有上次**（首次启动、用户清了数据、或"上次"那条已经不存在）时退回
 * WgOnly：这与 pages/Home.ets 里 `@Local private isFullVpn: boolean = false` 的默认值
 * （false 即 WgOnly）是同一个默认。同一个默认值写两处，不一致的表现是"没记住的时候
 * 自动启动的模式与手动点一次启动不一样"，而这只能在真机上发现。
 *
 * 注意 FollowLast 那一路是 `??` 而不是 `||`：LaunchMode.FullVpn 是 0，用 `||` 会把 FullVpn
 * 当成"没有值"而悄悄变成 WgOnly（LaunchPlan.test.ets 里有一条专门钉这个写法）。
 */
export function resolveLaunchMode(preference: StartupModePreference,
    lastMode: LaunchMode | undefined): LaunchMode {
    if (preference === StartupModePreference.WgOnly) {
        return LaunchMode.WgOnly;
    }
    if (preference === StartupModePreference.Full) {
        return LaunchMode.FullVpn;
    }
    return lastMode ?? LaunchMode.WgOnly;
}

/**
 * 决定这一次自动连哪条连接。
 *
 * 返回**空串一律表示"这次不自动连"**：调用方自己决定是提示还是什么都不做，这里不抛、
 * 不返回可选类型也不弹文案（与 rejectLink / LaunchFailure 同一个做法：这一层只给事实）。
 * 所以"Fixed 但固定那条的 id 是空的"（用户还没在设置里选定）与"Last 但没有上次"
 * 都落到同一个空串上——它们对调用方是同一件事。
 */
export function resolveAutoConnectId(policy: AutoConnectPolicy,
    fixedConnectionId: string, lastConnectionId: string): string {
    if (policy === AutoConnectPolicy.Fixed) {
        return fixedConnectionId;
    }
    if (policy === AutoConnectPolicy.Last) {
        return lastConnectionId;
    }
    return '';
}

/**
 * 生成这一次启动要交给内核的全部东西。
 *
 * 步骤顺序不能重排：addStatsApi 与 addWireguard 往 router.rule 头部 unshift，
 * addRules 的 geo 直连规则在尾部 push——规则顺序就是匹配优先级。
 */
export function assemble(connectionRoot: ConfigRoot | undefined, wg: IWgParams, mode: LaunchMode): ILaunchPlan {
    if (connectionRoot === undefined) {
        // 空配置交给内核只会回一句 infra/conf/v5cfg: unable to load json > EOF，
        // 这里挡住，UI 也能说明是哪种情况。
        return rejectLaunch(LaunchFailure.ConfigUnreadable);
    }

    const builder = new ConfigurationBuilder(connectionRoot);
    builder.addStatsApi();
    builder.addHttpInbound();
    builder.addTunInbound(TUN_FD_PLACEHOLDER);
    builder.addFreedomOutbound(mode === LaunchMode.WgOnly);
    builder.addRules();
    builder.addWireguard(wg);

    const payload: ILaunchPayload = {
        config: JSON.stringify(builder.build()),
        statsPort: STATS_PORT_VALUE,
        directTag: DIRECT_OUTBOUND_TAG,
        proxyTag: PROXY_OUTBOUND_TAG,
    };
    return { payload: payload, notes: builder.notes };
}
