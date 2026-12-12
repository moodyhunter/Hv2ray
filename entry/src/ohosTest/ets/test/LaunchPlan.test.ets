// SPDX-License-Identifier: GPL-3.0-or-later

/**
 * 内核启动装配的用例（纯逻辑，不建 context、不碰文件系统）。
 *
 * 这一层能纯跑起来的前提是整条链没有系统 API：LaunchModel → Generation → WgParams
 * 都不 import hilog / fs / @kit.ArkTS（Generation 原先的三处日志调用已经改成 notes）。
 * 副作用（读连接文件、清日志、调 vpnExtension）在 VpnLauncher.ets，只能在真机验；
 * LaunchFailure.NoConnectionSelected 也由它决定，所以这里只覆盖 ConfigUnreadable。
 *
 * 断言钉的是最容易悄悄坏掉的东西：与 ConfigTags 的同源关系（改一处没改另一处就是静默的
 * 路由错误）、"模式决定出站顺序、规则顺序决定优先级"、生成配置里每一项的**字段值**
 * （stats 端口、TUN 的 MTU 与默认路由、geo 文件路径、WireGuard 的每个参数），
 * 以及启动载荷在写侧与读侧的同源（'params' 键、空配置必须在起内核前挡住）。
 */

import { describe, expect, it, TestType } from '@ohos/hypium';
import { ConfigRoot, Outbound, Rule, Router } from '../../../main/ets/core/config/Config';
import {
    API_INBOUND_TAG,
    API_OUTBOUND_TAG,
    DIRECT_OUTBOUND_TAG,
    GEOIP_PATH,
    GEOSITE_PATH,
    HTTP_INBOUND_TAG,
    PROXY_OUTBOUND_TAG,
    STATS_PORT,
    STATS_PORT_VALUE,
    TUN_INBOUND_TAG,
    WG_OUTBOUND_TAG,
} from '../../../main/ets/core/config/ConfigTags';
import { TUN_INTERFACE_MTU } from '../../../main/ets/core/config/Generation';
import { IWgParams, parseCidr } from '../../../main/ets/core/config/WgParams';
import {
    assemble,
    AutoConnectPolicy,
    ILaunchPayload,
    ILaunchPlan,
    LAUNCH_PAYLOAD_PARAM,
    LaunchFailure,
    LaunchMode,
    parseLaunchPayload,
    rejectLaunch,
    resolveAutoConnectId,
    resolveLaunchMode,
    StartupModePreference,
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

/** 去掉某一个必填的 WireGuard 取值：四个 OR 分支要能分别构造。 */
function wgWithout(field: string): IWgParams {
    const wg = completeWg(['100.64.0.0/10']);
    if (field === 'privateKey') {
        wg.privateKey = '';
    }
    if (field === 'peerPublicKey') {
        wg.peerPublicKey = '';
    }
    if (field === 'peerEndpoint') {
        wg.peerEndpoint = '';
    }
    if (field === 'localIp') {
        wg.localIp = '';
    }
    return wg;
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

/**
 * 下面几个 helper 是给"字段契约"那组用例用的：生成出来的配置里，services 与出站 settings
 * 都是自由形状（JsonObject 的索引签名），与其在测试里再声明一份类型，不如按 key 取值。
 */
function generatedObject(plan: ILaunchPlan): Record<string, Object> {
    return JSON.parse((plan.payload as ILaunchPayload).config) as Record<string, Object>;
}

function mapOf(parent: Record<string, Object>, key: string): Record<string, Object> {
    return parent[key] as Record<string, Object>;
}

function arrayOf(parent: Record<string, Object>, key: string): Object[] {
    return parent[key] as Object[];
}

function itemWithTag(items: Object[], tag: string): Record<string, Object> {
    for (const item of items) {
        const record = item as Record<string, Object>;
        if (record['tag'] === tag) {
            return record;
        }
    }
    // 没找到就是整项没生成：先红在这里，后面的字段断言才不会堆成一片噪音。
    expect().assertFail();
    return {} as Record<string, Object>;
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
            // 这些串是用户在 Settings 页里贴进来的：前后空白要能忽略，只有掩码没有地址要挡掉。
            expect(JSON.stringify(parseCidr(' 100.64.0.0 / 10 ')))
                .assertEqual('{"ipAddr":"100.64.0.0","prefix":10}');
            expect(parseCidr('/24'))
                .assertUndefined();
            expect(parseCidr('100.64.0.0/'))
                .assertUndefined();
            // IPv6 的上界是 128：按 32 判的话 fe80::/64 就进不来了（上面那条正例靠的就是它）。
            expect(parseCidr('fe80::/129'))
                .assertUndefined();
        });
    });

    /**
     * 生成配置的**字段**契约。上面那组只钉了顺序与 tag 同源——那是 AGENTS.md 第 8 节
     * "'outbound' 一度散在 6 处" 的教训。这一组钉的是值：stats 端口、TUN 的 MTU 与默认路由、
     * geo 数据文件的路径、WireGuard 出站的每个字段。这些错了不会编译失败，也不会让 VPN
     * 起不来，只会按另一套参数跑（统计读不到、路由不到、MTU 不对）。
     */
    describe('generatedFieldTest', () => {
        it('writes_the_stats_port_and_services_the_generator_declares', TestType.FUNCTION, (): void => {
            const plan = assemble(connectionRoot(), emptyWg(), LaunchMode.FullVpn);
            const config = generatedObject(plan);
            const inbounds = arrayOf(config, 'inbounds');
            // 输入的连接没有入站，这里就是 stats + http 两条；多一条或少一条都是契约变化。
            expect(inbounds.length).assertEqual(2);

            const stats = itemWithTag(inbounds, API_INBOUND_TAG);
            expect(stats['protocol']).assertEqual('dokodemo-door');
            // 注意两处形态不同：配置里是 ConfigTags 的字符串 '18888'，交给 native 的是
            // STATS_PORT_VALUE 那个数。两边必须来自同一个常量，所以两边都比一次。
            expect(stats['port']).assertEqual(STATS_PORT);
            expect(stats['listen']).assertEqual('127.0.0.1');
            const statsSettings = mapOf(stats, 'settings');
            expect(statsSettings['address']).assertEqual('127.0.0.1');
            expect(JSON.stringify(statsSettings['networks'])).assertEqual('["TCP"]');

            const services = mapOf(config, 'services');
            expect(JSON.stringify(services['commander']))
                .assertEqual(`{"name":["stats"],"tag":"${API_OUTBOUND_TAG}"}`);
            expect(JSON.stringify(services['stats'])).assertEqual('{}');
            const policy = mapOf(mapOf(mapOf(services, 'policy'), 'system'), 'stats');
            expect(policy['inboundUplink'] === true).assertTrue();
            expect(policy['inboundDownlink'] === true).assertTrue();
            expect(policy['outboundUplink'] === true).assertTrue();
            expect(policy['outboundDownlink'] === true).assertTrue();
        });

        it('gives_the_tun_service_the_mtu_address_and_default_route', TestType.FUNCTION, (): void => {
            const plan = assemble(connectionRoot(), emptyWg(), LaunchMode.FullVpn);
            const tun = mapOf(mapOf(generatedObject(plan), 'services'), 'tun');
            expect(tun['name']).assertEqual(TUN_FD_PLACEHOLDER);
            expect(tun['mtu']).assertEqual(TUN_INTERFACE_MTU);
            expect(tun['tag']).assertEqual(TUN_INBOUND_TAG);
            expect(JSON.stringify(tun['ips'])).assertEqual('[{"ip":[192,18,0,1],"prefix":24}]');
            expect(JSON.stringify(tun['routes'])).assertEqual('[{"ip":[0,0,0,0],"prefix":0}]');
            expect(tun['enablePromiscuousMode'] === true).assertTrue();
            expect(tun['enableSpoofing'] === true).assertTrue();
            // 嗅探是"域名路由能不能生效"的前提，destinationOverride 少了哪一项都是行为变化。
            // "quic" 是刻意不在这里的：它会把 QUIC 目的地覆写成 SNI 域名，域名目的地的 UDP 进
            // wg-outbound 会撞上 v5.48.0 UDP 分支没有域名解析的 panic（详见 Generation.ets 的注释）。
            const sniffing = mapOf(tun, 'sniffingSettings');
            expect(sniffing['enabled'] === true).assertTrue();
            expect(JSON.stringify(sniffing['destinationOverride'])).assertEqual('["http","tls"]');
            expect(sniffing['metadataOnly'] === false).assertTrue();
        });

        it('adds_the_http_inbound_under_its_own_tag', TestType.FUNCTION, (): void => {
            const plan = assemble(connectionRoot(), emptyWg(), LaunchMode.FullVpn);
            const http = itemWithTag(arrayOf(generatedObject(plan), 'inbounds'), HTTP_INBOUND_TAG);
            expect(http['protocol']).assertEqual('http');
            expect(http['listen']).assertEqual('0.0.0.0');
            expect(http['port']).assertEqual(STATS_PORT);
        });

        it('points_the_geo_rules_at_the_packed_dat_files', TestType.FUNCTION, (): void => {
            const plan = assemble(connectionRoot(), emptyWg(), LaunchMode.FullVpn);
            const rules = rulesOf(plan);
            const geoDomain = rules[1].geoDomain;
            expect(geoDomain !== undefined).assertTrue();
            if (geoDomain !== undefined) {
                expect(geoDomain[0].code).assertEqual('cn');
                expect(geoDomain[0].filePath).assertEqual(GEOSITE_PATH);
            }
            const geoip = rules[2].geoip;
            expect(geoip !== undefined).assertTrue();
            if (geoip !== undefined) {
                expect(geoip[0].code).assertEqual('cn');
                expect(geoip[0].filePath).assertEqual(GEOIP_PATH);
            }
            // 这两条只作用于 TUN 进来的流量，且一律走 direct。
            expect(rules[1].inboundTag[0]).assertEqual(TUN_INBOUND_TAG);
            expect(rules[2].inboundTag[0]).assertEqual(TUN_INBOUND_TAG);
            expect(rules[1].tag).assertEqual(DIRECT_OUTBOUND_TAG);
            expect(rules[2].tag).assertEqual(DIRECT_OUTBOUND_TAG);
        });

        it('carries_every_wireguard_value_into_the_outbound', TestType.FUNCTION, (): void => {
            const plan = assemble(connectionRoot(),
                completeWg(['100.64.0.0/10', 'fe80::/64']), LaunchMode.WgOnly);
            const settings = mapOf(itemWithTag(arrayOf(generatedObject(plan), 'outbounds'),
                WG_OUTBOUND_TAG), 'settings');
            const device = mapOf(settings, 'wgDevice');
            expect(device['privateKey']).assertEqual('priv');
            expect(device['mtu']).assertEqual(1420);
            const peers = arrayOf(device, 'peers');
            expect(peers.length).assertEqual(1);
            const peer = peers[0] as Record<string, Object>;
            expect(peer['publicKey']).assertEqual('peer');
            expect(peer['endpoint']).assertEqual('wg.example:51820');
            expect(JSON.stringify(peer['allowedIps'])).assertEqual('["100.64.0.0/10","fe80::/64"]');
            expect(peer['persistentKeepaliveInterval']).assertEqual(25);

            const stack = mapOf(settings, 'stack');
            expect(stack['mtu']).assertEqual(1420);
            // 本机地址是按 /32 写进去的：改成别的掩码就是另一件事了。
            expect(JSON.stringify(stack['ips'])).assertEqual('[{"ipAddr":"100.64.0.1","prefix":32}]');
            expect(JSON.stringify(stack['routes']))
                .assertEqual('[{"ipAddr":"100.64.0.0","prefix":10},{"ipAddr":"fe80::","prefix":64}]');
            expect(stack['dualStackUdp'] === true).assertTrue();
            expect(settings['listenOnSystemNetwork'] === true).assertTrue();
            expect(settings['domainStrategy']).assertEqual('USE_IP');

            // 规则里那份 CIDR 与出站的是同一批：两边不一致就是流量进了出站却匹配不上规则。
            const rule = rulesOf(plan)[0];
            expect(rule.tag).assertEqual(WG_OUTBOUND_TAG);
            expect(rule.inboundTag[0]).assertEqual(TUN_INBOUND_TAG);
            const ruleGeoIp = rule.geoip;
            expect(ruleGeoIp !== undefined).assertTrue();
            if (ruleGeoIp !== undefined) {
                expect(JSON.stringify(ruleGeoIp[0].cidr))
                    .assertEqual('[{"ipAddr":"100.64.0.0","prefix":10},{"ipAddr":"fe80::","prefix":64}]');
            }
        });

        it('leaves_the_configuration_it_was_given_alone', TestType.FUNCTION, (): void => {
            // ConfigurationBuilder 深拷贝了输入（这个 SDK 里没有 structuredClone）。
            // 不拷贝的话，同一个连接连续启动两次会把上一条生成的入站/规则带进下一份。
            const input: ConfigRoot = JSON.parse(CONNECTION_JSON) as ConfigRoot;
            const before = JSON.stringify(input);
            assemble(input, emptyWg(), LaunchMode.FullVpn);
            expect(JSON.stringify(input)).assertEqual(before);
        });

        it('fills_in_the_sections_a_bare_connection_is_missing', TestType.FUNCTION, (): void => {
            // 用户手写的连接文件可以只有 outbounds：生成器要先把缺的三段补出来再往里加，
            // 否则就是 push of undefined 这种运行期错误。
            const bare = '{ "outbounds": [{"tag":"outbound","protocol":"vmess",' +
                '"settings":{"address":"h.example","port":443}}] }';
            const plan = assemble(JSON.parse(bare) as ConfigRoot, emptyWg(), LaunchMode.FullVpn);
            expect(plan.failure).assertUndefined();
            const config = generatedObject(plan);
            expect(arrayOf(config, 'inbounds').length).assertEqual(2);
            expect(mapOf(config, 'services') !== undefined).assertTrue();
            const router = mapOf(config, 'router');
            expect(router['domainStrategy']).assertEqual('IpIfNonMatch');
            expect(arrayOf(router, 'rule').length).assertEqual(3);
            expect(outboundTags(plan)).assertEqual(`${PROXY_OUTBOUND_TAG},${DIRECT_OUTBOUND_TAG}`);
        });
    });

    /** 跳过/折叠了什么都要进 notes：这些文案是"哪些取值只有真机验过"的唯一清单来源。 */
    describe('generatedNotesTest', () => {
        it('skips_the_outbound_when_any_wireguard_key_is_missing', TestType.FUNCTION, (): void => {
            // 四个条件是 OR，只测其中一个的话，去掉任意一条都照旧是绿的。
            for (const field of ['privateKey', 'peerPublicKey', 'peerEndpoint', 'localIp']) {
                const plan = assemble(connectionRoot(), wgWithout(field), LaunchMode.WgOnly);
                expect(outboundTags(plan).includes(WG_OUTBOUND_TAG))
                    .assertFalse();
                expect(plan.notes.length).assertEqual(1);
                expect(plan.notes[0]).assertEqual(`WireGuard 参数不完整，已跳过 ${WG_OUTBOUND_TAG}`);
            }
        });

        it('says_so_once_per_dropped_route_and_once_for_no_route', TestType.FUNCTION, (): void => {
            const plan = assemble(connectionRoot(), completeWg(['not-a-cidr']), LaunchMode.WgOnly);
            // 全部路由都不合法：先"忽略这一条"，再"没有可用路由，跳过出站"。少一句就是两个分支被并掉了。
            expect(plan.notes.length).assertEqual(2);
            expect(plan.notes[0]).assertEqual('路由 "not-a-cidr" 不是合法的 CIDR，已忽略');
            expect(plan.notes[1]).assertEqual(`没有可用的 WireGuard 路由，已跳过 ${WG_OUTBOUND_TAG}`);
            expect(outboundTags(plan).includes(WG_OUTBOUND_TAG)).assertFalse();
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

    /**
     * "自动连哪一条 / 用哪种模式"的决策。这一层是纯的，所以真值表能整张钉在这里；
     * 落盘的那一半在 core/config/StartupSettings.ets（它把枚举映射成 settings.json 里的小写串），
     * 那一段只是存取。这里的取值错了不会编译失败、也不会让 VPN 起不来——只会自动连错一条、
     * 或者用错一种模式，所以只能靠用例。
     */
    describe('autoConnectPolicyTest', () => {
        it('returns_nothing_to_connect_for_the_none_policy', TestType.FUNCTION, (): void => {
            // 两条 id 都给了也不连：None 的语义是"用户没要自动连"，
            // 而不是"两条都缺"。少这一条的话，把 None 与 Last 并成一个分支也照旧是绿的。
            expect(resolveAutoConnectId(AutoConnectPolicy.None, 'fixed-id', 'last-id'))
                .assertEqual('');
            expect(resolveAutoConnectId(AutoConnectPolicy.None, '', ''))
                .assertEqual('');
        });

        it('prefers_the_fixed_id_over_the_last_one', TestType.FUNCTION, (): void => {
            // 固定那条与上次那条不同的时候才看得出来：两条一样的话，写反了也测不出。
            expect(resolveAutoConnectId(AutoConnectPolicy.Fixed, 'fixed-id', 'last-id'))
                .assertEqual('fixed-id');
            expect(resolveAutoConnectId(AutoConnectPolicy.Last, 'fixed-id', 'last-id'))
                .assertEqual('last-id');
        });

        it('treats_an_empty_id_as_not_auto_connecting_whatever_the_policy', TestType.FUNCTION, (): void => {
            // Fixed 但用户还没选定固定那条、Last 但没有上次（首次启动/清过数据）：
            // 两者对调用方是同一件事——空串表示"这次不自动连"，由界面决定提不提示。
            // 这里同时钉住"不抛"：调用方是在冷启动路径上调它的。
            expect(resolveAutoConnectId(AutoConnectPolicy.Fixed, '', 'last-id'))
                .assertEqual('');
            expect(resolveAutoConnectId(AutoConnectPolicy.Fixed, '', ''))
                .assertEqual('');
            expect(resolveAutoConnectId(AutoConnectPolicy.Last, 'fixed-id', ''))
                .assertEqual('');
            expect(resolveAutoConnectId(AutoConnectPolicy.Last, '', ''))
                .assertEqual('');
        });

        it('falls_back_to_wg_only_when_following_last_and_nothing_was_remembered', TestType.FUNCTION, (): void => {
            // WgOnly 这个默认值必须与 pages/Home.ets 的 `@Local isFullVpn = false` 一致；
            // 两处不一致的表现是"没记住时自动启动的模式与手动点一次不一样"。
            expect(resolveLaunchMode(StartupModePreference.FollowLast, undefined))
                .assertEqual(LaunchMode.WgOnly);
            // 显式选死的时候不看上次：两个方向都要钉，只钉一个的话反过来也测不出。
            expect(resolveLaunchMode(StartupModePreference.WgOnly, LaunchMode.FullVpn))
                .assertEqual(LaunchMode.WgOnly);
            expect(resolveLaunchMode(StartupModePreference.Full, LaunchMode.WgOnly))
                .assertEqual(LaunchMode.FullVpn);
        });

        it('follows_the_last_mode_and_keeps_full_vpn_full_vpn', TestType.FUNCTION, (): void => {
            // FullVpn 的枚举值是 0：用 `||` 代替 `??` 的话它会被当成"没有值"，
            // 于是"上次是全局 VPN"这条最常用的记忆会悄悄退成 WgOnly。这条就是钉那个写法的。
            expect(resolveLaunchMode(StartupModePreference.FollowLast, LaunchMode.FullVpn))
                .assertEqual(LaunchMode.FullVpn);
            expect(resolveLaunchMode(StartupModePreference.FollowLast, LaunchMode.WgOnly))
                .assertEqual(LaunchMode.WgOnly);
        });

        it('hands_the_resolved_mode_to_the_same_generator_the_button_uses', TestType.FUNCTION, (): void => {
            // 决策与副作用的同源：resolveLaunchMode 出来的值直接进 assemble，
            // 出站顺序就得跟"手动选 FullVpn"那一次一样（direct 排在最后）。
            const mode = resolveLaunchMode(StartupModePreference.FollowLast, LaunchMode.FullVpn);
            expect(outboundTags(assemble(connectionRoot(), emptyWg(), mode)))
                .assertEqual(`${PROXY_OUTBOUND_TAG},${DIRECT_OUTBOUND_TAG}`);
        });
    });
}
