import { IBase64Codec, IShareLinkConnection, IShareLinkDecodeResult, IShareLinkImporter, acceptLinks, rejectLink } from './ShareLinkIO';
import { JsonValue } from '../config/Config';
import { LinkNotes, buildOutbound, linkKind } from './LinkParsing';

interface SsdServer {
    server: string;
    port?: number;
    remarks?: string;
    ratio?: number;
}

interface SsdDocument {
    airport: string;
    port: number;
    encryption: string;
    password: string;
    servers: SsdServer[];
}

/**
 * ssd://<base64(JSON)>：一条链接就是一整个"机场"，产出 N 个节点并带出一个新分组名（airport）。
 * 对照 Qv2ray 的 serialization/ssd.cpp——它自己也标注了 deprecated，这里保留只是为了不丢历史链接。
 *
 * 校验强度和 Qv2ray 一致：根对象严格（任一项不合格整条拒绝），单个 server 宽松（跳过并记说明）。
 */
export class SsdShareLinkImporter implements IShareLinkImporter {
    public readonly name: string = 'ssd';
    private readonly codec: IBase64Codec;

    constructor(codec: IBase64Codec) {
        this.codec = codec;
    }

    matcher(link: string): boolean {
        return linkKind(link) === 'ssd';
    }

    decode(link: string): IShareLinkDecodeResult {
        const notes = new LinkNotes();
        const body = link.trim().substring('ssd://'.length);
        const decoded = this.codec.decode(body);
        if (decoded === undefined) {
            return rejectLink('ssd 链接解不出合法的 base64 载荷');
        }

        let doc: SsdDocument;
        try {
            doc = JSON.parse(decoded) as SsdDocument;
        } catch (err) {
            return rejectLink('ssd 链接的载荷不是合法的 JSON');
        }

        const airport = (doc.airport ?? '').trim();
        if (airport.length === 0) {
            return rejectLink('ssd 链接缺少 airport');
        }
        const port = Number.parseInt((doc.port ?? 0).toString(), 10);
        if (Number.isNaN(port) || port <= 0 || port > 65535) {
            return rejectLink('ssd 链接的 port 不是合法端口');
        }
        const method = (doc.encryption ?? '').trim();
        if (method.length === 0) {
            return rejectLink('ssd 链接缺少 encryption');
        }
        if (method.toLowerCase() === 'rc4-md5') {
            return rejectLink('ssd 链接使用了 rc4-md5，V2Fly 的内核不支持');
        }
        const password = (doc.password ?? '').toString();
        if (!Array.isArray(doc.servers)) {
            return rejectLink('ssd 链接缺少 servers 数组');
        }

        const connections: IShareLinkConnection[] = [];
        for (const server of doc.servers) {
            if (server === null || server === undefined || typeof server !== 'object') {
                notes.add('跳过了一个不是对象的 server 项');
                continue;
            }
            const address = (server.server ?? '').trim();
            if (address.length === 0) {
                notes.add('跳过了一个缺少 server 地址的节点');
                continue;
            }
            // 局部默认值：port 缺省用全局值，非法也回落；remarks 缺省用 address:port；ratio 缺省 1
            let serverPort = Number.parseInt((server.port ?? port).toString(), 10);
            if (Number.isNaN(serverPort) || serverPort <= 0 || serverPort > 65535) {
                serverPort = port;
            }
            const nodeName = (server.remarks ?? '').trim();
            const ratio = Number.parseFloat((server.ratio ?? 1).toString());
            const safeRatio = Number.isNaN(ratio) ? 1 : ratio;
            const name = nodeName.length > 0
                ? `${airport} - ${nodeName} (rate ${safeRatio})`
                : `${airport} - ${address}:${serverPort} (rate ${safeRatio})`;

            const settings: Record<string, JsonValue> = {
                'address': address,
                'port': serverPort,
                'method': method,
                'password': password,
            };
            connections.push({ name: name, outbound: buildOutbound('shadowsocks', settings) });
        }

        if (connections.length === 0) {
            return rejectLink(`ssd 链接里没有任何可用节点（${notes.asList().join('；')}）`);
        }
        return acceptLinks(connections, notes.asList(), airport);
    }
}