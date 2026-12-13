// SPDX-License-Identifier: GPL-3.0-or-later

/**
 * 订阅正文这一层的用例：纯逻辑，不建 context、不联网、不准备沙箱文件。
 *
 * 能这么跑的前提和 sharelink 那批用例一样——两条外部能力都是注入的：base64 用桩，
 * "一行链接怎么解"也用桩。所以这里测的是订阅层自己的决定：
 * 正文按哪种形状解、哪些行要跳过并说明、多节点的整包怎么分桶、产出的连接正文是什么形状。
 * 各种链接格式本身的对错在 ShareLink.test.ets，真 base64 的行为在 ShareLinkDecode.test.ets。
 */

import { describe, expect, it, TestType } from '@ohos/hypium';
import { endpointKeyOf, identityKeyOf } from '../../../main/ets/core/config/ConfigModel';
import { ConfigRoot, Outbound } from '../../../main/ets/core/config/Config';
import { SubscriptionType } from '../../../main/ets/core/config/ConfigRecords';
import {
    connectionRecordOf,
    ISubscriptionParseResult,
    parseSubscriptionBody,
    ShareLinkLineDecoder,
    SubscriptionBodyFormat
} from '../../../main/ets/core/subscription/SubscriptionModel';
import {
    acceptLink,
    acceptLinks,
    IBase64Codec,
    IShareLinkConnection,
    IShareLinkDecodeResult,
    rejectLink
} from '../../../main/ets/core/sharelink/ShareLinkIO';

// ---------------------------------------------------------------- 测试输入

/** base64 的桩：只认样本，别的都返回 undefined（= 解不出来）。 */
class StubBase64Codec implements IBase64Codec {
    public decode(input: string): string | undefined {
        if (input === BASE64_BODY) {
            return PLAIN_BODY;
        }
        if (input === COMMENTS_TOKEN) {
            return COMMENTS_BODY;
        }
        return undefined;
    }
}

/**
 * 记账的桩：用来钉"要不要问 base64"这个决定是谁做的、以及交出去的是哪一段正文。
 * 判据只有"正文里有没有 ://"（SubscriptionModel.ets:84-91），这里就是把这条判据本身当被测对象。
 */
class RecordingBase64Codec implements IBase64Codec {
    public calls: number = 0;
    public lastInput: string = '';

    public decode(input: string): string | undefined {
        this.calls += 1;
        this.lastInput = input;
        return input === BASE64_BODY || input === FOLDED_BASE64_TOKEN ? PLAIN_BODY : undefined;
    }
}

function outboundOf(address: string, port: number): Outbound {
    return JSON.parse('{"tag":"outbound","protocol":"vmess","settings":{"address":"' + address
        + '","port":' + port + ',"uuid":"u"}}') as Outbound;
}

function connectionOf(name: string, address: string, port: number): IShareLinkConnection {
    return { name: name, outbound: outboundOf(address, port) };
}

/** 一行链接的桩解码器：按样本前缀分派，够覆盖订阅层要处理的所有分支。 */
const DECODER: ShareLinkLineDecoder = (link: string): IShareLinkDecodeResult => {
    if (link === 'bad://x') {
        return rejectLink('这个桩故意解不出来');
    }
    if (link === 'noted://x') {
        return acceptLink(connectionOf('note-node', 'n.example', 1), ['remark 被折叠'], '');
    }
    if (link === 'pkg://x') {
        return acceptLinks([connectionOf('pkg-a', 'pa.example', 1), connectionOf('pkg-b', 'pb.example', 2)],
            [], '机场包');
    }
    // 同一个 groupName 的第二批，与另一个 groupName：分桶与追加合并都要有样本可跑
    if (link === 'pkg3://x') {
        return acceptLinks([connectionOf('pkg3-a', 'pd.example', 4), connectionOf('pkg3-b', 'pe.example', 5)],
            [], '机场包');
    }
    if (link === 'pkg2://x') {
        return acceptLinks([connectionOf('pkg2-a', 'pc.example', 3)], [], '另一个机场');
    }
    const host = `${link.replace(/[^a-z0-9]/g, '')}.example`;
    return acceptLink(connectionOf(link, host, 443), [], '');
};

