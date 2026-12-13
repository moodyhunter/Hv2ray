// SPDX-License-Identifier: GPL-3.0-or-later

/**
 * 订阅正文的解析与判定（纯）。输入是已经取回来的一段正文，输出是"可以导入的连接"+ 说明。
 *
 * 这个文件不 import fs / http / util / hilog：与 core/backup/、core/vpnlaunch/、core/sharelink/
 * 同一个切法，用例不用建 context、也不用准备沙箱文件。两条外部能力都由调用方注入：
 * base64 用 sharelink 的 IBase64Codec，逐行的链接用它的 decodeShareLink（函数值）。
 * 这样"订阅正文怎么切成一行行"这件事能被用例直接跑，而链接格式的细节仍然只在 sharelink 一处。
 * 这里也不写日志——跳过了哪一行、为什么跳，全部进 notes 交回调用方（Generation.ets 的先例）。
 *
 * 对照 Qv2ray（docs/qv2ray-group-subscription.md §5、§6）：它把解码器做成注册表里的字符串键
 * （sip008 / simple_base64），本层只有它那两种内置能力里的"逐行链接"这一种；没有 SIP008。
 * "订阅类型"这个字段现在有了：存在组的订阅槽里（ConfigRecords.SubscriptionType，磁盘上就是
 * groups.json 里 `subscription.type` 的小写串），本层按它决定解码方式——Auto 是原来的启发式，
 * Plain / Base64 是调用方（或用户）明确要求的强制解码。
 */

import { ConfigRoot, Outbound } from '../config/Config';
import { IImportedConnection, SubscriptionType } from '../config/ConfigRecords';
import { IBase64Codec, IShareLinkDecodeResult } from '../sharelink/ShareLinkIO';

/** 正文按哪种形状解开的。界面要说清楚：把明文列表当 base64 贴进来是常见错误。 */
export enum SubscriptionBodyFormat {
    Unknown = 'unknown',
    PlainLines = 'plain',
    Base64 = 'base64',
}

export interface ISubscriptionParseResult {
    /** 没有自带分组名的链接（绝大多数订阅）都在这里，导入到发起这次更新的那个组。 */
    entries: IImportedConnection[];
    /** 一条链接产出多个节点且自带名字（ssd:// 这种机场包）：一个名字一个桶，一个桶开一个组。 */
    groups: Map<string, IImportedConnection[]>;
    /** 跳过与折叠的说明。原样显示给用户，不要只落日志。 */
    notes: string[];
    format: SubscriptionBodyFormat;
    /** 处理过的行数与被跳过的行数——界面据此说明"这份订阅解出了多少"。 */
    lines: number;
    rejected: number;
}

/**
 * 一条内核配置 = 主出站 + 本工程自己的默认路由骨架（inbounds 与真正的路由由
 * core/config/Generation.ets 在启动时补全）。这段原先在页面上，落到这里是因为
 * "存进去的连接正文该长什么样"是决策，不是界面。
 */
export function connectionRecordOf(outbound: Outbound): ConfigRoot {
    // 直接给对象字面量而不是 new ConfigRoot({...})：那几个类的构造参数是 Partial<…>，
    // ArkTS 不接受把字面量传给映射类型（arkts-no-untyped-obj-literals）。
    // 这也是订阅页原来写这份正文的方式，形状必须一致——已有连接的正文就是这个样子。
    const record: ConfigRoot = {
        inbounds: [],
        outbounds: [outbound],
        router: {
            domainStrategy: 'IpIfNonMatch',
            rule: []
        }
    };
    return record;
}

/** 一条分享链接怎么解，由调用方给（界面上是 sharelink 的 decodeShareLink）。 */
export type ShareLinkLineDecoder = (link: string) => IShareLinkDecodeResult;

/**
 * type 来自组的订阅槽（ConfigRecords.SubscriptionType），默认 Auto 与没有这个字段之前的行为一致。
 * Plain / Base64 是强制：用户明确说过这份订阅是什么形状，就不再让启发式替他决定。
 */
export function parseSubscriptionBody(body: string, codec: IBase64Codec,
    decodeLine: ShareLinkLineDecoder, type: SubscriptionType = SubscriptionType.Auto): ISubscriptionParseResult {
    const result: ISubscriptionParseResult = {
        entries: [],
        groups: new Map<string, IImportedConnection[]>(),
        notes: [],
        format: SubscriptionBodyFormat.Unknown,
        lines: 0,
        rejected: 0
    };

    const text = body.trim();
    if (text.length === 0) {
        result.notes.push('订阅正文是空的');
        return result;
    }

    // 对照 Qv2ray 的 SimpleBase64Decoder：正文里已经有 "://" 就按明文逐行拆，否则先做 base64
    // （含 base64url 与缺 padding，由 codec 的实现负责）。无条件解码会把明文列表解成乱码。
    // 这条启发式只在 Auto 下生效；强制类型时即使"看起来"是另一种形状也照用户说的解。
    let content = text;
    if (type === SubscriptionType.Plain) {
        result.format = SubscriptionBodyFormat.PlainLines;
    } else if (type === SubscriptionType.Base64 || text.indexOf('://') < 0) {
        const decodedBody = codec.decode(text);
        if (decodedBody === undefined || decodedBody.trim().length === 0) {
            result.notes.push('订阅正文既不含链接样式的内容，也不是可用的 base64');
            return result;
        }
        content = decodedBody;
        result.format = SubscriptionBodyFormat.Base64;
    } else {
        result.format = SubscriptionBodyFormat.PlainLines;
    }

    for (const rawLine of content.split('\n')) {
        const line = rawLine.trim();
        // 空行与注释行是订阅源的常见排版，不算错误，也不进计数。
        if (line.length === 0 || line.startsWith('#') || line.startsWith('//')) {
            continue;
        }
        result.lines += 1;

        // 用户把订阅地址本身贴进来当分享链接是最常见的一次失误，给一句能看懂的话，
        // 不要让分派层回"没有解析器认领这条链接"。
        if (line.startsWith('https://')) {
            result.rejected += 1;
            result.notes.push('跳过一行：它看起来是订阅地址，不是分享链接');
            continue;
        }

        const decoded = decodeLine(line);
        if (!decoded.ok) {
            result.rejected += 1;
            result.notes.push(`跳过一行：${decoded.reason}`);
            continue;
        }
        for (const note of decoded.notes) {
            result.notes.push(`已导入，但有说明：${note}`);
        }
        for (const connection of decoded.connections) {
            const entry: IImportedConnection = {
                name: connection.name,
                content: connectionRecordOf(connection.outbound)
            };
            if (decoded.groupName.length > 0) {
                addGroupEntry(result.groups, decoded.groupName, entry);
            } else {
                result.entries.push(entry);
            }
        }
    }

    if (result.lines === 0) {
        result.notes.push('订阅正文里没有任何可识别的行');
    }
    return result;
}

function addGroupEntry(groups: Map<string, IImportedConnection[]>, name: string, entry: IImportedConnection): void {
    const bucket = groups.get(name);
    if (bucket === undefined) {
        groups.set(name, [entry]);
        return;
    }
    bucket.push(entry);
}
