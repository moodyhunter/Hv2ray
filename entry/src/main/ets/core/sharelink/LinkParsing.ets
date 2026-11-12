import { JsonValue, Outbound, StreamObject, StreamObjectInit } from '../config/Config';
import { PROXY_OUTBOUND_TAG } from '../config/ConfigTags';

/**
 * 分享链接的解析层，只有字符串与对象操作：刻意不 import 任何系统 API（util / hilog），
 * 这样 src/test 下的 Local Test（无设备）能直接覆盖它——包括 V5 映射规则，
 * 而那正是本工程最容易出错的地方。base64 与日志在 ShareLinkSupport.ets。
 *
 * 各协议的 importer 只负责"读自己那种链接"，公共部分（分派判定、端点校验、取值白名单、
 * 参数名映射、transport → V5 streamSettings 的映射、Outbound 骨架、命名兜底）都在这个文件里，
 * 所以新增一种链接只需要写一张参数表 + 一份 settings。
 */

// ---------------------------------------------------------------- 分派判定

export type LinkKind = 'vmess' | 'vmess-url' | 'vless' | 'ss' | 'ss-sip003' | 'ssd' | 'socks' | 'http' | 'other';

export function linkKind(link: string): LinkKind {
    const trimmed = link.trim().toLowerCase();
    const schemeEnd = trimmed.indexOf('://');
    if (schemeEnd <= 0) {
        return 'other';
    }
    const scheme = trimmed.substring(0, schemeEnd);

    // 判定只看 authority + query：'#' 之后是节点名，名字里出现 '@' 或 'plugin=' 不该改变分派
    const body = trimmed.substring(schemeEnd + 3);
    const fragmentAt = body.indexOf('#');
    const scope = fragmentAt >= 0 ? body.substring(0, fragmentAt) : body;

    if (scheme === 'vmess') {
        // base64 字母表里没有 '@'，带 '@' 的 vmess:// 只可能是 URL 形态（判据同 Qv2ray）
        return scope.includes('@') ? 'vmess-url' : 'vmess';
    }
    if (scheme === 'vless') {
        return 'vless';
    }
    if (scheme === 'ssd') {
        return 'ssd';
    }
    if (scheme === 'ss') {
        // SIP003 的 ?plugin= 在 V2Fly 的 V5 里没有对应实现（Qv2ray 同样是让给插件）
        return scope.includes('plugin=') ? 'ss-sip003' : 'ss';
    }
    if (scheme === 'socks') {
        return 'socks';
    }
    if (scheme === 'http') {
        return 'http';
    }
    // https:// 多半是订阅地址，不是分享链接
    return 'other';
}

// ---------------------------------------------------------------- URL 形态拆解

export interface ParsedLink {
    scheme: string;
    userInfo: string;
    host: string;
    port: number;
    query: string;
    remark: string;
}

export function parseLink(link: string): ParsedLink | undefined {
    const trimmed = link.trim();
    const schemeEnd = trimmed.indexOf('://');
    if (schemeEnd <= 0) {
        return undefined;
    }

    const result: ParsedLink = {
        scheme: trimmed.substring(0, schemeEnd).toLowerCase(),
        userInfo: '',
        host: '',
        port: 0,
        query: '',
        remark: '',
    };

    let rest = trimmed.substring(schemeEnd + 3);

    // fragment 从第一个 '#' 开始：按 URL 语义就该如此，名字里的 '#' 会被写成 %23。
    // （Qv2ray 的 ss 解析用 lastIndexOf，那是它的 quirk，不照抄。）
    const fragmentPos = rest.indexOf('#');
    if (fragmentPos >= 0) {
        result.remark = percentDecode(rest.substring(fragmentPos + 1));
        rest = rest.substring(0, fragmentPos);
    }

    const queryPos = rest.indexOf('?');
    if (queryPos >= 0) {
        result.query = rest.substring(queryPos + 1);
        rest = rest.substring(0, queryPos);
    }

    const atPos = rest.lastIndexOf('@');
    if (atPos >= 0) {
        result.userInfo = percentDecode(rest.substring(0, atPos));
        rest = rest.substring(atPos + 1);
    }

    // [::1]:443 先剥方括号，再按最后一个 ':' 分端口
    if (rest.startsWith('[')) {
        const close = rest.indexOf(']');
        if (close < 0) {
            return undefined;
        }
        result.host = rest.substring(1, close);
        const tail = rest.substring(close + 1);
        if (tail.startsWith(':')) {
            result.port = toPort(tail.substring(1));
        }
    } else {
        const colonPos = rest.lastIndexOf(':');
        if (colonPos >= 0) {
            result.host = rest.substring(0, colonPos);
            result.port = toPort(rest.substring(colonPos + 1));
        } else {
            result.host = rest;
        }
    }

    if (result.host.length === 0) {
        return undefined;
    }
    return result;
}

