// SPDX-License-Identifier: GPL-3.0-or-later

/**
 * 分享链接解析的用例（纯逻辑，不依赖设备状态）。
 *
 * 这一层能纯跑起来的前提是 base64 由调用方注入：解析器只依赖 IBase64Codec，
 * 运行时用的是 @kit.ArkTS 的 util（见 ShareLinkSupport.ets），这里用下面的纯 JS 实现。
 * 真机侧的 base64 行为（尤其是"输入不是 4 的整数倍会被截断"）只能在
 * ShareLinkDecode.test.ets 里验证。
 *
 * 断言的是最容易出错的两处：分派判定（谁认领、哪些故意不认领）与
 * 链接参数 → 本工程 jsonv5 形状的映射（含"字段没有落点"必须回传 notes）。
 */

import { describe, expect, it, TestType } from '@ohos/hypium';
import {
    HEADER_TYPES,
    LinkNotes,
    StreamIntent,
    VLESS_PARAMS,
    VMESS_URL_PARAMS,
    applyLinkParams,
    buildStream,
    getParam,
    isSupportedTransport,
    isUuid,
    linkKind,
    nameOrFallback,
    normalizeTransport,
    parseLink,
    parseQuery,
    percentDecode,
    pickValue,
    requireEndpoint,
    resolveTransport,
    splitUuidAlterId,
} from '../../../main/ets/core/sharelink/LinkParsing';
import { IBase64Codec, IShareLinkDecodeResult } from '../../../main/ets/core/sharelink/ShareLinkIO';
import { createShareLinkImporters, decodeWithImporters } from '../../../main/ets/core/sharelink/ShareLinkRegistry';

// ---------------------------------------------------------------- 测试用的纯 JS base64

const ALPHABET = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';

function charCodeOf(value: string, index: number): number {
    return value.charCodeAt(index);
}

function encodeUtf8(value: string): number[] {
    const bytes: number[] = [];
    for (let i = 0; i < value.length; i++) {
        let code = charCodeOf(value, i);
        if (code >= 0xD800 && code <= 0xDBFF && i + 1 < value.length) {
            code = 0x10000 + ((code - 0xD800) << 10) + (charCodeOf(value, i + 1) - 0xDC00);
            i += 1;
        }
        if (code < 0x80) {
            bytes.push(code);
        } else if (code < 0x800) {
            bytes.push(0xC0 | (code >> 6), 0x80 | (code & 0x3F));
        } else if (code < 0x10000) {
            bytes.push(0xE0 | (code >> 12), 0x80 | ((code >> 6) & 0x3F), 0x80 | (code & 0x3F));
        } else {
            bytes.push(0xF0 | (code >> 18), 0x80 | ((code >> 12) & 0x3F), 0x80 | ((code >> 6) & 0x3F), 0x80 | (code & 0x3F));
        }
    }
    return bytes;
}

function decodeUtf8(bytes: number[]): string {
    let out = '';
    let i = 0;
    while (i < bytes.length) {
        const b1 = bytes[i];
        if (b1 < 0x80) {
            out += String.fromCharCode(b1);
            i += 1;
        } else if (b1 >= 0xC0 && b1 < 0xE0) {
            out += String.fromCharCode(((b1 & 0x1F) << 6) | (bytes[i + 1] & 0x3F));
            i += 2;
        } else if (b1 >= 0xE0 && b1 < 0xF0) {
            out += String.fromCharCode(((b1 & 0x0F) << 12) | ((bytes[i + 1] & 0x3F) << 6) | (bytes[i + 2] & 0x3F));
            i += 3;
        } else {
            const code = ((b1 & 0x07) << 18) | ((bytes[i + 1] & 0x3F) << 12) | ((bytes[i + 2] & 0x3F) << 6) | (bytes[i + 3] & 0x3F);
            const surrogate = code - 0x10000;
            out += String.fromCharCode(0xD800 + (surrogate >> 10), 0xDC00 + (surrogate & 0x3FF));
            i += 4;
        }
    }
    return out;
}

/**
 * 与运行时实现等价但不碰系统 API。注意刻意不模仿"缺 padding 就截断"那个坑——
 * 那是 @kit.ArkTS 特有的行为，由真机用例负责；这里要保证的是解析逻辑本身。
 */
