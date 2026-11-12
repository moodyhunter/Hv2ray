import { IShareLinkDecodeResult, IShareLinkImporter, acceptLink, rejectLink } from './ShareLinkIO';
import { JsonValue } from '../config/Config';
import { LinkNotes, buildOutbound, linkKind, nameOrFallback, parseLink, requireEndpoint } from './LinkParsing';

/**
 * socks://<user>:<pass>@<host>:<port> 与 http://…
 * 对应 Qv2ray 内置协议插件的 SupportedLinkPrefixes = {"http","socks"}。
 *
 * V2Fly 的 V5 文档里这两个出站只有 address/port，没有认证字段：带凭据的链接直接不导入，
 * 而不是造一个必然连不上的节点。
 */
export class SocksHttpShareLinkImporter implements IShareLinkImporter {
    public readonly name: string;
    private readonly kind: string;
    private readonly protocol: string;

    constructor(kind: string, protocol: string) {
        this.kind = kind;
        this.protocol = protocol;
        this.name = protocol;
    }

    matcher(link: string): boolean {
        return linkKind(link) === this.kind;
    }

    decode(link: string): IShareLinkDecodeResult {
        const notes = new LinkNotes();
        const parsed = parseLink(link);
        if (parsed === undefined) {
            return rejectLink(`${this.protocol} 链接形式不合法`);
        }

        const endpoint = requireEndpoint(parsed.host, parsed.port, (text: string): void => notes.add(text));
        if (endpoint === undefined) {
            return rejectLink(notes.asList().join('；'));
        }
        if (parsed.userInfo.length > 0) {
            return rejectLink(`${this.protocol} 链接带了用户名/密码，但 V2Fly 的 V5 配置里这个出站没有认证字段，无法表达`);
        }

        const settings: Record<string, JsonValue> = {
            'address': endpoint.address,
            'port': endpoint.port,
        };
        // 这些协议没有传输层，不凭空造 streamSettings
        const outbound = buildOutbound(this.protocol, settings);
        const name = nameOrFallback(parsed.remark, this.protocol, endpoint.address, endpoint.port);
        return acceptLink({ name: name, outbound: outbound }, notes.asList(), '');
    }
}