const PLAIN_BODY = 'vmess://one\n\n# 注释一行\n// 又一行注释\nvmess://two';
const BASE64_BODY = 'BASE64_BODY_TOKEN';
// 折了行的 base64 正文：中间那个 CRLF 是订阅源按宽度分页的常见产物
const FOLDED_BASE64_TOKEN = 'BASE64_\r\nBODY_TOKEN';
// 解出来全是注释的一段"正文"，用来跑 lines === 0 那个分支
const COMMENTS_TOKEN = 'COMMENTS_ONLY_TOKEN';
const COMMENTS_BODY = '# 只有一行注释\r\n// 又是一行';

function parse(body: string): ISubscriptionParseResult {
    return parseSubscriptionBody(body, new StubBase64Codec(), DECODER);
}

/** 带订阅类型的一次解析：type 走的是 parseSubscriptionBody 的第 4 参（组上订阅槽里存的那个）。 */
function parseWith(body: string, codec: IBase64Codec, type: SubscriptionType): ISubscriptionParseResult {
    return parseSubscriptionBody(body, codec, DECODER, type);
}

function nameOf(entries: ISubscriptionParseResult, index: number): string {
    return entries.entries[index] === undefined ? '' : entries.entries[index].name;
}

export default function subscriptionModelTest() {
    describe('subscriptionModelTest', () => {
        it('splits_plain_lines_and_skips_comments', TestType.FUNCTION, (): void => {
            const parsed = parse(PLAIN_BODY);
            // 空行与 #、// 是订阅源的常见排版：不算错误，不进 notes，也不进计数。
            expect(parsed.lines).assertEqual(2);
            expect(parsed.rejected).assertEqual(0);
            expect(parsed.notes.length).assertEqual(0);
            expect(parsed.entries.length).assertEqual(2);
            expect(nameOf(parsed, 0)).assertEqual('vmess://one');
            expect(nameOf(parsed, 1)).assertEqual('vmess://two');
            expect(parsed.format).assertEqual(SubscriptionBodyFormat.PlainLines);
        });

        it('trims_the_carriage_returns_a_windows_body_leaves', TestType.FUNCTION, (): void => {
            // 订阅源常常是 CRLF。行尾的 \r 必须被 rawLine.trim()（SubscriptionModel.ets:97）吃掉，
            // 否则节点名带一个控制字符、注释判定也会因为行首空白而失效，
            // 下一次更新订阅时端点匹配认不出来——等于每份订阅都开一套新连接。
            const parsed = parse('vmess://one\r\n  # 注释一行\r\n\tvmess://two\r\n');
            expect(parsed.lines).assertEqual(2);
            expect(parsed.rejected).assertEqual(0);
            expect(parsed.notes.length).assertEqual(0);
            expect(parsed.entries.length).assertEqual(2);
            expect(nameOf(parsed, 0)).assertEqual('vmess://one');
            expect(nameOf(parsed, 1)).assertEqual('vmess://two');
            // 正文里也没有 \r：连接内容来自解码器给的行，不含控制字符
            expect(endpointKeyOf(parsed.entries[0].content)).assertEqual('vmess|vmessone.example|443');
            expect(parsed.entries[1].name.indexOf('\r')).assertEqual(-1);
        });

        it('decodes_a_base64_body_when_the_text_has_no_url_shape', TestType.FUNCTION, (): void => {
            const parsed = parse(BASE64_BODY);
            expect(parsed.format).assertEqual(SubscriptionBodyFormat.Base64);
            expect(parsed.entries.length).assertEqual(2);
        });

        it('keeps_a_body_that_already_has_links_as_plain_text', TestType.FUNCTION, (): void => {
            // 对照 Qv2ray 的 SimpleBase64Decoder：正文里有 "://" 就不要再解一次 base64，
            // 那样会把明文列表解成乱码。桩只对 BASE64_BODY 返回值，解了就是空。
            const parsed = parse('ss://a.example:8388\nvmess://b');
            expect(parsed.format).assertEqual(SubscriptionBodyFormat.PlainLines);
            expect(parsed.entries.length).assertEqual(2);
        });

        it('says_so_when_the_body_is_neither_links_nor_base64', TestType.FUNCTION, (): void => {
            const parsed = parse('WzEsIDIsIDNd 不是 base64 也不是链接');
            expect(parsed.entries.length).assertEqual(0);
            expect(parsed.lines).assertEqual(0);
            expect(parsed.notes.length).assertEqual(1);
            expect(parsed.notes[0].includes('不是可用的 base64')).assertTrue();
            expect(parsed.format).assertEqual(SubscriptionBodyFormat.Unknown);
        });

        it('sends_a_folded_base64_body_to_the_codec_as_it_stands', TestType.FUNCTION, (): void => {
            // 钉现状，不是认可：本层只 trim 掉正文首尾的空白（:75），中间的换行原样交给 codec（:85），
            // 所以"折行的 base64 能不能解"取决于注入的那份 codec 怎么处理正文里的换行——订阅层不替它清理。
            // 判据里也没有"像不像 base64"这回事：没有 :// 就问 codec。
            const codecStub = new RecordingBase64Codec();
            const parsed = parseSubscriptionBody(`${FOLDED_BASE64_TOKEN}\r\n`, codecStub, DECODER);
            expect(codecStub.calls).assertEqual(1);
            expect(codecStub.lastInput).assertEqual(FOLDED_BASE64_TOKEN);
            expect(parsed.format).assertEqual(SubscriptionBodyFormat.Base64);
            expect(parsed.lines).assertEqual(2);
            expect(parsed.entries.length).assertEqual(2);
            expect(parsed.notes.length).assertEqual(0);
        });

        it('never_asks_the_codec_once_the_body_has_a_url_in_it', TestType.FUNCTION, (): void => {
            // 判据的另一头：正文里有 "://" 就按明文逐行走，codec 一次都不该被叫到
            // （叫了就会把明文列表解成乱码，对照 Qv2ray 的 SimpleBase64Decoder）。
            const codecStub = new RecordingBase64Codec();
            const parsed = parseSubscriptionBody('ss://a.example:8388\nhttps://sub.example/x', codecStub, DECODER);
            expect(codecStub.calls).assertEqual(0);
            expect(parsed.format).assertEqual(SubscriptionBodyFormat.PlainLines);
            expect(parsed.lines).assertEqual(2);
            expect(parsed.rejected).assertEqual(1);
            expect(parsed.entries.length).assertEqual(1);
            expect(parsed.notes.length).assertEqual(1);
            expect(parsed.notes[0].includes('订阅地址')).assertTrue();

            // 没有 "://" 且 codec 说解不出来时，才是那条"既不是链接也不是 base64"
            const asking = new RecordingBase64Codec();
            const unknown = parseSubscriptionBody('WzEsIDIsIDNd 不是 base64 也不是链接', asking, DECODER);
            expect(asking.calls).assertEqual(1);
            expect(unknown.format).assertEqual(SubscriptionBodyFormat.Unknown);
            expect(unknown.lines).assertEqual(0);
            expect(unknown.entries.length).assertEqual(0);
            expect(unknown.notes.length).assertEqual(1);
            expect(unknown.notes[0].includes('不是可用的 base64')).assertTrue();
        });

        it('forces_plain_lines_when_the_subscription_type_says_plain', TestType.FUNCTION, (): void => {
            // 用户明确说了这份订阅是明文：即使正文一个 "://" 都没有（Auto 会先问 base64），
            // 也不许问——整份按明文逐行解，format 就是 PlainLines。
            const codecStub = new RecordingBase64Codec();
            const parsed = parseWith(BASE64_BODY, codecStub, SubscriptionType.Plain);
            expect(codecStub.calls).assertEqual(0);
            expect(parsed.format).assertEqual(SubscriptionBodyFormat.PlainLines);
            // 整份 BASE64_BODY_TOKEN 就是一行：原样交给行解码器（桩对任意行都认领）
            expect(parsed.lines).assertEqual(1);
            expect(parsed.rejected).assertEqual(0);
            expect(parsed.entries.length).assertEqual(1);
            expect(nameOf(parsed, 0)).assertEqual(BASE64_BODY);
        });

        it('forces_base64_even_when_the_body_already_has_links', TestType.FUNCTION, (): void => {
            // 判据的另一头被强制类型推翻：Auto 见到 "://" 就不再问 codec，但用户说了是 base64
            // 就先解码——哪怕解出来是一串明文链接（那种源整体 base64 后再套一层是常见排版）。
            const decodable = new RecordingBase64Codec();
            const parsed = parseWith(BASE64_BODY, decodable, SubscriptionType.Base64);
            expect(decodable.calls).assertEqual(1);
            expect(parsed.format).assertEqual(SubscriptionBodyFormat.Base64);
            expect(parsed.lines).assertEqual(2);
            expect(parsed.entries.length).assertEqual(2);

            // 解不出来时给 notes 不抛、也不静默退回明文：正文里明明有 "://" 也一样。
            const undecodable = new RecordingBase64Codec();
            const unknown = parseWith('ss://a.example:8388\nvmess://b', undecodable, SubscriptionType.Base64);
            expect(undecodable.calls).assertEqual(1);
            expect(unknown.entries.length).assertEqual(0);
            expect(unknown.lines).assertEqual(0);
            expect(unknown.notes.length).assertEqual(1);
            expect(unknown.notes[0].includes('不是可用的 base64')).assertTrue();
        });

        it('flags_a_subscription_url_used_as_a_share_link', TestType.FUNCTION, (): void => {
            // 用户最常犯的一次错误：把订阅地址本身贴成一行链接。给一句能看懂的话，
            // 不要让分派层回"没有解析器认领这条链接"。
            const parsed = parse('https://example.test/subscription?token=1\nvmess://ok');
            expect(parsed.lines).assertEqual(2);
            expect(parsed.rejected).assertEqual(1);
            expect(parsed.notes.length).assertEqual(1);
            expect(parsed.notes[0].includes('订阅地址')).assertTrue();
            expect(parsed.entries.length).assertEqual(1);
        });

        it('reports_an_unclaimed_line_with_the_reason_it_got', TestType.FUNCTION, (): void => {
            const parsed = parse('bad://x');
            expect(parsed.rejected).assertEqual(1);
            expect(parsed.entries.length).assertEqual(0);
            expect(parsed.notes[0].includes('这个桩故意解不出来')).assertTrue();
        });

        it('passes_the_link_parsers_notes_through', TestType.FUNCTION, (): void => {
            // "字段被折叠/丢弃"必须让用户看到，只写日志等于没说。
            const parsed = parse('noted://x');
            expect(parsed.entries.length).assertEqual(1);
            expect(parsed.notes.length).assertEqual(1);
            expect(parsed.notes[0].includes('已导入，但有说明')).assertTrue();
            expect(parsed.notes[0].includes('remark 被折叠')).assertTrue();
        });

        it('buckets_a_whole_package_under_its_own_group_name', TestType.FUNCTION, (): void => {
            // 一条链接产出多个节点且自带名字（ssd:// 那种）→ 一个名字一个桶，
            // 桶不进 entries：它们要开各自的组。
            const parsed = parse('pkg://x\nvmess://solo');
            expect(parsed.entries.length).assertEqual(1);
            expect(nameOf(parsed, 0)).assertEqual('vmess://solo');
            expect(parsed.groups.size).assertEqual(1);
            const bucket = parsed.groups.get('机场包');
            expect(bucket !== undefined).assertTrue();
            expect(bucket?.length).assertEqual(2);
            expect(bucket?.[0].name).assertEqual('pkg-a');
        });

        it('splits_packages_by_group_name_and_appends_within_one', TestType.FUNCTION, (): void => {
            // 一个 groupName 一个桶；同一个名字第二次出现是追加而不是覆盖（addGroupEntry:140-147）。
            // 覆盖写会把先来的那批整个丢掉——一个机场分两批推节点时就是丢连接。
            const parsed = parse('pkg://x\npkg2://x\npkg3://x\nvmess://solo');
            expect(parsed.lines).assertEqual(4);
            expect(parsed.rejected).assertEqual(0);
            expect(parsed.groups.size).assertEqual(2);
            // 只有没有自带名字的链接进 entries（导入到发起这次更新的组）
            expect(parsed.entries.length).assertEqual(1);
            expect(nameOf(parsed, 0)).assertEqual('vmess://solo');

            const merged = parsed.groups.get('机场包');
            expect(merged?.length).assertEqual(4);
            expect(merged?.[0].name).assertEqual('pkg-a');
            expect(merged?.[1].name).assertEqual('pkg-b');
            // 追加的顺序就是正文里的顺序
            expect(merged?.[2].name).assertEqual('pkg3-a');
            expect(merged?.[3].name).assertEqual('pkg3-b');
            const other = parsed.groups.get('另一个机场');
            expect(other?.length).assertEqual(1);
            expect(other?.[0].name).assertEqual('pkg2-a');
        });

        it('produces_the_connection_record_shape_the_import_matches_on', TestType.FUNCTION, (): void => {
            // 正文的形状是"主出站 + 空 inbounds + 空路由骨架"，启动时由 Generation 补全。
            // 这里必须和 ConfigModel 的身份匹配同源：形状变了，planImport 就认不出同一台节点，
            // 每次更新订阅都会开新连接、旧的历史全丢。
            const parsed = parse('vmess://one');
            expect(parsed.entries.length).assertEqual(1);
            const content = parsed.entries[0].content;
            expect(content.inbounds !== undefined && content.inbounds.length === 0).assertTrue();
            expect(content.outbounds !== undefined && content.outbounds.length === 1).assertTrue();
            expect(content.router !== undefined && content.router.rule.length === 0).assertTrue();
            expect(endpointKeyOf(content)).assertEqual('vmess|vmessone.example|443');
        });

        it('wraps_an_outbound_in_the_record_without_touching_it', TestType.FUNCTION, (): void => {
            // connectionRecordOf（:46-59）只做包装：主出站整个对象进 outbounds[0]，
            // inbounds 留空、router 是固定的空骨架——那份 domainStrategy 与 Generation 在配置里没有 router
            // 时补的是同一个值（Generation.ets:39-40），启动时它只往 inbounds/rule 里加东西。
            // 这份骨架一改，planImport 就认不出同一台节点（身份键读不出来）。
            const bare = '{"tag":"outbound","protocol":"vmess","settings":{"address":"h.example","port":8443,"uuid":"u"}}';
            const outbound = JSON.parse(bare) as Outbound;
            const record: ConfigRoot = connectionRecordOf(outbound);
            expect(record.inbounds !== undefined && record.inbounds.length === 0).assertTrue();
            expect(record.outbounds !== undefined && record.outbounds.length === 1).assertTrue();
            expect(JSON.stringify(record)).assertEqual('{"inbounds":[],"outbounds":[' + bare
                + '],"router":{"domainStrategy":"IpIfNonMatch","rule":[]}}');
            expect(endpointKeyOf(record)).assertEqual('vmess|h.example|8443');
            // 不是拷贝：改一下传进去的那个对象，outbounds[0] 上看到的就是新值
            outbound.tag = 'tag-changed-by-the-caller';
            expect(record.outbounds?.[0].tag).assertEqual('tag-changed-by-the-caller');

            // 带 streamSettings 的出站（sharelink 产出的就是这种）也不被改一个字节
            const withStream = '{"tag":"outbound","protocol":"shadowsocks","settings":{"address":"h.example",'
                + '"port":8388,"method":"bf-cfb","password":"pw"},"streamSettings":{"transport":"ws",'
                + '"transportSettings":{"path":"/x"},"security":"tls","securitySettings":{"serverName":"sni.example"}}}';
            const carried = connectionRecordOf(JSON.parse(withStream) as Outbound);
            expect(carried.outbounds !== undefined && carried.outbounds.length === 1).assertTrue();
            expect(JSON.stringify(carried.outbounds?.[0])).assertEqual(withStream);
            expect(endpointKeyOf(carried)).assertEqual('shadowsocks|h.example|8388');
        });

        it('counts_a_repeated_link_as_its_own_line', TestType.FUNCTION, (): void => {
            // 订阅层不去重：同一条链接出现两次就是两行、两个待导入连接。
            // "认成同一台节点、只更新不新建"是 ConfigModel.planImport 的决定（身份键优先、名字其次），
            // 在这里先去重反而会把那个契约藏起来。
            const parsed = parse('vmess://dup\nvmess://dup');
            expect(parsed.lines).assertEqual(2);
            expect(parsed.rejected).assertEqual(0);
            expect(parsed.notes.length).assertEqual(0);
            expect(parsed.entries.length).assertEqual(2);
            expect(nameOf(parsed, 0)).assertEqual('vmess://dup');
            expect(nameOf(parsed, 1)).assertEqual('vmess://dup');
            // 两份正文的身份键也相同——能不能合并，交给导入那两级匹配去判
            expect(endpointKeyOf(parsed.entries[0].content))
                .assertEqual(endpointKeyOf(parsed.entries[1].content));
            expect(identityKeyOf(parsed.entries[0].content))
                .assertEqual(identityKeyOf(parsed.entries[1].content));
        });

        it('empty_body_is_a_note_not_a_failure', TestType.FUNCTION, (): void => {
            const parsed = parse('   \n\t\n');
            expect(parsed.lines).assertEqual(0);
            expect(parsed.rejected).assertEqual(0);
            expect(parsed.entries.length).assertEqual(0);
            expect(parsed.groups.size).assertEqual(0);
            expect(parsed.notes.length).assertEqual(1);
            // 空正文连 format 都不置：它没走到任何一条判定
            expect(parsed.format).assertEqual(SubscriptionBodyFormat.Unknown);
            expect(parsed.notes[0].includes('空的')).assertTrue();

            // 现状：正文里一个 "://" 都没有就先问 base64，所以"整段只有注释"到不了
            // "没有任何可识别的行"那一句——它只可能在 base64 解出来之后才出现（:134-136）。
            const notBase64 = parse('# 什么都没有\n// 还是注释');
            expect(notBase64.lines).assertEqual(0);
            expect(notBase64.rejected).assertEqual(0);
            expect(notBase64.entries.length).assertEqual(0);
            expect(notBase64.notes.length).assertEqual(1);
            expect(notBase64.notes[0].includes('不是可用的 base64')).assertTrue();

            const onlyComments = parse(COMMENTS_TOKEN);
            expect(onlyComments.lines).assertEqual(0);
            expect(onlyComments.rejected).assertEqual(0);
            expect(onlyComments.entries.length).assertEqual(0);
            expect(onlyComments.groups.size).assertEqual(0);
            expect(onlyComments.notes.length).assertEqual(1);
            expect(onlyComments.notes[0].includes('没有任何可识别的行')).assertTrue();
        });
    });
}
