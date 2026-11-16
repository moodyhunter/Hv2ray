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
