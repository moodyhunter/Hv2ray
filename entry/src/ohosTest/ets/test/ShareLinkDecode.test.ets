// SPDX-License-Identifier: GPL-3.0-or-later

/**
 * 分享链接解析的真机（Instrument）用例。
 *
 * 这里只测**必须**用设备的东西：运行时那个 base64（@kit.ArkTS 的 util）的行为。
 * 解析逻辑本身（分派、V5 映射、参数表、命名、notes）在 src/test/ShareLink.test.ets 里
 * 用注入的纯 JS codec 已经全量覆盖，不需要设备。
 *
 * 之所以单独留这个文件：ArkTS 的 Base64Helper 与常见实现有一个差别——输入不是 4 的整数倍时
 * 它不报错，而是把余下的字符直接截掉。这个坑只在真机上会撞到，之前就是这样把
 * `中文与+号/slash` 解成了 `中文与+号/slas`。
 */

import { describe, expect, it, TestType } from '@ohos/hypium';
import { ArkTsBase64Codec, decodeShareLink } from '../../../main/ets/core/sharelink/ShareLinkSupport';
import { createShareLinkImporters, decodeWithImporters } from '../../../main/ets/core/sharelink/ShareLinkRegistry';
import { IShareLinkDecodeResult } from '../../../main/ets/core/sharelink/ShareLinkIO';
import { JsonValue } from '../../../main/ets/core/config/ConfigDefs';

const UUID = '59f34e8c-f310-49b0-b240-11663e365601';
// Qv2ray TestParseVmess 的 v2 样本（remark 是中文，且带 alterId）
const VMESS_TCP = 'vmess://eyJ2IjoyLCJhZGQiOiI0Mi4yNTUuMjU1LjI1NCIsInBvcnQiOjExNDUxLCJpZCI6IjU5ZjM0ZThjLWYzMTAtNDli'
    + 'MC1iMjQwLTExNjYzZTM2NTYwMSIsImFpZCI6NCwibmV0IjoidGNwIiwicHMiOiLml6XmnKwgVklQ6IqC54K5NSIsInRscyI6Im5vbmUiLCJ0eXBlIjoibm9uZSJ9';
const VMESS_WS_TLS = 'vmess://eyJ2IjoyLCJhZGQiOiJoLmV4YW1wbGUuY29tIiwicG9ydCI6NDQzLCJpZCI6IjU5ZjM0ZThjLWYzMTAtNDli'
    + 'MC1iMjQwLTExNjYzZTM2NTYwMSIsImFpZCI6MCwibmV0Ijoid3MiLCJwcyI6Im5vZGUtd3MiLCJ0bHMiOiJ0bHMiLCJwYXRoIjoiL3lhYm8iLCJob3N0Ijoib3RoZXIuZXhhbXBsZS5jb20ifQ==';
const VMESS_V1_WS = 'vmess://eyJwcyI6Imdvb2QgYnllIHZtZXNzIHYxIiwiYWRkIjoibW90aGVyZnVja2VyLm5ldCIsInBvcnQiOiI4MDAzI'
    + 'iwiaWQiOiI0MDk4MDkzOS1mNmJkLTRiMTctYWQyNi1jMmFlZDJmMWIzZmMiLCJhaWQiOiIwIiwibmV0Ijoid3MiLCJ0eXBlIjoibm9uZSIsImhvc3QiOiIveWFib3Zpc3MiLCJ0bHMiOiIifQ==';
const SS_LEGACY = 'ss://YmYtY2ZiOnRlc3RAMTkyLjE2OC4xMDAuMTo4ODg4';
const SS_LEGACY_PADDED = 'ss://YmYtY2ZiOnRlc3RAMTkyLjE2OC4xLjE6ODM4OA==';

function settingsJson(result: IShareLinkDecodeResult): string {
    return JSON.stringify(result.connections[0].outbound.settings);
}

function asJson(value: JsonValue | JsonValue[] | undefined): string {
    return JSON.stringify(value ?? {});
}

/** 用真机 base64 建出来的注册表：整条链路都走运行时实现。 */
const runtimeImporters = createShareLinkImporters(new ArkTsBase64Codec());

