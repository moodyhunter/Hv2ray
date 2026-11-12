import { Outbound } from "../config/Config";

export interface IShareLinkConnection {
    name: string;
    outbound: Outbound;
}

/**
 * 解析结果。三态必须分得开，否则 UI 只能显示"导入失败"：
 *   - 未被认领：分派层（linkKind + 注册表）决定，不会调用 decode；
 *   - 认领但解不出：ok=false，reason 说明为什么；
 *   - 解出来但有损失：ok=true，notes 说明哪些字段被折叠或丢弃、哪些取值缺文档依据。
 * connections 是数组：一条链接可以产出多个节点（如 ssd:// 这种机场包），
 * groupName 非空表示这一批应当落到一个新的分组。
 */
export interface IShareLinkDecodeResult {
    ok: boolean;
    reason: string;
    connections: IShareLinkConnection[];
    notes: string[];
    groupName: string;
}

export function rejectLink(reason: string): IShareLinkDecodeResult {
    return { ok: false, reason: reason, connections: [], notes: [], groupName: '' };
}

export function acceptLink(connection: IShareLinkConnection, notes: string[], groupName: string): IShareLinkDecodeResult {
    return { ok: true, reason: '', connections: [connection], notes: notes, groupName: groupName };
}

export function acceptLinks(connections: IShareLinkConnection[], notes: string[], groupName: string): IShareLinkDecodeResult {
    return { ok: true, reason: '', connections: connections, notes: notes, groupName: groupName };
}

/**
 * base64 能力注入：运行时用 @kit.ArkTS 的 util（见 ShareLinkSupport.ets），
 * Local Test 用纯 JS 实现。这样解析器整体没有系统 API，能在没有设备的情况下被测到。
 */
export interface IBase64Codec {
    decode(input: string): string | undefined;
}

export interface IShareLinkImporter {
    readonly name: string;
    matcher(link: string): boolean;
    decode(link: string): IShareLinkDecodeResult;
}