function toPort(value: string): number {
    const port = Number.parseInt(value, 10);
    if (Number.isNaN(port) || port < 0 || port > 65535) {
        return 0;
    }
    return port;
}

export function parseQuery(query: string): Map<string, string> {
    const params = new Map<string, string>();
    if (query.length === 0) {
        return params;
    }
    for (const pair of query.split('&')) {
        const eq = pair.indexOf('=');
        if (eq <= 0) {
            continue;
        }
        params.set(pair.substring(0, eq), percentDecode(pair.substring(eq + 1)));
    }
    return params;
}

export function getParam(params: Map<string, string>, key: string, defaultValue: string): string {
    const value = params.get(key);
    return value === undefined ? defaultValue : value;
}

export function hasParam(params: Map<string, string>, key: string): boolean {
    return params.has(key);
}

export function percentDecode(value: string): string {
    try {
        return decodeURIComponent(value);
    } catch (err) {
        // 链接里有不合法的 % 序列时，按原样取用比整条丢掉好
        return value;
    }
}

// ---------------------------------------------------------------- 提示通道

/**
 * 解析过程中"折叠了脏值"或"丢了字段"的说明。
 * 必须结构化地交回调用方（而不是只写日志）：用户看到的是一个能连或不能连的节点，
 * 得知道为什么行为和他给的链接不一样。
 */
export class LinkNotes {
    private items: string[] = [];

    public add(text: string): void {
        if (!this.items.includes(text)) {
            this.items.push(text);
        }
    }

    public asList(): string[] {
        return this.items.slice();
    }

    public isEmpty(): boolean {
        return this.items.length === 0;
    }
}

// ---------------------------------------------------------------- 端点与凭据

export interface LinkEndpoint {
    address: string;
    port: number;
}

/**
 * 端点校验只写一处。port 为 0 表示"链接里没给或超范围"（parseLink 已经把它折成 0），
 * 对任何协议来说都不是可用端点，不能让这种链接进到配置里。
 */
export function requireEndpoint(host: string, port: number, reason: (text: string) => void): LinkEndpoint | undefined {
    const address = host.trim();
    if (address.length === 0) {
        reason('链接缺少服务器地址');
        return undefined;
    }
    if (port <= 0 || port > 65535) {
        reason('链接缺少或超出了合法端口范围');
        return undefined;
    }
    return { address: address, port: port };
}

const UUID_PATTERN = /^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/;

export function isUuid(value: string): boolean {
    return UUID_PATTERN.test(value.trim());
}

export interface UuidWithAlterId {
    uuid: string;
    alterId: number;
}

/**
 * URL 形态的凭据段是 `<uuid>-<alterId>`，而 uuid 自己含 '-'。
 * 只按"最后一个 '-' 之后是不是纯数字"来切，否则省略 alterId 的链接
 * （v2rayNG 等工具会写 `ws:<uuid>@host`）会把 uuid 的最后一组截掉。
 */
export function splitUuidAlterId(credential: string, reason: (text: string) => void): UuidWithAlterId | undefined {
    const value = credential.trim();
    if (value.length === 0) {
        reason('链接缺少用户 ID');
        return undefined;
    }
    if (isUuid(value)) {
        return { uuid: value, alterId: 0 };
    }

    const dashPos = value.lastIndexOf('-');
    if (dashPos > 0) {
        const head = value.substring(0, dashPos);
        const tail = value.substring(dashPos + 1);
        const alterId = Number.parseInt(tail, 10);
        if (isUuid(head) && !Number.isNaN(alterId) && String(alterId) === tail) {
            return { uuid: head, alterId: alterId };
        }
    }

    reason('链接里的用户 ID 不是合法的 UUID');
    return undefined;
}

// ---------------------------------------------------------------- 取值白名单