export default function shareLinkDecodeTest() {
    describe('shareLinkRuntimeBase64Test', () => {
        it('decodes_without_losing_a_byte_when_padding_is_absent', TestType.FUNCTION, (): void => {
            const expected = '中文与+号/slash';
            // 三个变体必须解出同一个结果。第二、三个的裸长度不是 4 的整数倍：
            // decodeSync 对这种输入不报错而是截掉余数，所以"补 '=' 重试"的写法第一次就拿到短一字节的值。
            expect(new ArkTsBase64Codec().decode('5Lit5paH5LiOK+WPty9zbGFzaA==')).assertEqual(expected);
            expect(new ArkTsBase64Codec().decode('5Lit5paH5LiOK+WPty9zbGFzaA')).assertEqual(expected);
            expect(new ArkTsBase64Codec().decode('5Lit5paH5LiOK-WPty9zbGFzaA')).assertEqual(expected);
        });

        it('decodes_a_utf8_payload_that_needs_every_bit_of_padding', TestType.FUNCTION, (): void => {
            // 中文 remark 的 base64 长度正好是 4 的倍数，缺一个 '=' 就会短一个字节：
            // 这条断言专门盯"节点名最后一位丢失"这种看起来无害但其实改了名字的失败
            const result = decodeWithImporters(runtimeImporters, VMESS_TCP);
            expect(result.ok).assertTrue();
            expect(result.connections[0].name).assertEqual('日本 VIP节点5');
        });
    });

    describe('shareLinkRuntimeDecodeTest', () => {
        it('reads_a_vmess_link_with_alterId_and_reports_what_has_no_landing', TestType.FUNCTION, (): void => {
            const result = decodeShareLink(VMESS_TCP);
            expect(result.ok).assertTrue();
            expect(settingsJson(result)).assertEqual(`{"address":"42.255.255.254","port":11451,"uuid":"${UUID}"}`);
            // alterId 在 V5 里没有落点：必须回传 notes，而不是只写日志
            expect(result.notes.join(' ').includes('alterId')).assertTrue();
            expect(result.groupName).assertEqual('');
        });

        it('keeps_websocket_and_tls_parameters', TestType.FUNCTION, (): void => {
            const result = decodeShareLink(VMESS_WS_TLS);
            expect(result.ok).assertTrue();
            const stream = result.connections[0].outbound.streamSettings;
            expect(stream?.transport).assertEqual('ws');
            expect(asJson(stream?.transportSettings)).assertEqual('{"path":"/yabo","headers":{"Host":"other.example.com"}}');
            // 链接没给 sni 时回落到 host（与 Qv2ray 一致）
            expect(asJson(stream?.securitySettings)).assertEqual('{"serverName":"other.example.com"}');
        });

        it('upgrades_vmess_v1_where_host_holds_the_path', TestType.FUNCTION, (): void => {
            const result = decodeShareLink(VMESS_V1_WS);
            expect(result.ok).assertTrue();
            expect(result.connections[0].name).assertEqual('good bye vmess v1');
            const stream = result.connections[0].outbound.streamSettings;
            expect(stream?.transport).assertEqual('ws');
            expect(asJson(stream?.transportSettings)).assertEqual('{"path":"/yaboviss"}');
        });

        it('reads_ss_in_both_uri_shapes', TestType.FUNCTION, (): void => {
            const plain = decodeShareLink(SS_LEGACY);
            expect(plain.ok).assertTrue();
            expect(plain.connections.length).assertEqual(1);
            expect(settingsJson(plain)).assertEqual('{"address":"192.168.100.1","port":8888,"method":"bf-cfb","password":"test"}');

            const padded = decodeShareLink(SS_LEGACY_PADDED);
            expect(padded.ok).assertTrue();
            expect(padded.connections[0].outbound.settings['address']).assertEqual('192.168.1.1');
        });

        it('rejects_link_forms_the_v5_config_cannot_hold', TestType.FUNCTION, (): void => {
            const xtls = decodeShareLink('vless://b0dd64e4-0fbd-4038-9139-d1f32a68a0dc@qv2ray.net:3279?security=xtls#x');
            expect(xtls.ok).assertFalse();
            expect(xtls.reason.includes('xtls')).assertTrue();

            const sip003 = decodeShareLink('ss://YmYtY2ZiOnRlc3Q@192.168.100.1:8888/?plugin=obfs-local%3Bobfs%3Dhttp');
            expect(sip003.ok).assertFalse();

            const socksAuth = decodeShareLink('socks://user:pass@1.2.3.4:1080#socks1');
            expect(socksAuth.ok).assertFalse();
            expect(socksAuth.reason.includes('认证')).assertTrue();
        });

        it('writes_the_v5_tag_that_the_router_rules_point_at', TestType.FUNCTION, (): void => {
            // 出站 tag 必须和 Generation 里路由规则用的常量一致，否则是静默的路由错误
            const result = decodeShareLink(SS_LEGACY);
            expect(result.ok).assertTrue();
            expect(result.connections[0].outbound.tag).assertEqual('outbound');
            expect(result.connections[0].outbound.protocol).assertEqual('shadowsocks');
        });
    });
}