class TestBase64Codec implements IBase64Codec {
    public decode(input: string): string | undefined {
        const std = input.replace(/-/g, '+').replace(/_/g, '/').replace(/=+$/, '');
        const bytes: number[] = [];
        for (let i = 0; i < std.length; i += 4) {
            let accumulator = 0;
            let bits = 0;
            for (let j = 0; j < 4 && i + j < std.length; j++) {
                const index = ALPHABET.indexOf(std.charAt(i + j));
                if (index < 0) {
                    return undefined;
                }
                accumulator = (accumulator << 6) | index;
                bits += 6;
            }
            for (let k = bits - 8; k >= 0; k -= 8) {
                bytes.push((accumulator >> k) & 0xFF);
            }
        }
        return decodeUtf8(bytes);
    }

    public encode(value: string): string {
        // 中文 remark 也要能造样本：先 UTF-8 再 base64，与运行时的输入一致
        const bytes: number[] = encodeUtf8(value);
        let out = '';
        for (let i = 0; i < bytes.length; i += 3) {
            const chunk = (bytes[i] << 16) | ((bytes[i + 1] ?? 0) << 8) | (bytes[i + 2] ?? 0);
            const take = Math.min(3, bytes.length - i);
            for (let j = 0; j <= take; j++) {
                out += ALPHABET.charAt((chunk >> (18 - j * 6)) & 0x3F);
            }
            for (let j = take + 1; j < 4; j++) {
                out += '=';
            }
        }
        return out;
    }
}

const codec = new TestBase64Codec();
const importers = createShareLinkImporters(codec);

function decode(link: string): IShareLinkDecodeResult {
    return decodeWithImporters(importers, link);
}

// ArkTS 不接受无声明的对象字面量（arkts-no-untyped-obj-literals），所以样本结构显式声明
interface IVmessFields {
    v?: number;
    add?: string;
    port?: number;
    id?: string;
    aid?: number;
    net?: string;
    ps?: string;
    tls?: string;
    type?: string;
    path?: string;
    host?: string;
    scy?: string;
    sni?: string;
    alpn?: string;
}

function vmessPayload(fields: IVmessFields): string {
    const json = JSON.stringify(fields);
    return 'vmess://' + codec.encode(json);
}

