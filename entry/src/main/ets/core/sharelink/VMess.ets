// Credit: gcc & DuckSoft from Qv2ray Workgroup

import { IBase64Codec, IShareLinkDecodeResult, IShareLinkImporter, acceptLink, rejectLink } from './ShareLinkIO';
import { JsonValue } from '../config/Config';
import {
    HEADER_TYPES,
    LinkNotes,
    SCY_VALUES,
    StreamIntent,
    TLS_VALUES,
    buildOutbound,
    buildStream,
    isUuid,
    linkKind,
    nameOrFallback,
    pickValue,
    requireEndpoint,
    resolveTransport,
} from './LinkParsing';

interface ILegacyVMessLink {
    v?: number | string;
    ps?: string; // 节点名；现实里的链接有相当一部分不带它，缺了就按 nameOrFallback 造名字
    add: string; // 服务器地址
    port: string | number;
    id: string; // uuid
    aid?: string | number; // alterId
    alterId?: string | number; // 有些链接把这个 key 写成 alterId
    scy?: string; // 加密方式
    net?: string; // 传输
    type?: string; // 伪装头
    host?: string; // ws/http 的 Host；quic 复用它当 security
    path?: string; // ws/http 的 path；quic 的 key；grpc 的 serviceName
    tls?: string; // "tls" | "none"
    sni?: string;
    alpn?: string;
    fp?: string; // 指纹（V2Fly 的 V5 没有落点）
}

/**
 * vmess://<base64(JSON)>，即 v2rayN 那一系的"旧"格式。
 *
 * 它对脏数据很宽容，所以这里的规则是"能折就折，但折了什么必须说明"（对照 Qv2ray 的
 * __vmess_checker__func：取值不在候选列表里就用第一项兜底，而不是整条报错）。
 */
export class VMessShareLinkImporter implements IShareLinkImporter {
    public readonly name: string = 'vmess';
    private readonly codec: IBase64Codec;

    constructor(codec: IBase64Codec) {
        this.codec = codec;
    }

    matcher(link: string): boolean {
        return linkKind(link) === 'vmess';
    }

    decode(link: string): IShareLinkDecodeResult {
        // 唯一的提示出口是 intent.notes：buildStream 只认这一个 sink，
        // 另建一个 LinkNotes 会让"折叠了什么"静默丢掉。
        const intent = new StreamIntent();
        const notes = intent.notes;
        const item = this.parsePayload(link);
        if (item === undefined) {
            return rejectLink('vmess 链接解不出合法的 base64/JSON 载荷');
        }

        const endpoint = requireEndpoint(item.add ?? '', this.toPort(item.port),
            (text: string): void => notes.add(text));
        if (endpoint === undefined) {
            return rejectLink(notes.asList().join('；'));
        }

        const uuid = (item.id ?? '').trim();
        if (uuid.length === 0) {
            return rejectLink('vmess 链接缺少用户 ID');
        }
        if (!isUuid(uuid)) {
            notes.add('用户 ID 不是标准 UUID 形式，已按原样写入');
        }

        const transport = resolveTransport(item.net, notes);
        const host = (item.host ?? '').trim();
        // 旧格式里 path/host 的缺省值按传输而定（quic 的 key 缺省为空，其它是 "/"）
        const path = item.path !== undefined ? item.path : (transport === 'quic' ? '' : '/');

        intent.transport = transport;
        intent.headerType = pickValue(item.type, HEADER_TYPES, '伪装头类型', notes);
        if (transport === 'ws' || transport === 'http') {
            intent.host = host;
            intent.path = path;
        } else if (transport === 'quic') {
            // 旧格式把 quic 的 security/key 复用成了 host/path
            intent.quicSecurity = host.length === 0 ? 'none' : host;
            intent.quicKey = path;
        } else if (transport === 'grpc') {
            intent.serviceName = path;
        } else if (transport === 'kcp') {
            intent.path = path;
        }

        intent.security = pickValue(item.tls, TLS_VALUES, 'TLS 取值', notes);
        if (intent.security === 'tls') {
            let sni = (item.sni ?? '').trim();
            if (sni.length === 0 && host.length > 0 && transport !== 'quic') {
                sni = host;
            }
            intent.sni = sni;
            const alpn = (item.alpn ?? '').trim();
            if (alpn.length > 0) {
                intent.alpn = alpn.split(',');
            }
        }

        this.recordFieldsWithoutLanding(item, notes);

        const settings: Record<string, JsonValue> = {
            'address': endpoint.address,
            'port': endpoint.port,
            'uuid': uuid,
        };
        const built = buildStream(intent);
        const outbound = buildOutbound('vmess', settings, built.stream);
        const name = nameOrFallback(item.ps ?? '', 'vmess', endpoint.address, endpoint.port);
        return acceptLink({ name: name, outbound: outbound }, built.notes, '');
    }

    private toPort(value: string | number | undefined): number {
        if (value === undefined) {
            return 0;
        }
        const port = Number.parseInt(value.toString(), 10);
        return Number.isNaN(port) ? 0 : port;
    }

    private recordFieldsWithoutLanding(item: ILegacyVMessLink, notes: LinkNotes): void {
        // V5 的 VMess 出站只有 address/port/uuid：alterId、scy、fp 都没有落点，只能说明而不是静默丢
        const alterIdRaw = item.aid ?? item.alterId;
        if (alterIdRaw !== undefined && Number.parseInt(alterIdRaw.toString(), 10) !== 0) {
            notes.add('链接里的 alterId 在 V5 的 VMess 出站里没有落点，已忽略（VMess AEAD 是唯一行为）');
        }
        const scy = (item.scy ?? '').trim();
        if (scy.length > 0 && !SCY_VALUES.includes(scy.toLowerCase())) {
            notes.add(`加密方式 "${scy}" 不被支持，V5 里没有对应字段`);
        } else if (scy.toLowerCase() !== 'auto' && scy.length > 0) {
            notes.add('链接里的 scy 在 V5 的 VMess 出站里没有落点，已忽略');
        }
        if ((item.fp ?? '').trim().length > 0) {
            notes.add('链接里的 fp（指纹）属于 Xray 分支，V2Fly 的 V5 没有落点，已忽略');
        }
    }

    private parsePayload(link: string): ILegacyVMessLink | undefined {
        const mainPart = link.trim().substring('vmess://'.length);
        const decoded = this.codec.decode(mainPart);
        if (decoded === undefined) {
            return undefined;
        }

        let item: ILegacyVMessLink;
        try {
            item = JSON.parse(decoded) as ILegacyVMessLink;
        } catch (err) {
            return undefined;
        }
        if (item === undefined || item === null) {
            return undefined;
        }

        if (item.v === undefined && (item.net === 'ws' || item.net === 'h2')) {
            // vmess v1：host 里塞的是 "path;host"，拆回两个字段（对照 Qv2ray 的升级分支）
            const parts = (item.host ?? '').replace(/ /g, '').split(';');
            if (parts.length === 1) {
                item.path = parts[0];
                item.host = '';
            } else if (parts.length === 2) {
                item.path = parts[0];
                item.host = parts[1];
            } else {
                item.path = '/';
                item.host = '';
            }
        }
        return item;
    }
}