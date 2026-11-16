// SPDX-License-Identifier: GPL-3.0-or-later

/**
 * 内核启动装配的用例（纯逻辑，不建 context、不碰文件系统）。
 *
 * 这一层能纯跑起来的前提是整条链没有系统 API：LaunchModel → Generation → WgParams
 * 都不 import hilog / fs / @kit.ArkTS（Generation 原先的三处日志调用已经改成 notes）。
 * 副作用（读连接文件、清日志、调 vpnExtension）在 VpnLauncher.ets，只能在真机验；
 * LaunchFailure.NoConnectionSelected 也由它决定，所以这里只覆盖 ConfigUnreadable。
 *
 * 断言集中在最容易悄悄坏掉的东西上：与 ConfigTags 的同源关系（改一处没改另一处
 * 就是静默的路由错误）、"模式决定出站顺序、规则顺序决定优先级"，以及启动载荷在
 * 写侧与读侧的同源（'params' 那个键、空配置必须在起内核之前挡住）。
 */

import { describe, expect, it, TestType } from '@ohos/hypium';
import { ConfigRoot, Outbound, Rule, Router } from '../../../main/ets/core/config/Config';
import {
    API_INBOUND_TAG,
    API_OUTBOUND_TAG,
    DIRECT_OUTBOUND_TAG,
    PROXY_OUTBOUND_TAG,
    STATS_PORT,
    STATS_PORT_VALUE,
    TUN_INBOUND_TAG,
    WG_OUTBOUND_TAG,
} from '../../../main/ets/core/config/ConfigTags';
import { IWgParams, parseCidr } from '../../../main/ets/core/config/WgParams';
import {
    assemble,
    ILaunchPayload,
    ILaunchPlan,
    LAUNCH_PAYLOAD_PARAM,
    LaunchFailure,
    LaunchMode,
    parseLaunchPayload,
    rejectLaunch,
    TUN_FD_PLACEHOLDER,
    VPN_ABILITY_NAME,
} from '../../../main/ets/core/vpnlaunch/LaunchModel';

// ---------------------------------------------------------------- 测试输入

const CONNECTION_JSON = '{'
    + '"inbounds":[],'
    + '"outbounds":[{"tag":"outbound","protocol":"vmess","settings":{"address":"h.example","port":443}}],'
    + '"router":{"domainStrategy":"IpIfNonMatch","rule":[]}'
    + '}';

function connectionRoot(): ConfigRoot {
    return JSON.parse(CONNECTION_JSON) as ConfigRoot;
}

function completeWg(routes: string[]): IWgParams {
    return {
        privateKey: 'priv',
        peerPublicKey: 'peer',
        peerEndpoint: 'wg.example:51820',
        localIp: '100.64.0.1',
        mtu: 1420,
        keepaliveInterval: 25,
        routes: routes
    };
}

function emptyWg(): IWgParams {
    return completeWg([]);
}

function generatedConfig(plan: ILaunchPlan): ConfigRoot {
    const payload: ILaunchPayload = plan.payload as ILaunchPayload;
    return JSON.parse(payload.config) as ConfigRoot;
}

function outboundsOf(plan: ILaunchPlan): Outbound[] {
    return generatedConfig(plan).outbounds as Outbound[];
}

function rulesOf(plan: ILaunchPlan): Rule[] {
    return (generatedConfig(plan).router as Router).rule;
}

function outboundTags(plan: ILaunchPlan): string {
    const tags: string[] = [];
    for (const outbound of outboundsOf(plan)) {
        tags.push(outbound.tag);
    }
    return tags.join(',');
}

function ruleTags(plan: ILaunchPlan): string {
    const tags: string[] = [];
    for (const rule of rulesOf(plan)) {
        tags.push(rule.tag);
    }
    return tags.join(',');
}