export default function shareLinkTest() {
    describe('shareLinkDispatchTest', () => {
        it('routes_each_prefix_to_exactly_one_importer', TestType.FUNCTION, (): void => {
            expect(linkKind('vmess://eyJ2IjoyfQ==')).assertEqual('vmess');
            expect(linkKind('vmess://ws:11111111-1111-1111-1111-111111111111-0@h.example:443')).assertEqual('vmess-url');
            expect(linkKind('vless://11111111-1111-1111-1111-111111111111@h.example:443')).assertEqual('vless');
            expect(linkKind('ss://YWVzLTI1Ni1nY206cHdAaA@h.example:443')).assertEqual('ss');
            expect(linkKind('ssd://eyJhaXJwb3J0IjoieCJ9')).assertEqual('ssd');
            expect(linkKind('socks://h.example:1080')).assertEqual('socks');
            expect(linkKind('http://h.example:8080')).assertEqual('http');
        });

        it('keeps_the_at_sign_rule_that_separates_the_two_vmess_forms', TestType.FUNCTION, (): void => {
            // base64 字母表里没有 '@'，带 '@' 的 vmess:// 只可能是 URL 形态（判据同 Qv2ray）
            expect(linkKind('vmess://eyJ2IjoyLCJhZGQiOiJoLmV4YW1wbGUifQ==')).assertEqual('vmess');
            expect(linkKind('vmess://ws+tls:11111111-1111-1111-1111-111111111111-0@h.example:443')).assertEqual('vmess-url');
        });

        it('does_not_let_the_node_name_change_the_dispatch', TestType.FUNCTION, (): void => {
            // 判定只看 authority + query：'#' 之后是名字，名字里出现 '@' 或 'plugin=' 不该改分派
            expect(linkKind('vmess://eyJ2IjoyfQ==#日本@机场')).assertEqual('vmess');
            expect(linkKind('ss://YmYtY2ZiOnRlc3Q@1.2.3.4:8888#my plugin=x')).assertEqual('ss');
            // 但真的 SIP003（?plugin= 在 query 里）仍然不认领
            expect(linkKind('ss://YmYtY2ZiOnRlc3Q@1.2.3.4:8888/?plugin=obfs-local%3Dhttp')).assertEqual('ss-sip003');
        });

        it('does_not_claim_subscription_urls', TestType.FUNCTION, (): void => {
            expect(linkKind('https://example.test/subscription')).assertEqual('other');
            expect(linkKind('vmess+ws://h.example:443')).assertEqual('other');
            expect(linkKind('not-a-link')).assertEqual('other');
        });

        it('ignores_case_and_surrounding_spaces_when_dispatching', TestType.FUNCTION, (): void => {
            expect(linkKind('  VMESS://eyJ2IjoyfQ==  ')).assertEqual('vmess');
            expect(linkKind('SS://cXc6cHc@h.example:443')).assertEqual('ss');
        });
    });

    describe('shareLinkUrlPartsTest', () => {
        it('splits_userinfo_host_port_query_and_remark', TestType.FUNCTION, (): void => {
            const parsed = parseLink('vless://11111111-1111-1111-1111-111111111111@h.example:8443?type=ws&path=%2Fyabo#node%20one');
            expect(parsed !== undefined).assertTrue();
            if (parsed === undefined) {
                return;
            }
            expect(parsed.scheme).assertEqual('vless');
            expect(parsed.userInfo).assertEqual('11111111-1111-1111-1111-111111111111');
            expect(parsed.host).assertEqual('h.example');
            expect(parsed.port).assertEqual(8443);
            expect(parsed.query).assertEqual('type=ws&path=%2Fyabo');
            expect(parsed.remark).assertEqual('node one');
        });

        it('handles_bracketed_ipv6_without_eating_the_port', TestType.FUNCTION, (): void => {
            const parsed = parseLink('vless://uuid-here@[::1]:443?security=tls');
            expect(parsed !== undefined).assertTrue();
            if (parsed === undefined) {
                return;
            }
            expect(parsed.host).assertEqual('::1');
            expect(parsed.port).assertEqual(443);
        });

        it('keeps_a_hash_sign_inside_the_remark', TestType.FUNCTION, (): void => {
            // fragment 从第一个 '#' 开始；Qv2ray 的 ss 解析用 lastIndexOf，那是它的 quirk
            const parsed = parseLink('ss://cXc6cHc@h.example:443#name#with#hash');
            if (parsed === undefined) {
                expect(parsed !== undefined).assertTrue();
                return;
            }
            expect(parsed.remark).assertEqual('name#with#hash');
            expect(parsed.host).assertEqual('h.example');
        });

        it('folds_out_of_range_ports_to_zero_and_rejects_missing_hosts', TestType.FUNCTION, (): void => {
            expect(parseLink('vless://uuid@:443') === undefined).assertTrue();
            const outOfRange = parseLink('ss://cXc6cHc@h.example:99999');
            if (outOfRange === undefined) {
                expect(outOfRange !== undefined).assertTrue();
                return;
            }
            expect(outOfRange.port).assertEqual(0);
            // 端口 0 一律按"没有可用端点"处理，不能让这种链接进配置
            const notes = new LinkNotes();
            const endpoint = requireEndpoint('h.example', outOfRange.port, (text: string): void => notes.add(text));
            expect(endpoint === undefined).assertTrue();
            expect(notes.asList().length).assertEqual(1);
        });

        it('skips_malformed_query_pairs_and_keeps_bad_percent_sequences', TestType.FUNCTION, (): void => {
            const params = parseQuery('path=/ok&novalue&type=ws&&=empty');
            expect(getParam(params, 'path', 'fallback')).assertEqual('/ok');
            expect(getParam(params, 'missing', 'fallback')).assertEqual('fallback');
            expect(percentDecode('%2Fpath')).assertEqual('/path');
            expect(percentDecode('100%valid')).assertEqual('100%valid');
        });
    });

    describe('shareLinkValueRulesTest', () => {
        it('accepts_values_in_any_case_and_reports_the_fold', TestType.FUNCTION, (): void => {
            // 真实链接里 "WS"/"TLS" 这类大写写法不少；严格区分大小写会把传输或 TLS 静默丢掉
            const notes = new LinkNotes();
            expect(pickValue('WS', ['ws', 'tcp'], '传输', notes)).assertEqual('ws');
            expect(pickValue('TLS', ['none', 'tls'], 'TLS', notes)).assertEqual('tls');
            expect(notes.isEmpty()).assertTrue();
            expect(pickValue('desync', HEADER_TYPES, '伪装头', notes)).assertEqual('none');
            expect(notes.asList().length).assertEqual(1);
            expect(notes.asList()[0].includes('desync')).assertTrue();
        });

        it('normalizes_aliases_before_any_validation', TestType.FUNCTION, (): void => {
            // 顺序反了 h2/mkcp 会被当成非法值折掉——那是之前真实存在过的 bug
            expect(normalizeTransport('h2')).assertEqual('http');
            expect(normalizeTransport('MKCP')).assertEqual('kcp');
            expect(isSupportedTransport('h2')).assertFalse();
            const notes = new LinkNotes();
            expect(resolveTransport('h2', notes)).assertEqual('http');
            expect(resolveTransport('nonsense', notes)).assertEqual('tcp');
            expect(notes.asList().length).assertEqual(1);
        });

        it('splits_uuid_and_alterId_without_truncating_the_uuid', TestType.FUNCTION, (): void => {
            // uuid 自己含 '-'。只按"最后一个 '-' 之后是不是纯数字"决定怎么切；
            // 省略 alterId 的链接（v2rayNG 会写 ws:<uuid>@host）不能把 uuid 的最后一组截掉。
            const sink = (text: string): void => { };
            const withAid = splitUuidAlterId('11111111-1111-1111-1111-111111111111-0', sink);
            if (withAid === undefined) {
                expect(withAid !== undefined).assertTrue();
                return;
            }
            expect(withAid.uuid).assertEqual('11111111-1111-1111-1111-111111111111');
            expect(withAid.alterId).assertEqual(0);

            const withoutAid = splitUuidAlterId('11111111-1111-1111-1111-111111111111', sink);
            if (withoutAid === undefined) {
                expect(withoutAid !== undefined).assertTrue();
                return;
            }
            expect(withoutAid.uuid).assertEqual('11111111-1111-1111-1111-111111111111');
            expect(withoutAid.alterId).assertEqual(0);

            const reasons: string[] = [];
            const broken = splitUuidAlterId('not-a-uuid-0', (text: string): void => {
                reasons.push(text);
            });
            expect(broken === undefined).assertTrue();
            expect(reasons.length).assertEqual(1);
            expect(isUuid('11111111-1111-1111-1111-111111111111')).assertTrue();
            expect(isUuid('11111111-1111-1111-1111')).assertFalse();
        });
    });

    describe('shareLinkTransportMappingTest', () => {
        it('maps_websocket_path_and_host_to_the_v5_shape', TestType.FUNCTION, (): void => {
            const intent = new StreamIntent();
            intent.transport = 'ws';
            intent.path = '/yabo';
            intent.host = 'h.example';
            const built = buildStream(intent);
            expect(built.stream.transport).assertEqual('ws');
            expect(JSON.stringify(built.stream.transportSettings)).assertEqual('{"path":"/yabo","headers":{"Host":"h.example"}}');
            expect(built.notes.length).assertEqual(0);
        });

        it('maps_quic_grpc_and_the_http_alias', TestType.FUNCTION, (): void => {
            const quic = new StreamIntent();
            quic.transport = 'quic';
            quic.quicSecurity = 'aes-128-gcm';
            quic.quicKey = 'keys';
            quic.headerType = 'srtp';
            const quicBuilt = buildStream(quic);
            expect(JSON.stringify(quicBuilt.stream.transportSettings)).assertEqual('{"security":"aes-128-gcm","key":"keys","header":{"type":"srtp"}}');
            // quic 的 V5 文档页面没有字段说明 → 必须带一条"要真机确认"
            expect(quicBuilt.notes.length).assertEqual(1);

            const grpc = new StreamIntent();
            grpc.transport = 'grpc';
            grpc.serviceName = 'FuckGFW';
            expect(JSON.stringify(buildStream(grpc).stream.transportSettings)).assertEqual('{"serviceName":"FuckGFW"}');

            // http(h2) 传输：v4 的 host 是数组，逗号分隔；V5 没有这个页面 → 带说明
            const http = new StreamIntent();
            http.transport = 'http';
            http.host = 'a.example,b.example';
            http.path = '/x';
            const httpBuilt = buildStream(http);
            expect(JSON.stringify(httpBuilt.stream.transportSettings)).assertEqual('{"path":"/x","host":["a.example","b.example"]}');
            expect(httpBuilt.notes.length).assertEqual(1);
        });

        it('never_invents_a_serviceName_for_grpc_without_path', TestType.FUNCTION, (): void => {
            // V5 里没有 serviceName:"/" 这种默认值；空就是不写
            const intent = new StreamIntent();
            intent.transport = 'grpc';
            intent.serviceName = '/';
            expect(JSON.stringify(buildStream(intent).stream.transportSettings)).assertEqual('{}');
        });

        it('writes_alpn_as_nextProtocol_and_keeps_allowInsecure_out', TestType.FUNCTION, (): void => {
            const intent = new StreamIntent();
            intent.transport = 'ws';
            intent.security = 'tls';
            intent.sni = 'sni.example';
            intent.alpn = ['h2', 'http/1.1'];
            // allowInsecure 是"链接里有但 V5 没有字段"，由参数表记进 notes
            applyLinkParams(parseQuery('path=%2Fyabo&allowInsecure=1'), VMESS_URL_PARAMS, intent);

            const built = buildStream(intent);
            expect(built.stream.security).assertEqual('tls');
            expect(JSON.stringify(built.stream.securitySettings)).assertEqual('{"serverName":"sni.example","nextProtocol":["h2","http/1.1"]}');
            // path 被参数表带进了 intent，最终落到 transportSettings
            expect(JSON.stringify(built.stream.transportSettings)).assertEqual('{"path":"/yabo"}');
            expect(built.notes.join(' ').includes('allowInsecure')).assertTrue();
        });

        it('keeps_tcp_empty_when_nothing_is_requested', TestType.FUNCTION, (): void => {
            const intent = new StreamIntent();
            intent.transport = 'tcp';
            intent.headerType = 'none';
            const built = buildStream(intent);
            expect(built.stream.security).assertEqual('none');
            expect(built.stream.securitySettings === undefined).assertTrue();
            expect(JSON.stringify(built.stream.transportSettings)).assertEqual('{}');
            expect(built.notes.length).assertEqual(0);
        });

        it('says_so_when_a_value_has_no_place_in_v5', TestType.FUNCTION, (): void => {
            // 参数表把"出现但没有落点"的键记成 notes，而不是静默忽略
            const intent = new StreamIntent();
            intent.transport = 'kcp';
            applyLinkParams(parseQuery('type=kcp&mode=multi&flow=xtls&seed=s3'), VLESS_PARAMS, intent);
            expect(intent.seed).assertEqual('s3');
            const built = buildStream(intent);
            expect(JSON.stringify(built.stream.transportSettings)).assertEqual('{"seed":"s3"}');
            const joined = built.notes.join(' | ');
            expect(joined.includes('mode')).assertTrue();
            expect(joined.includes('flow')).assertTrue();
            expect(joined.includes('encryption')).assertFalse();
        });
    });

    describe('shareLinkNamingTest', () => {
        it('prefers_the_remark_and_falls_back_to_a_readable_name', TestType.FUNCTION, (): void => {
            expect(nameOrFallback('  节点A  ', 'vmess', 'h.example', 443)).assertEqual('节点A');
            const generated = nameOrFallback('', 'vmess', 'h.example', 443);
            expect(generated.startsWith('vmess/h.example:443-')).assertTrue();
            expect(nameOrFallback('', 'ss', 'h.example', 1) === nameOrFallback('', 'ss', 'h.example', 1)).assertFalse();
        });
    });

    describe('shareLinkVmessTest', () => {
        it('reads_the_base64_form_into_flat_v5_settings', TestType.FUNCTION, (): void => {
            const result = decode(vmessPayload({
                v: 2, add: '42.255.255.254', port: 11451, id: '59f34e8c-f310-49b0-b240-11663e365601',
                aid: 4, net: 'tcp', ps: '日本 VIP节点5', tls: 'none', type: 'none'
            }));
            expect(result.ok).assertTrue();
            expect(result.connections.length).assertEqual(1);
            const conn = result.connections[0];
            expect(conn.name).assertEqual('日本 VIP节点5');
            // V5 的 VMess 出站只有 address/port/uuid：没有 vnext/users
            expect(JSON.stringify(conn.outbound.settings)).assertEqual('{"address":"42.255.255.254","port":11451,"uuid":"59f34e8c-f310-49b0-b240-11663e365601"}');
            expect(conn.outbound.tag).assertEqual('outbound');
            expect(conn.outbound.streamSettings?.transport).assertEqual('tcp');
            // alterId 没有落点，必须说明而不是静默丢
            expect(result.notes.join(' ').includes('alterId')).assertTrue();
        });

        it('keeps_websocket_and_tls_parameters_including_upper_case_values', TestType.FUNCTION, (): void => {
            const result = decode(vmessPayload({
                v: 2, add: 'h.example.com', port: 443, id: '59f34e8c-f310-49b0-b240-11663e365601',
                aid: 0, net: 'WS', path: '/yabo', host: 'other.example.com', tls: 'TLS', ps: 'node-ws'
            }));
            expect(result.ok).assertTrue();
            const stream = result.connections[0].outbound.streamSettings;
            expect(stream?.transport).assertEqual('ws');
            expect(JSON.stringify(stream?.transportSettings)).assertEqual('{"path":"/yabo","headers":{"Host":"other.example.com"}}');
            expect(stream?.security).assertEqual('tls');
            // 没给 sni 时回落到 host（与 Qv2ray 一致）
            expect(JSON.stringify(stream?.securitySettings)).assertEqual('{"serverName":"other.example.com"}');
        });

        it('normalizes_h2_before_validation', TestType.FUNCTION, (): void => {
            const result = decode(vmessPayload({
                v: 2, add: 'h.example.com', port: 443, id: '59f34e8c-f310-49b0-b240-11663e365601',
                aid: 0, net: 'h2', host: 'a.example,b.example', path: '/x', ps: 'node-h2'
            }));
            expect(result.ok).assertTrue();
            const stream = result.connections[0].outbound.streamSettings;
            expect(stream?.transport).assertEqual('http');
            expect(JSON.stringify(stream?.transportSettings)).assertEqual('{"path":"/x","host":["a.example","b.example"]}');
        });

        it('upgrades_vmess_v1_where_host_holds_the_path', TestType.FUNCTION, (): void => {
            const result = decode(vmessPayload({
                ps: 'good bye vmess v1', add: 'motherfucker.net', port: 8003,
                id: '40980939-f6bd-4b17-ad26-c2aed2f1b3fc', aid: 0, net: 'ws', type: 'none', host: '/yaboviss', tls: 'none'
            }));
            expect(result.ok).assertTrue();
            const stream = result.connections[0].outbound.streamSettings;
            expect(stream?.transport).assertEqual('ws');
            expect(JSON.stringify(stream?.transportSettings)).assertEqual('{"path":"/yaboviss"}');
        });

        it('refuses_garbage_and_incomplete_payloads', TestType.FUNCTION, (): void => {
            const garbage = decode('vmess://###not-base64###');
            expect(garbage.ok).assertFalse();
            expect(garbage.reason.length > 0).assertTrue();
            // 能解出 JSON 但缺 add/port/id：半截的节点不如明确拒绝
            expect(decode('vmess://eyJ2IjoyfQ==').ok).assertFalse();
        });

        it('keeps_a_link_that_carries_no_node_name', TestType.FUNCTION, (): void => {
            // 现实里的旧格式链接有相当一部分不写 ps：缺这个键既不该抛，也不该整条拒绝。
            // 名字按 nameOrFallback 造（对照上面带 ps 的那几条）。
            const result = decode(vmessPayload({
                v: 2, add: 'h.example', port: 443, id: '59f34e8c-f310-49b0-b240-11663e365601', aid: 0
            }));
            expect(result.ok).assertTrue();
            expect(result.connections.length).assertEqual(1);
            expect(result.connections[0].name.startsWith('vmess/h.example:443-')).assertTrue();
            // 缺 ps 不是 note 的内容：那是"某个取值没有落点"，缺一个可选键没什么要说明的
            expect(result.notes.length).assertEqual(0);
        });
    });

    describe('shareLinkVmessUrlTest', () => {
        it('reads_the_url_form', TestType.FUNCTION, (): void => {
            const result = decode('vmess://ws+tls:11111111-1111-1111-1111-111111111111-0@h.example.com:443'
                + '/?path=%2Fyabo&host=other.example.com&tlsServerName=sni.example.com#node-url');
            expect(result.ok).assertTrue();
            const conn = result.connections[0];
            expect(conn.name).assertEqual('node-url');
            expect(conn.outbound.settings['uuid']).assertEqual('11111111-1111-1111-1111-111111111111');
            const stream = conn.outbound.streamSettings;
            expect(stream?.transport).assertEqual('ws');
            expect(JSON.stringify(stream?.transportSettings)).assertEqual('{"path":"/yabo","headers":{"Host":"other.example.com"}}');
            expect(JSON.stringify(stream?.securitySettings)).assertEqual('{"serverName":"sni.example.com"}');
        });

        it('accepts_a_link_that_omits_alterId', TestType.FUNCTION, (): void => {
            const result = decode('vmess://ws:11111111-1111-1111-1111-111111111111@h.example.com:443#no-aid');
            expect(result.ok).assertTrue();
            // 截掉 uuid 最后一组是之前真实存在过的 bug
            expect(result.connections[0].outbound.settings['uuid']).assertEqual('11111111-1111-1111-1111-111111111111');
        });

        it('refuses_unreachable_parameters', TestType.FUNCTION, (): void => {
            expect(decode('vmess://nosuchtransport:11111111-1111-1111-1111-111111111111-0@h.example:443').ok).assertFalse();
            expect(decode('vmess://ws:not-a-uuid@h.example:443').ok).assertFalse();
            expect(decode('vmess://ws:11111111-1111-1111-1111-111111111111-0@h.example').ok).assertFalse();
        });
    });

    describe('shareLinkVlessTest', () => {
        it('maps_transport_security_and_service_name', TestType.FUNCTION, (): void => {
            const result = decode('vless://6d76fa31-8de2-40d4-8fee-6e61339c416f@qv2ray.net:123'
                + '?type=grpc&security=tls&serviceName=FuckGFW&mode=multi#node-grpc');
            expect(result.ok).assertTrue();
            const conn = result.connections[0];
            expect(conn.name).assertEqual('node-grpc');
            expect(conn.outbound.protocol).assertEqual('vless');
            expect(JSON.stringify(conn.outbound.settings)).assertEqual('{"address":"qv2ray.net","port":123,"uuid":"6d76fa31-8de2-40d4-8fee-6e61339c416f"}');
            const stream = conn.outbound.streamSettings;
            expect(stream?.transport).assertEqual('grpc');
            expect(JSON.stringify(stream?.transportSettings)).assertEqual('{"serviceName":"FuckGFW"}');
            // mode=multi 没有落点：能导入，但要说明
            expect(result.notes.join(' ').includes('mode')).assertTrue();
        });

        it('refuses_xtls_and_unknown_transports', TestType.FUNCTION, (): void => {
            // xtls/flow 属于 Xray 那一支，V2Fly 的 V5 里没有实现
            const xtls = decode('vless://b0dd64e4-0fbd-4038-9139-d1f32a68a0dc@qv2ray.net:3279?security=xtls#x');
            expect(xtls.ok).assertFalse();
            expect(xtls.reason.includes('xtls')).assertTrue();
            const badTransport = decode('vless://11111111-1111-1111-1111-111111111111@h.example:443?type=nosuch');
            expect(badTransport.ok).assertFalse();
        });

        it('handles_ipv6_and_missing_fields', TestType.FUNCTION, (): void => {
            const v6 = decode('vless://11111111-1111-1111-1111-111111111111@[::1]:443?type=ws');
            expect(v6.ok).assertTrue();
            expect(v6.connections[0].outbound.settings['address']).assertEqual('::1');
            expect(decode('vless://11111111-1111-1111-1111-111111111111@h.example').ok).assertFalse();
            expect(decode('vless://@h.example:443').ok).assertFalse();
        });
    });

    describe('shareLinkShadowsocksTest', () => {
        it('reads_the_legacy_whole_payload_form_with_and_without_padding', TestType.FUNCTION, (): void => {
            const plain = decode('ss://' + codec.encode('bf-cfb:test@192.168.100.1:8888'));
            expect(plain.ok).assertTrue();
            expect(JSON.stringify(plain.connections[0].outbound.settings))
                .assertEqual('{"address":"192.168.100.1","port":8888,"method":"bf-cfb","password":"test"}');
            expect(plain.connections[0].name.startsWith('shadowsocks/192.168.100.1:8888-')).assertTrue();

            const padded = decode('ss://' + codec.encode('bf-cfb:test@192.168.1.1:8388') + '=');
            expect(padded.ok).assertTrue();
            expect(padded.connections[0].outbound.settings['address']).assertEqual('192.168.1.1');
        });

        it('reads_sip002_and_uses_the_remark_as_name', TestType.FUNCTION, (): void => {
            const item = decode('ss://' + codec.encode('bf-cfb:test') + '@192.168.100.1:8888#example-server');
            expect(item.ok).assertTrue();
            expect(item.connections[0].name).assertEqual('example-server');
            expect(item.connections[0].outbound.settings['method']).assertEqual('bf-cfb');
        });

        it('splits_the_password_at_the_first_colon_only', TestType.FUNCTION, (): void => {
            // 密码里带 '@' 与 '#' 时，method 只按第一个 ':' 切，剩下的整体当密码
            const item = decode('ss://' + codec.encode('bf-cfb:p@ss#word@10.0.0.1:1') + '#na%20me');
            expect(item.ok).assertTrue();
            expect(item.connections[0].outbound.settings['password']).assertEqual('p@ss#word');
            expect(item.connections[0].outbound.settings['address']).assertEqual('10.0.0.1');
            expect(item.connections[0].name).assertEqual('na me');
        });

        it('does_not_claim_sip003_links', TestType.FUNCTION, (): void => {
            const item = decode('ss://YmYtY2ZiOnRlc3Q@192.168.100.1:8888/?plugin=obfs-local%3Bobfs%3Dhttp');
            expect(item.ok).assertFalse();
        });
    });

    describe('shareLinkSsdTest', () => {
        it('produces_one_connection_per_node_and_a_group_name', TestType.FUNCTION, (): void => {
            // 一条链接就是一个机场：多连接 + groupName，这是旧接口做不到的
            const doc = '{"airport":"Example 机场","port":443,"encryption":"aes-256-gcm","password":"pw",'
                + '"servers":[{"server":"n1.example","remarks":"node1","ratio":2},'
                + '{"server":"n2.example","port":8443}]}';
            const result = decode('ssd://' + codec.encode(doc));
            expect(result.ok).assertTrue();
            expect(result.groupName).assertEqual('Example 机场');
            expect(result.connections.length).assertEqual(2);
            expect(result.connections[0].name).assertEqual('Example 机场 - node1 (rate 2)');
            expect(JSON.stringify(result.connections[0].outbound.settings))
                .assertEqual('{"address":"n1.example","port":443,"method":"aes-256-gcm","password":"pw"}');
            // 缺 remarks 的节点用 address:port 命名，缺 port 的用全局值
            expect(result.connections[1].name).assertEqual('Example 机场 - n2.example:8443 (rate 1)');
        });

        it('refuses_documents_that_miss_required_fields', TestType.FUNCTION, (): void => {
            const missingAirport = decode('ssd://' + codec.encode('{"port":1,"encryption":"x","password":"y","servers":[]}'));
            expect(missingAirport.ok).assertFalse();
            const rc4 = decode('ssd://' + codec.encode('{"airport":"a","port":1,"encryption":"rc4-md5","password":"y","servers":[{"server":"h"}]}'));
            expect(rc4.ok).assertFalse();
            expect(rc4.reason.includes('rc4-md5')).assertTrue();
        });
    });

    describe('shareLinkProxyTest', () => {
        it('reads_socks_and_http_without_credentials', TestType.FUNCTION, (): void => {
            const socks = decode('socks://1.2.3.4:1080');
            expect(socks.ok).assertTrue();
            expect(JSON.stringify(socks.connections[0].outbound.settings)).assertEqual('{"address":"1.2.3.4","port":1080}');
            // 这些协议没有传输层，不该凭空造一个 streamSettings
            expect(socks.connections[0].outbound.streamSettings === undefined).assertTrue();

            const http = decode('http://1.2.3.4:8080#proxy1');
            expect(http.ok).assertTrue();
            expect(http.connections[0].name).assertEqual('proxy1');
            expect(http.connections[0].outbound.protocol).assertEqual('http');
        });

        it('refines_a_clear_reason_for_links_it_cannot_write', TestType.FUNCTION, (): void => {
            // V2Fly 的 V5 里 socks/http 出站没有认证字段：与其得到一个连不上的节点，不如说明为什么不导入
            const withCredentials = decode('socks://user:pass@1.2.3.4:1080#socks1');
            expect(withCredentials.ok).assertFalse();
            expect(withCredentials.reason.includes('认证')).assertTrue();
        });
    });

    describe('shareLinkRegistryTest', () => {
        it('registers_one_importer_per_supported_link_form', TestType.FUNCTION, (): void => {
            const names: string[] = [];
            for (const importer of importers) {
                names.push(importer.name);
            }
            // 这份清单就是"支持哪些分享链接"的真相来源，加协议必须同时改测试
            expect(JSON.stringify(names)).assertEqual('["vmess","vmess-url","vless","shadowsocks","ssd","socks","http"]');
        });

        it('hands_back_a_reason_when_nothing_claims_the_link', TestType.FUNCTION, (): void => {
            const result = decode('trojan://pw@h.example:443');
            expect(result.ok).assertFalse();
            expect(result.reason.includes('没有解析器认领')).assertTrue();
        });
    });
}