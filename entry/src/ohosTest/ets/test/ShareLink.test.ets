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
    buildOutbound,
    buildStream,
    getParam,
    hasParam,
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
    transportCaveat,
} from '../../../main/ets/core/sharelink/LinkParsing';
import { IBase64Codec, IShareLinkDecodeResult } from '../../../main/ets/core/sharelink/ShareLinkIO';
import { JsonValue } from '../../../main/ets/core/config/ConfigDefs';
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
    // 有些链接把这个键写成 alterId（VMess.ets 的 recordFieldsWithoutLanding 两种都认）
    alterId?: number;
    net?: string;
    ps?: string;
    tls?: string;
    type?: string;
    path?: string;
    host?: string;
    scy?: string;
    sni?: string;
    alpn?: string;
    fp?: string;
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

        it('keeps_a_pair_with_an_empty_value_and_ignores_one_without_a_name', TestType.FUNCTION, (): void => {
            // parseQuery 的判据是 'eq <= 0 就跳过'（LinkParsing.ets:146）：
            // "path=" 这种显式空值要保留，因为 applyLinkParams 只按"键在不在"决定要不要写。
            const params = parseQuery('novalue&=empty&path=&type=ws');
            expect(params.size).assertEqual(2);
            expect(hasParam(params, 'path')).assertTrue();
            expect(getParam(params, 'path', 'fallback')).assertEqual('');
            expect(getParam(params, 'novalue', 'fallback')).assertEqual('fallback');
            expect(getParam(params, '', 'fallback')).assertEqual('fallback');
            expect(parseQuery('').size).assertEqual(0);

            // percentDecode 只有 decodeURIComponent：'+' 不是空格（那是表单编码的规矩），
            // 坏序列整段原样取用；中文要按 UTF-8 的百分号序列还原，节点名多半就是这样写的。
            expect(percentDecode('%2Fa+b')).assertEqual('/a+b');
            expect(percentDecode('%E4%B8%AD%E6%96%87')).assertEqual('中文');
            expect(percentDecode('bad%ZZseq')).assertEqual('bad%ZZseq');
            expect(percentDecode('%2')).assertEqual('%2');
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

        it('says_so_when_only_tcp_has_to_guess_its_header_field', TestType.FUNCTION, (): void => {
            // buildStream:513-517：V5 的 tcp 页面只文档化了 acceptProxyProtocol，
            // 伪装头是按 v4 写的，必须点名为"要真机确认"；kcp 的 header 有自己的页面，不点名。
            const intent = new StreamIntent();
            intent.transport = 'tcp';
            intent.headerType = 'srtp';
            const built = buildStream(intent);
            expect(JSON.stringify(built.stream.transportSettings)).assertEqual('{"header":{"type":"srtp"}}');
            expect(built.notes.length).assertEqual(1);
            expect(built.notes[0])
                .assertEqual('V5 文档没有 tcp 伪装头这个字段，按 v4 写法给出，需要在真机确认');

            // 对照：kcp 的 header 是文档化字段，同一个 headerType 不该带出这句话
            const kcp = new StreamIntent();
            kcp.transport = 'kcp';
            kcp.headerType = 'srtp';
            expect(JSON.stringify(buildStream(kcp).stream.transportSettings)).assertEqual('{"header":{"type":"srtp"}}');
            expect(buildStream(kcp).notes.length).assertEqual(0);
        });

        it('separates_the_two_kinds_of_missing_documentation', TestType.FUNCTION, (): void => {
            // transportCaveat（:352-366）的取值就是 TRANSPORT_SPECS 里的 status：
            // "有页面但没有字段说明"和"根本没有页面"是两句话，不能混成一条。
            expect(transportCaveat('ws') === undefined).assertTrue();
            expect(transportCaveat('tcp') === undefined).assertTrue();
            expect(transportCaveat('grpc') === undefined).assertTrue();
            expect(transportCaveat('quic'))
                .assertEqual('传输 "quic" 的 V5 文档页面没有字段说明，取值需要真机确认');
            expect(transportCaveat('http'))
                .assertEqual('传输 "http" 在 V2Fly 的 V5 文档里没有页面，字段沿用 v4 写法，需要在真机确认');
            // 表里没有的名字不给说明：那种取值在 resolveTransport 就被折成 tcp 了
            expect(transportCaveat('nosuchtransport') === undefined).assertTrue();
        });

        it('adds_a_transport_caveat_only_once', TestType.FUNCTION, (): void => {
            // buildStream:545 的 includes 判断不是多余的：解析器完全可能已经带过同一条说明
            const intent = new StreamIntent();
            intent.transport = 'quic';
            const caveat = transportCaveat('quic');
            if (caveat === undefined) {
                expect(caveat !== undefined).assertTrue();
                return;
            }
            intent.notes.add(caveat);
            const built = buildStream(intent);
            let hits = 0;
            for (const note of built.notes) {
                if (note === caveat) {
                    hits += 1;
                }
            }
            expect(built.notes.length).assertEqual(1);
            expect(hits).assertEqual(1);
        });

        it('leaves_the_defaults_the_parser_set_on_its_own', TestType.FUNCTION, (): void => {
            // applyLinkParams 只在键存在时写入（:373 的注释、:391 起的 hasParam 判断）。
            // 解析器自己设的默认值——旧格式的 path="/"（VMess.ets:85）、sni 回落到 host
            // （VMess.ets:103-108）——不能被一张没有这个键的 query 抹掉。
            const intent = new StreamIntent();
            intent.transport = 'ws';
            intent.path = '/';
            intent.sni = 'host-fallback.example';
            applyLinkParams(parseQuery('type=none&host=h.example'), VMESS_URL_PARAMS, intent);
            expect(intent.path).assertEqual('/');
            expect(intent.sni).assertEqual('host-fallback.example');
            // 键真在 query 里才写：这条是 host，覆盖了 intent 上本来为空的槽
            expect(intent.host).assertEqual('h.example');

            // 边界反过来也成立：显式给了空值时按空处理，默认值就此被清掉
            const cleared = new StreamIntent();
            cleared.path = '/';
            applyLinkParams(parseQuery('path='), VLESS_PARAMS, cleared);
            expect(cleared.path).assertEqual('');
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

        it('reuses_host_and_path_for_kcp_quic_and_grpc', TestType.FUNCTION, (): void => {
            // VMess.ets:92-99：旧格式没有 quic/grpc 专用字段，host 与 path 按传输复用。
            // kcp 的 path 在 V5 里没有落点（buildStream 的 kcp 分支只认 seed/header），所以不出现。
            const kcp = decode(vmessPayload({
                v: 2, add: 'h.example', port: 443, id: '59f34e8c-f310-49b0-b240-11663e365601',
                net: 'kcp', type: 'srtp', path: '/ignored', ps: 'node-kcp'
            }));
            expect(kcp.ok).assertTrue();
            expect(kcp.connections[0].outbound.streamSettings?.transport).assertEqual('kcp');
            expect(JSON.stringify(kcp.connections[0].outbound.streamSettings?.transportSettings))
                .assertEqual('{"header":{"type":"srtp"}}');

            // quic：host 是 security、path 是 key
            const quic = decode(vmessPayload({
                v: 2, add: 'h.example', port: 443, id: '59f34e8c-f310-49b0-b240-11663e365601',
                net: 'quic', host: 'password', path: 'keyval', ps: 'node-quic'
            }));
            expect(quic.ok).assertTrue();
            expect(JSON.stringify(quic.connections[0].outbound.streamSettings?.transportSettings))
                .assertEqual('{"security":"password","key":"keyval"}');
            expect(quic.notes.length).assertEqual(1);
            expect(quic.notes[0].includes('quic')).assertTrue();

            // 缺省值按传输而定（VMess.ets:84-85）：quic 的 key 是空串，不写成 "/"
            const quicDefaults = decode(vmessPayload({
                v: 2, add: 'h.example', port: 443, id: '59f34e8c-f310-49b0-b240-11663e365601',
                net: 'quic', ps: 'node-quic-default'
            }));
            expect(JSON.stringify(quicDefaults.connections[0].outbound.streamSettings?.transportSettings))
                .assertEqual('{}');

            // grpc：path 就是 serviceName；没给 path 时默认是 "/"，而 V5 里没有这个默认值
            const grpc = decode(vmessPayload({
                v: 2, add: 'h.example', port: 443, id: '59f34e8c-f310-49b0-b240-11663e365601',
                net: 'grpc', path: 'FuckGFW', ps: 'node-grpc'
            }));
            expect(JSON.stringify(grpc.connections[0].outbound.streamSettings?.transportSettings))
                .assertEqual('{"serviceName":"FuckGFW"}');
            const grpcDefault = decode(vmessPayload({
                v: 2, add: 'h.example', port: 443, id: '59f34e8c-f310-49b0-b240-11663e365601',
                net: 'grpc', ps: 'node-grpc-default'
            }));
            expect(JSON.stringify(grpcDefault.connections[0].outbound.streamSettings?.transportSettings))
                .assertEqual('{}');
        });

        it('reports_alterId_whichever_key_the_link_used', TestType.FUNCTION, (): void => {
            // recordFieldsWithoutLanding（VMess.ets:138）把 aid 与 alterId 当同一个东西；
            // 0 是默认值，为它写一条说明只会让列表更吵。
            const alias = decode(vmessPayload({
                v: 2, add: 'h.example', port: 443, id: '59f34e8c-f310-49b0-b240-11663e365601',
                alterId: 7, ps: 'node-alias'
            }));
            expect(alias.ok).assertTrue();
            expect(alias.notes.length).assertEqual(1);
            expect(alias.notes[0].includes('alterId')).assertTrue();

            const zero = decode(vmessPayload({
                v: 2, add: 'h.example', port: 443, id: '59f34e8c-f310-49b0-b240-11663e365601',
                aid: 0, ps: 'node-aid-zero'
            }));
            expect(zero.ok).assertTrue();
            expect(zero.notes.length).assertEqual(0);
        });

        it('refuses_a_payload_without_an_id', TestType.FUNCTION, (): void => {
            // VMess.ets:75-77。注意端点校验在前（:68），所以样本要给全 add/port；
            // 两段都缺时先说端点，不让用户去猜是哪一段缺了。
            const missing = decode(vmessPayload({
                v: 2, add: 'h.example', port: 443, aid: 0, ps: 'node-no-id'
            }));
            expect(missing.ok).assertFalse();
            expect(missing.reason).assertEqual('vmess 链接缺少用户 ID');

            const noHost = decode(vmessPayload({ v: 2, id: '59f34e8c-f310-49b0-b240-11663e365601', ps: 'node-no-host' }));
            expect(noHost.ok).assertFalse();
            expect(noHost.reason).assertEqual('链接缺少服务器地址');
        });

        it('keeps_a_non_standard_user_id_as_given_and_says_so', TestType.FUNCTION, (): void => {
            // VMess.ets:78-80：旧格式对脏值兜底，非标准 UUID 现实里就有（大写、带空格、短 ID），
            // 按原样写进配置比整条拒绝更可能连上，但要说明。
            const odd = decode(vmessPayload({
                v: 2, add: 'h.example', port: 443, id: 'not-a-uuid', aid: 0, ps: 'node-odd-id'
            }));
            expect(odd.ok).assertTrue();
            expect(odd.connections[0].outbound.settings['uuid']).assertEqual('not-a-uuid');
            expect(odd.notes.length).assertEqual(1);
            expect(odd.notes[0].includes('不是标准 UUID')).assertTrue();
        });

        it('says_so_for_every_cipher_and_fingerprint_value_with_no_landing', TestType.FUNCTION, (): void => {
            // V5 的 VMess 出站只有 address/port/uuid：scy 与 fp 都没有落点。
            // 白名单里的值说"没有落点"，不在白名单的说"不支持"——两句话不一样，
            // 用户据此决定是换节点还是换客户端。'auto' 是默认值，一句都不该发。
            const bad = decode(vmessPayload({
                v: 2, add: 'h.example', port: 443, id: '59f34e8c-f310-49b0-b240-11663e365601',
                scy: 'rc4-md5', fp: 'chrome'
            }));
            expect(bad.ok).assertTrue();
            expect(bad.notes.length).assertEqual(2);
            expect(bad.notes[0]).assertEqual('加密方式 "rc4-md5" 不被支持，V5 里没有对应字段');
            expect(bad.notes[1]).assertEqual('链接里的 fp（指纹）属于 Xray 分支，V2Fly 的 V5 没有落点，已忽略');

            const listed = decode(vmessPayload({
                v: 2, add: 'h.example', port: 443, id: '59f34e8c-f310-49b0-b240-11663e365601',
                scy: 'chacha20-poly1305'
            }));
            expect(listed.notes.length).assertEqual(1);
            expect(listed.notes[0]).assertEqual('链接里的 scy 在 V5 的 VMess 出站里没有落点，已忽略');

            const auto = decode(vmessPayload({
                v: 2, add: 'h.example', port: 443, id: '59f34e8c-f310-49b0-b240-11663e365601', scy: 'auto'
            }));
            expect(auto.notes.length).assertEqual(0);
            // 上面三条都没写 ps：现实里的旧格式链接常缺这个键。缺它不能把整次导入抛掉，
            // 按 nameOrFallback 造一个可辨认的名字（对照同文件里带 ps 的那几条）。
            expect(bad.connections[0].name.length > 0).assertTrue();
            expect(auto.connections[0].name.length > 0).assertTrue();
        });
    });

    /** 每条被接受的链接最后都落到 buildOutbound 那个形状上——它是与 ConfigTags 的接缝。 */
    describe('shareLinkOutboundSkeletonTest', () => {
        it('builds_every_outbound_with_the_proxy_tag_and_a_wildcard_send_through', TestType.FUNCTION, (): void => {
            const settings: Record<string, JsonValue> = {
                'address': 'h.example', 'port': 443, 'uuid': '59f34e8c-f310-49b0-b240-11663e365601'
            };
            const outbound = buildOutbound('vmess', settings);
            // 这里按字面量钉 tag：它必须等于 ConfigTags.PROXY_OUTBOUND_TAG，
            // 而路由规则用的就是那个常量——两边各改一半，这里就会红。
            expect(outbound.protocol).assertEqual('vmess');
            expect(outbound.tag).assertEqual('outbound');
            // sendThrough 决定这条出站从哪个接口出去；删掉它是行为变化，类型检查抓不到。
            expect(outbound.sendThrough).assertEqual('0.0.0.0');
            expect(outbound.streamSettings === undefined).assertTrue();

            const intent = new StreamIntent();
            intent.transport = 'ws';
            intent.path = '/p';
            const streamed = buildOutbound('vless', settings, buildStream(intent).stream);
            expect(streamed.streamSettings !== undefined).assertTrue();
            expect(streamed.streamSettings?.transport).assertEqual('ws');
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

        it('reads_the_security_query_key_as_quic_security_and_nowhere_else', TestType.FUNCTION, (): void => {
            // 钉现状，不是认可：VMESS_URL_PARAMS 里没有 security 这一项，'security' 这个名字是给
            // quicSecurity 用的（LinkParsing.ets:454）。所以 ws 链接上的 ?security=tls 既不启用 TLS、
            // 也不像 allowInsecure 那样被记一笔——URL 形态要说 TLS 只能写进凭据段（vmess://ws+tls:…）。
            const ws = decode('vmess://ws:11111111-1111-1111-1111-111111111111-0@h.example:443?security=tls');
            expect(ws.ok).assertTrue();
            expect(ws.connections[0].outbound.streamSettings?.security).assertEqual('none');
            expect(ws.connections[0].outbound.streamSettings?.securitySettings === undefined).assertTrue();
            expect(ws.notes.length).assertEqual(0);

            // 同一个键在 quic 上才是它本来的意思：security/key 就是 quic 的参数名
            const quic = decode('vmess://quic:11111111-1111-1111-1111-111111111111-0@h.example:443?security=password&key=k1');
            expect(quic.ok).assertTrue();
            const quicStream = quic.connections[0].outbound.streamSettings;
            expect(quicStream?.transport).assertEqual('quic');
            expect(JSON.stringify(quicStream?.transportSettings)).assertEqual('{"security":"password","key":"k1"}');
            expect(quic.notes.length).assertEqual(1);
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

        it('refuses_the_whole_link_for_reality_too', TestType.FUNCTION, (): void => {
            // VLESS.ets:64-67 的判据是"security 既不是 none 也不是 tls"，不是按名字点名 xtls：
            // reality（以及 sngs 之类）走的是同一条拒绝，原因里要带上链接里给的那个取值。
            const reality = decode('vless://b0dd64e4-0fbd-4038-9139-d1f32a68a0dc@qv2ray.net:3279'
                + '?security=reality&pbk=SECRETKEY&sid=deadbeef&fp=chrome');
            expect(reality.ok).assertFalse();
            expect(reality.reason)
                .assertEqual('vless 链接要求的传输安全 "reality" 在 V2Fly 的 V5 里没有实现');
            expect(reality.connections.length).assertEqual(0);
            expect(reality.notes.length).assertEqual(0);
        });

        it('drops_the_reality_parameters_without_a_word_for_now', TestType.FUNCTION, (): void => {
            // 钉现状，不是认可：pbk/sid/fp/serverName/fingerprint 既不在 VLESS_PARAMS 的映射里，
            // 也不在 unsupportedKeys（只有 mode/flow/encryption/reality 四个）里，
            // 所以这条链接会带一个"少了 Reality 参数"的节点进配置，而 notes 是空的。
            const result = decode('vless://b0dd64e4-0fbd-4038-9139-d1f32a68a0dc@qv2ray.net:3279'
                + '?type=ws&path=%2Fp&security=tls&pbk=SECRETKEY&sid=deadbeef&fp=chrome'
                + '&serverName=real.example&fingerprint=chrome');
            expect(result.ok).assertTrue();
            const stream = result.connections[0].outbound.streamSettings;
            expect(stream?.transport).assertEqual('ws');
            expect(stream?.security).assertEqual('tls');
            expect(stream?.securitySettings === undefined).assertTrue();
            expect(result.notes.length).assertEqual(0);

            // 对照：写在表里的那个键就会被说明——差别只在表，不在解析器
            const encryption = decode('vless://b0dd64e4-0fbd-4038-9139-d1f32a68a0dc@qv2ray.net:3279'
                + '?security=tls&encryption=none');
            expect(encryption.ok).assertTrue();
            expect(encryption.notes.length).assertEqual(1);
            expect(encryption.notes[0].includes('encryption')).assertTrue();
        });

        it('maps_sni_and_alpn_into_the_v5_securitySettings', TestType.FUNCTION, (): void => {
            // VLESS_PARAMS 有 sni/alpn（LinkParsing.ets:443-444），落点是 streamSettings.securitySettings
            // 的 serverName 与 nextProtocol（:533-542）；alpn 按逗号切成数组。
            const result = decode('vless://b0dd64e4-0fbd-4038-9139-d1f32a68a0dc@qv2ray.net:3279'
                + '?type=ws&path=%2Fp&security=tls&sni=sni.example&alpn=h3,h2');
            expect(result.ok).assertTrue();
            const stream = result.connections[0].outbound.streamSettings;
            expect(JSON.stringify(stream?.transportSettings)).assertEqual('{"path":"/p"}');
            expect(JSON.stringify(stream?.securitySettings))
                .assertEqual('{"serverName":"sni.example","nextProtocol":["h3","h2"]}');
            expect(result.notes.length).assertEqual(0);

            // 现状：没有 security=tls 时这一整段都不写，sni/alpn 静默丢掉也不说明（:534）
            const noTls = decode('vless://b0dd64e4-0fbd-4038-9139-d1f32a68a0dc@qv2ray.net:3279'
                + '?type=ws&sni=sni.example&alpn=h3');
            expect(noTls.ok).assertTrue();
            expect(noTls.connections[0].outbound.streamSettings?.security).assertEqual('none');
            expect(noTls.connections[0].outbound.streamSettings?.securitySettings === undefined).assertTrue();
            expect(noTls.notes.length).assertEqual(0);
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

        it('refuses_a_payload_that_is_missing_half_its_structure', TestType.FUNCTION, (): void => {
            // Shadowsocks.ets:51-54 与 :96-116：两种写法都要求 method:password 与 host:port 两段齐全，
            // 缺哪一段都是同一个原因——半截的凭据段比"这节点连不上"更难查。
            const structure = 'ss 链接的载荷结构不对（method:password 与 host:port 都必需）';
            // 旧式：解出来的载荷里没有 ':'
            const noColon = decode('ss://' + codec.encode('bf-cfb'));
            expect(noColon.ok).assertFalse();
            expect(noColon.reason).assertEqual(structure);
            // 旧式：有 method:password，但没有 '@host:port'
            expect(decode('ss://' + codec.encode('bf-cfb:password')).reason).assertEqual(structure);
            // 旧式：host 后面没有 ':<port>'
            expect(decode('ss://' + codec.encode('bf-cfb:pw@h.example')).reason).assertEqual(structure);
            // SIP002：'@' 之外都齐了，但凭据段里没有 ':'
            expect(decode('ss://' + codec.encode('methodpassword') + '@h.example:8388').reason).assertEqual(structure);

            // 端口写了但不是数字：那是端点校验报的，不是"结构不对"
            const badPort = decode('ss://' + codec.encode('bf-cfb:pw@h.example:abc'));
            expect(badPort.ok).assertFalse();
            expect(badPort.reason).assertEqual('链接缺少或超出了合法端口范围');
        });

        it('refuses_a_payload_without_a_method', TestType.FUNCTION, (): void => {
            // :59-61：method 为空（':' 在开头）是另一件事，原因不能混进"结构不对"
            const legacy = decode('ss://' + codec.encode(':pw@h.example:8388'));
            expect(legacy.ok).assertFalse();
            expect(legacy.reason).assertEqual('ss 链接缺少加密方法');
            const sip002 = decode('ss://' + codec.encode(':pw') + '@h.example:8388');
            expect(sip002.ok).assertFalse();
            expect(sip002.reason).assertEqual('ss 链接缺少加密方法');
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

        it('skips_broken_server_entries_and_reuses_the_shared_values', TestType.FUNCTION, (): void => {
            // SSD.ets:74-103 的强度是刻意的：根对象严格（上面那条用例），单个 server 宽松——
            // 坏项跳过并记一句，局部 port 非法回落全局 port，ratio 解不出来就当 1。
            const doc = '{"airport":"Example","port":443,"encryption":"aes-256-gcm","password":"pw","servers":['
                + '"not-an-object",{"port":443,"remarks":"no address"},'
                + '{"server":"ok.example","port":0,"ratio":"2.5"},'
                + '{"server":"bad.example","port":"nope","ratio":"abc"}]}';
            const result = decode('ssd://' + codec.encode(doc));
            expect(result.ok).assertTrue();
            expect(result.connections.length).assertEqual(2);
            // port 为 0 与不是数字都回落到全局 443；ratio 是字符串时按 parseFloat，解不出就是 1
            expect(result.connections[0].name).assertEqual('Example - ok.example:443 (rate 2.5)');
            expect(JSON.stringify(result.connections[0].outbound.settings))
                .assertEqual('{"address":"ok.example","port":443,"method":"aes-256-gcm","password":"pw"}');
            expect(result.connections[1].name).assertEqual('Example - bad.example:443 (rate 1)');
            expect(result.notes.join('；'))
                .assertEqual('跳过了一个不是对象的 server 项；跳过了一个缺少 server 地址的节点');
        });

        it('sums_up_the_skips_when_no_server_entry_survives', TestType.FUNCTION, (): void => {
            // :105-107：一个都不剩时不是"空成功"，原因里要带上刚才跳过了什么。
            // null 也要单独挡：typeof null === 'object'（:75）。
            const none = decode('ssd://' + codec.encode('{"airport":"Example","port":443,'
                + '"encryption":"aes-256-gcm","password":"pw","servers":[null,{"remarks":"x"}]}'));
            expect(none.ok).assertFalse();
            expect(none.reason).assertEqual('ssd 链接里没有任何可用节点（跳过了一个不是对象的 server 项；'
                + '跳过了一个缺少 server 地址的节点）');
            // servers 根本不是数组属于根对象不合格（:69-71），跟"数组里没有可用项"不是一回事
            const notArray = decode('ssd://' + codec.encode('{"airport":"a","port":443,'
                + '"encryption":"x","password":"p","servers":"nope"}'));
            expect(notArray.ok).assertFalse();
            expect(notArray.reason).assertEqual('ssd 链接缺少 servers 数组');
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

        it('keeps_the_reason_of_the_parser_that_claimed_the_link', TestType.FUNCTION, (): void => {
            // ShareLinkRegistry.ets:29-34：谁认领谁负责——matcher 命中就直接 return 它的结果，
            // 不再让后面的解析器抢一次。否则会拿"没有解析器认领"盖掉真实原因，用户更难查。
            const claimed = decode('ss://' + codec.encode('no-colon-here'));
            expect(claimed.ok).assertFalse();
            expect(claimed.reason.includes('ss 链接的载荷结构不对')).assertTrue();
            expect(claimed.reason.includes('没有解析器认领')).assertFalse();
            // 换了认领人也一样：socks 认下这条，缺端口就是它给的原因
            const noPort = decode('socks://h.example');
            expect(noPort.ok).assertFalse();
            expect(noPort.reason).assertEqual('链接缺少或超出了合法端口范围');
        });
    });
}