// 与内核接受的写法一致，全部小写；校验也是大小写不敏感的（真实链接里 "WS"/"TLS" 不少见）
export const HEADER_TYPES: string[] = ['none', 'http', 'srtp', 'utp', 'wechat-video', 'dtls', 'wireguard'];
export const SCY_VALUES: string[] = ['aes-128-gcm', 'chacha20-poly1305', 'auto', 'none', 'zero'];
export const TLS_VALUES: string[] = ['none', 'tls'];

/**
 * 脏值兜底：取值不在候选列表里就用第一项兜底，而不是整条拒绝（对照 Qv2ray 的 __vmess_checker__func）。
 * 折叠了什么要写进 notes，不能悄悄改。
 */
export function pickValue(raw: string | undefined, allowed: string[], label: string, notes: LinkNotes): string {
    const fallback = allowed[0];
    if (raw === undefined) {
        return fallback;
    }
    const trimmed = raw.trim();
    if (trimmed.length === 0) {
        return fallback;
    }
    for (const option of allowed) {
        if (option.toLowerCase() === trimmed.toLowerCase()) {
            return option;
        }
    }
    notes.add(`${label} 的取值 "${trimmed}" 不被支持，已按 ${fallback} 处理`);
    return fallback;
}

// ---------------------------------------------------------------- 传输层元数据

export type TransportStatus = 'documented' | 'no-field-doc' | 'no-page';

interface TransportSpec {
    name: string;
    status: TransportStatus;
    aliases: string[];
}

/**
 * 传输名的唯一真相。V5 里的取值就是链接里那套短名（V2Fly 文档的 stream ID 是 stream.ws / stream.kcp …），
 * 只有历史别名需要归一。status 记录的是"这份映射有多少文档依据"：
 *   documented   —— V5 文档有页面且有字段说明
 *   no-field-doc —— V5 文档有页面但没有字段说明（quic）
 *   no-page      —— V5 文档里没有这个传输页面，但内核里有实现（http/h2）
 */
const TRANSPORT_SPECS: TransportSpec[] = [
    { name: 'tcp', status: 'documented', aliases: [] },
    { name: 'ws', status: 'documented', aliases: [] },
    { name: 'kcp', status: 'documented', aliases: ['mkcp'] },
    { name: 'quic', status: 'no-field-doc', aliases: [] },
    { name: 'grpc', status: 'documented', aliases: [] },
    { name: 'http', status: 'no-page', aliases: ['h2'] },
];

export function normalizeTransport(raw: string): string {
    const key = raw.trim().toLowerCase();
    for (const spec of TRANSPORT_SPECS) {
        if (spec.name === key || spec.aliases.includes(key)) {
            return spec.name;
        }
    }
    return key;
}

export const TRANSPORT_NAMES: string[] = TRANSPORT_SPECS.map((spec: TransportSpec): string => spec.name);

export function isSupportedTransport(name: string): boolean {
    return TRANSPORT_NAMES.includes(name);
}

/**
 * 传输取值：先归一别名再校验（顺序反了 h2/mkcp 会被当成非法值折掉）。
 * 不合法时按 tcp 兜底并记一条说明——真实链接里的脏值很多，整条拒绝的导入成功率会很难看。
 */
export function resolveTransport(raw: string | undefined, notes: LinkNotes): string {
    if (raw === undefined || raw.trim().length === 0) {
        return 'tcp';
    }
    const name = normalizeTransport(raw);
    if (isSupportedTransport(name)) {
        return name;
    }
    notes.add(`传输 "${raw.trim()}" 不被支持，已按 tcp 处理`);
    return 'tcp';
}

/**
 * 没有文档依据的传输要在导入时说明，而不是让配置带着一个没人验证过的取值进内核。
 * 这里也是"只有真机能验证"的清单来源（AGENTS.md 第 7.4 条）。
 */
export function transportCaveat(name: string): string | undefined {
    for (const spec of TRANSPORT_SPECS) {
        if (spec.name !== name) {
            continue;
        }
        if (spec.status === 'documented') {
            return undefined;
        }
        if (spec.status === 'no-page') {
            return `传输 "${name}" 在 V2Fly 的 V5 文档里没有页面，字段沿用 v4 写法，需要在真机确认`;
        }
        return `传输 "${name}" 的 V5 文档页面没有字段说明，取值需要真机确认`;
    }
    return undefined;
}

// ---------------------------------------------------------------- 参数表（输入侧映射）