export default function launchPlanTest() {
    describe('launchModelContractTest', () => {
        it('exports_the_placeholder_VpnAbility_replaces', TestType.FUNCTION, (): void => {
            // 对端是 VpnAbility.doCreateVpn 里的 config.replace(TUN_FD_PLACEHOLDER, 'fd:<n>')。
            // 这两边一旦不同源，TUN 入站就带着没换掉的接口名进内核。
            expect(TUN_FD_PLACEHOLDER).assertEqual('<<FDXXX>>');
            const plan = assemble(connectionRoot(), emptyWg(), LaunchMode.FullVpn);
            expect((plan.payload as ILaunchPayload).config.includes(TUN_FD_PLACEHOLDER))
                .assertTrue();
        });

        it('keeps_the_stats_port_in_sync_with_config_tags', TestType.FUNCTION, (): void => {
            const plan = assemble(connectionRoot(), emptyWg(), LaunchMode.FullVpn);
            const payload = plan.payload as ILaunchPayload;
            expect(payload.statsPort)
                .assertEqual(Number(STATS_PORT));
            expect(payload.statsPort)
                .assertEqual(STATS_PORT_VALUE);
        });

        it('keeps_proxy_and_direct_tags_in_sync_with_the_outbounds_it_writes', TestType.FUNCTION, (): void => {
            const plan = assemble(connectionRoot(), emptyWg(), LaunchMode.FullVpn);
            const payload = plan.payload as ILaunchPayload;
            expect(payload.proxyTag)
                .assertEqual(PROXY_OUTBOUND_TAG);
            expect(payload.directTag)
                .assertEqual(DIRECT_OUTBOUND_TAG);
            const outbounds = outboundsOf(plan);
            expect(outbounds[0].tag)
                .assertEqual(PROXY_OUTBOUND_TAG);
        });

        it('reports_an_unreadable_connection_instead_of_handing_the_kernel_nothing', TestType.FUNCTION, (): void => {
            const plan = assemble(undefined, emptyWg(), LaunchMode.FullVpn);
            expect(plan.failure)
                .assertEqual(LaunchFailure.ConfigUnreadable);
            expect(plan.payload)
                .assertUndefined();
            const rejected = rejectLaunch(LaunchFailure.NoConnectionSelected);
            expect(rejected.failure)
                .assertEqual(LaunchFailure.NoConnectionSelected);
            expect(rejected.notes.length)
                .assertEqual(0);
        });
    });

    describe('launchModeOrderTest', () => {
        it('puts_direct_first_in_wg_only_mode', TestType.FUNCTION, (): void => {
            const plan = assemble(connectionRoot(), emptyWg(), LaunchMode.WgOnly);
            expect(outboundTags(plan))
                .assertEqual(`${DIRECT_OUTBOUND_TAG},${PROXY_OUTBOUND_TAG}`);
        });

        it('appends_direct_last_in_full_vpn_mode', TestType.FUNCTION, (): void => {
            const plan = assemble(connectionRoot(), emptyWg(), LaunchMode.FullVpn);
            expect(outboundTags(plan))
                .assertEqual(`${PROXY_OUTBOUND_TAG},${DIRECT_OUTBOUND_TAG}`);
        });

        it('keeps_the_api_rule_ahead_of_the_geo_direct_rules', TestType.FUNCTION, (): void => {
            // 规则顺序就是匹配优先级：addStatsApi 与 addWireguard 是 unshift，
            // addRules 的两条 geo 直连规则是 push。装配步骤重排就会改变路由行为。
            const plan = assemble(connectionRoot(), emptyWg(), LaunchMode.FullVpn);
            expect(ruleTags(plan))
                .assertEqual(`${API_OUTBOUND_TAG},${DIRECT_OUTBOUND_TAG},${DIRECT_OUTBOUND_TAG}`);
            const rules = rulesOf(plan);
            expect(rules[0].inboundTag[0])
                .assertEqual(API_INBOUND_TAG);
            expect(rules[1].geoDomain !== undefined)
                .assertTrue();
            expect(rules[2].geoip !== undefined)
                .assertTrue();
        });
    });

    describe('launchWireGuardTest', () => {
        it('skips_the_wg_outbound_and_says_so_when_settings_are_incomplete', TestType.FUNCTION, (): void => {
            const wg: IWgParams = completeWg(['100.64.0.0/10']);
            wg.localIp = '';
            const plan = assemble(connectionRoot(), wg, LaunchMode.WgOnly);
            expect(plan.notes.length > 0)
                .assertTrue();
            expect(outboundTags(plan).includes(WG_OUTBOUND_TAG))
                .assertFalse();
            // 没配 WG 不影响 VPN 本身能起：载荷照旧，只是少了 wg-outbound 这一条。
            expect(plan.payload !== undefined)
                .assertTrue();
            expect(plan.failure)
                .assertUndefined();
        });

        it('drops_an_invalid_cidr_and_reports_it_without_dropping_the_peer', TestType.FUNCTION, (): void => {
            const plan = assemble(connectionRoot(), completeWg(['not-a-cidr', '100.64.0.0/10']),
                LaunchMode.WgOnly);
            expect(plan.notes.length)
                .assertEqual(1);
            expect(outboundTags(plan).includes(WG_OUTBOUND_TAG))
                .assertTrue();
            // WG 的规则在头部：addWireguard 用的是 unshift，优先于 geo 直连规则。
            expect(ruleTags(plan).startsWith(`${WG_OUTBOUND_TAG},`))
                .assertTrue();
            // 这条规则指向的入站也必须来自 ConfigTags：Generation 里这里曾写死 'tun'，
            // 与 TUN_INBOUND_TAG 不同源就是静默的路由错误。
            expect(rulesOf(plan)[0].inboundTag[0])
                .assertEqual(TUN_INBOUND_TAG);
        });

        it('skips_the_wg_outbound_when_no_route_survives_validation', TestType.FUNCTION, (): void => {
            const plan = assemble(connectionRoot(), completeWg(['100.64.0.0/999']), LaunchMode.WgOnly);
            expect(outboundTags(plan).includes(WG_OUTBOUND_TAG))
                .assertFalse();
            expect(plan.notes.length > 0)
                .assertTrue();
        });

        it('parses_v4_and_v6_cidr_and_rejects_the_rest', TestType.FUNCTION, (): void => {
            // parseCidr 从 WgSettings 挪到纯模块才能被这里覆盖，顺带把 Settings 页
            // 表单校验用的同一个函数钉住。
            // 注意它只校验分隔符、前缀数字与前缀范围，**不校验地址段**——下面
            // "not-an-ip" 那条是在说明现状，不是认可它。
            expect(JSON.stringify(parseCidr('100.64.0.0/10')))
                .assertEqual('{"ipAddr":"100.64.0.0","prefix":10}');
            expect(parseCidr('fe80::/64')?.prefix)
                .assertEqual(64);
            expect(parseCidr('not-an-ip/24') !== undefined)
                .assertTrue();
            expect(parseCidr('100.64.0.0/33'))
                .assertUndefined();
            expect(parseCidr('100.64.0.0'))
                .assertUndefined();
            expect(parseCidr('100.64.0.0//10'))
                .assertUndefined();
        });
    });

    /**
     * 载荷的双边契约：写它的是 VpnLauncher，读它的是 VpnAbility。
     * 'params' 这个键以前两边各写一遍字面量，与占位符是同一类问题，所以这里同样钉一次。
     */
    describe('launchPayloadContractTest', () => {
        it('keeps_the_want_key_and_ability_name_both_sides_use', TestType.FUNCTION, (): void => {
            expect(LAUNCH_PAYLOAD_PARAM).assertEqual('params');
            // 对端还有 module.json5 的 extensionAbilities[].name：这个串错了，起 VPN 直接失败。
            expect(VPN_ABILITY_NAME).assertEqual('VpnAbility');
        });

        it('refuses_a_payload_without_a_usable_configuration', TestType.FUNCTION, (): void => {
            // 系统按 wantAgent 重新拉起 VpnAbility 时 want 里没有参数；空配置交给内核只会回
            // 一句 infra/conf/v5cfg: unable to load json > EOF，读侧必须在起内核之前挡住。
            expect(parseLaunchPayload(undefined)).assertUndefined();
            expect(parseLaunchPayload('')).assertUndefined();
            expect(parseLaunchPayload('not json')).assertUndefined();
            // 这些正文都解得出 JSON，但没有可用的 config：在 null/数字上取属性会抛，
            // 而这个函数是 VpnAbility 在系统 onCreate 里调的——它不能抛出去。
            expect(parseLaunchPayload('[]')).assertUndefined();
            expect(parseLaunchPayload('null')).assertUndefined();
            expect(parseLaunchPayload('5')).assertUndefined();
            expect(parseLaunchPayload('"a string"')).assertUndefined();
            expect(parseLaunchPayload('{ "statsPort": 18888 }')).assertUndefined();
            expect(parseLaunchPayload('{ "config": "" }')).assertUndefined();
        });

        it('reads_back_the_payload_the_launcher_hands_over', TestType.FUNCTION, (): void => {
            const plan = assemble(connectionRoot(), emptyWg(), LaunchMode.FullVpn);
            const written = plan.payload as ILaunchPayload;
            const read = parseLaunchPayload(JSON.stringify(written));
            expect(read !== undefined).assertTrue();
            if (read !== undefined) {
                expect(read.config).assertEqual(written.config);
                expect(read.statsPort).assertEqual(STATS_PORT_VALUE);
                expect(read.directTag).assertEqual(DIRECT_OUTBOUND_TAG);
                expect(read.proxyTag).assertEqual(PROXY_OUTBOUND_TAG);
            }
        });
    });
}