/**
 * 每种链接的参数名 → StreamIntent 字段。URL 形态的几种链接只差键名，所以这里是一张表而不是几份拷贝。
 * 只在键存在时写入：解析器可以自己先设默认值（比如 sni 回落到 host），表不会把它们覆盖掉。
 */
export interface LinkParamMap {
    path?: string;
    host?: string;
    seed?: string;
    headerType?: string;
    serviceName?: string;
    quicSecurity?: string;
    quicKey?: string;
    security?: string;
    sni?: string;
    alpn?: string;
    // 链接里有、但 V5 没有落点的键：出现就记进 intent.notes，不静默丢
    unsupportedKeys?: string[];
}

export function applyLinkParams(params: Map<string, string>, map: LinkParamMap, intent: StreamIntent): void {
    const notes = intent.notes;
    if (map.path !== undefined && hasParam(params, map.path)) {
        intent.path = getParam(params, map.path, '');
    }
    if (map.host !== undefined && hasParam(params, map.host)) {
        intent.host = getParam(params, map.host, '');
    }
    if (map.seed !== undefined && hasParam(params, map.seed)) {
        intent.seed = getParam(params, map.seed, '');
    }
    if (map.headerType !== undefined && hasParam(params, map.headerType)) {
        intent.headerType = pickValue(getParam(params, map.headerType, 'none'), HEADER_TYPES, '伪装头类型', notes);
    }
    if (map.serviceName !== undefined && hasParam(params, map.serviceName)) {
        intent.serviceName = getParam(params, map.serviceName, '');
    }
    if (map.quicSecurity !== undefined && hasParam(params, map.quicSecurity)) {
        intent.quicSecurity = getParam(params, map.quicSecurity, 'none');
    }
    if (map.quicKey !== undefined && hasParam(params, map.quicKey)) {
        intent.quicKey = getParam(params, map.quicKey, '');
    }
    if (map.security !== undefined && hasParam(params, map.security)) {
        // xtls / reality 属于 Xray 那一支：原样带出去，由调用方决定拒绝整条链接
        intent.security = getParam(params, map.security, 'none').trim().toLowerCase();
    }
    if (map.sni !== undefined && hasParam(params, map.sni)) {
        intent.sni = getParam(params, map.sni, '');
    }
    if (map.alpn !== undefined && hasParam(params, map.alpn)) {
        const alpn = getParam(params, map.alpn, '');
        if (alpn.length > 0) {
            intent.alpn = alpn.split(',');
        }
    }
    if (map.unsupportedKeys !== undefined) {
        for (const key of map.unsupportedKeys) {
            if (hasParam(params, key)) {
                notes.add(`链接里的 ${key} 在 V5 配置里没有落点，已忽略`);
            }
        }
    }
}

export const VLESS_PARAMS: LinkParamMap = {
    path: 'path',
    host: 'host',
    seed: 'seed',
    headerType: 'headerType',
    serviceName: 'serviceName',
    quicSecurity: 'quicSecurity',
    quicKey: 'key',
    security: 'security',
    sni: 'sni',
    alpn: 'alpn',
    unsupportedKeys: ['mode', 'flow', 'encryption', 'reality'],
};

export const VMESS_URL_PARAMS: LinkParamMap = {
    path: 'path',
    host: 'host',
    seed: 'seed',
    headerType: 'type',
    serviceName: 'serviceName',
    quicSecurity: 'security',
    quicKey: 'key',
    sni: 'tlsServerName',
    unsupportedKeys: ['allowInsecure'],
};

// ---------------------------------------------------------------- transport → V5 映射

/** 各协议的链接能给出的传输参数，归一到这一个中间结构。 */
export class StreamIntent {
    public transport: string = 'tcp';
    public path: string = '';
    public host: string = '';
    public seed: string = '';
    public headerType: string = '';
    public quicSecurity: string = '';
    public quicKey: string = '';
    public serviceName: string = '';
    public security: string = 'none';
    public sni: string = '';
    public alpn: string[] = [];
    // 由解析器显式记录："链接里有但 V5 没有落点"的项（alterId、scy、multiMode…）
    public notes: LinkNotes = new LinkNotes();
}

export interface BuiltStream {
    stream: StreamObject;
    notes: string[];
}

/**
 * 唯一的 V5 映射点。纯函数：不改写入参，所以调用顺序不会改变结果
 * （之前 buildStream 会往 intent 里 drop，导致必须先 buildStream 再 reportIgnored）。
 */
export function buildStream(intent: StreamIntent): BuiltStream {
    const notes = intent.notes.asList();

    const transportSettings: Record<string, JsonValue> = {};
    if (intent.transport === 'ws') {
        if (intent.path.length > 0) {
            transportSettings['path'] = intent.path;
        }
        if (intent.host.length > 0) {
            const headers: Record<string, JsonValue> = {};
            headers['Host'] = intent.host;
            transportSettings['headers'] = headers;
        }
    } else if (intent.transport === 'http') {
        if (intent.path.length > 0) {
            transportSettings['path'] = intent.path;
        }
        if (intent.host.length > 0) {
            transportSettings['host'] = intent.host.split(',');
        }
    } else if (intent.transport === 'kcp') {
        if (intent.seed.length > 0) {
            transportSettings['seed'] = intent.seed;
        }
        appendHeader(transportSettings, intent);
    } else if (intent.transport === 'tcp') {
        if (appendHeader(transportSettings, intent)) {
            // V5 的 tcp.stream 只文档化了 acceptProxyProtocol，伪装头按 v4 字段写，需要真机确认
            notes.push('V5 文档没有 tcp 伪装头这个字段，按 v4 写法给出，需要在真机确认');
        }
    } else if (intent.transport === 'quic') {
        if (intent.quicSecurity.length > 0 && intent.quicSecurity !== 'none') {
            transportSettings['security'] = intent.quicSecurity;
        }
        if (intent.quicKey.length > 0) {
            transportSettings['key'] = intent.quicKey;
        }
        appendHeader(transportSettings, intent);
    } else if (intent.transport === 'grpc') {
        // 空的 serviceName 不写：V5 里没有 "/" 这种默认值
        if (intent.serviceName.length > 0 && intent.serviceName !== '/') {
            transportSettings['serviceName'] = intent.serviceName;
        }
    }

    const securitySettings: Record<string, JsonValue> = {};
    if (intent.security === 'tls') {
        if (intent.sni.length > 0) {
            securitySettings['serverName'] = intent.sni;
        }
        if (intent.alpn.length > 0) {
            // V5 里 ALPN 的字段名是 nextProtocol
            securitySettings['nextProtocol'] = intent.alpn;
        }
    }

    const caveat = transportCaveat(intent.transport);
    if (caveat !== undefined && !notes.includes(caveat)) {
        notes.push(caveat);
    }

    const init: StreamObjectInit = {
        transport: intent.transport,
        transportSettings: transportSettings,
        security: intent.security,
    };
    if (Object.keys(securitySettings).length > 0) {
        init.securitySettings = securitySettings;
    }
    return { stream: new StreamObject(init), notes: notes };
}

function appendHeader(settings: Record<string, JsonValue>, intent: StreamIntent): boolean {
    if (intent.headerType.length === 0 || intent.headerType === 'none') {
        return false;
    }
    const header: Record<string, JsonValue> = { 'type': intent.headerType };
    settings['header'] = header;
    return true;
}

// ---------------------------------------------------------------- Outbound 骨架与命名

/**
 * 所有解析器写出的主出站必须是 PROXY_OUTBOUND_TAG：路由规则和 HomeDetail 传的 proxyTag 都指向它，
 * 三处不一致就是静默的路由错误。
 */
export function buildOutbound(protocol: string, settings: Record<string, JsonValue>, stream?: StreamObject): Outbound {
    const outbound: Outbound = {
        protocol: protocol,
        settings: settings,
        sendThrough: '0.0.0.0',
        tag: PROXY_OUTBOUND_TAG,
    };
    if (stream !== undefined) {
        outbound.streamSettings = stream;
    }
    return outbound;
}

/**
 * 命名规则：有 remark 用 remark；没有就造一个认得出的名字（对照 Qv2ray 的兜底），
 * 保证列表里不出现空条目，也避免两条无名节点同名。
 */
export function nameOrFallback(remark: string, protocol: string, address: string, port: number): string {
    const trimmed = remark.trim();
    if (trimmed.length > 0) {
        return trimmed;
    }
    const charset = 'abcdefghijklmnopqrstuvwxyz0123456789';
    let suffix = '';
    for (let i = 0; i < 5; i++) {
        suffix += charset.charAt(Math.floor(Math.random() * charset.length));
    }
    return protocol + '/' + address + ':' + port.toString() + '-' + suffix;
}