import { IBase64Codec, IShareLinkDecodeResult, IShareLinkImporter, acceptLink, rejectLink } from './ShareLinkIO';
import { JsonValue } from '../config/Config';
import {
    LinkNotes,
    buildOutbound,
    linkKind,
    nameOrFallback,
    parseLink,
    percentDecode,
    requireEndpoint,
} from './LinkParsing';

interface SsTarget {
    method: string;
    password: string;
    address: string;
    port: number;
}

/**
 * ss:// 的两种写法都要吃（对照 Qv2ray 的 serialization/ss.cpp）：
 *   旧式    ss://<base64(method:password@host:port)>[#remark]
 *   SIP002  ss://<base64(method:password)>@<host>:<port>[#remark]
 * 产物是 V5 的扁平 settings（address/port/method/password）。SIP003 的 ?plugin= 不在这里认领（见 linkKind）。
 */
export class ShadowsocksShareLinkImporter implements IShareLinkImporter {
    public readonly name: string = 'shadowsocks';
    private readonly codec: IBase64Codec;

    constructor(codec: IBase64Codec) {
        this.codec = codec;
    }

    matcher(link: string): boolean {
        return linkKind(link) === 'ss';
    }

    decode(link: string): IShareLinkDecodeResult {
        const notes = new LinkNotes();
        const body = link.trim().substring('ss://'.length);

        // fragment 从第一个 '#' 开始（与 parseLink 一致），base64 字母表里没有 '#'
        let payload = body;
        let remark = '';
        const fragmentPos = payload.indexOf('#');
        if (fragmentPos >= 0) {
            remark = percentDecode(payload.substring(fragmentPos + 1));
            payload = payload.substring(0, fragmentPos);
        }

        const target = payload.includes('@') ? this.readSip002(payload) : this.readLegacy(payload);
        if (target === undefined) {
            return rejectLink('ss 链接的载荷结构不对（method:password 与 host:port 都必需）');
        }
        const endpoint = requireEndpoint(target.address, target.port, (text: string): void => notes.add(text));
        if (endpoint === undefined) {
            return rejectLink(notes.asList().join('；'));
        }
        if (target.method.length === 0) {
            return rejectLink('ss 链接缺少加密方法');
        }

        const settings: Record<string, JsonValue> = {
            'address': endpoint.address,
            'port': endpoint.port,
            'method': target.method,
            'password': target.password,
        };
        const outbound = buildOutbound('shadowsocks', settings);
        const name = nameOrFallback(remark, 'shadowsocks', endpoint.address, endpoint.port);
        return acceptLink({ name: name, outbound: outbound }, notes.asList(), '');
    }

    private readSip002(payload: string): SsTarget | undefined {
        const parsed = parseLink('ss://' + payload);
        if (parsed === undefined) {
            return undefined;
        }
        const credentials = this.codec.decode(parsed.userInfo);
        if (credentials === undefined) {
            return undefined;
        }
        // method 只按第一个 ':' 切；密码里的 ':'、'@'、'#' 都属于密码
        const colonPos = credentials.indexOf(':');
        if (colonPos < 0) {
            return undefined;
        }
        return {
            method: credentials.substring(0, colonPos),
            password: credentials.substring(colonPos + 1),
            address: parsed.host,
            port: parsed.port,
        };
    }

    private readLegacy(payload: string): SsTarget | undefined {
        const decoded = this.codec.decode(payload);
        if (decoded === undefined) {
            return undefined;
        }
        const colonPos = decoded.indexOf(':');
        if (colonPos < 0) {
            return undefined;
        }
        const method = decoded.substring(0, colonPos);
        let rest = decoded.substring(colonPos + 1);
        const atPos = rest.lastIndexOf('@');
        if (atPos < 0) {
            return undefined;
        }
        const password = rest.substring(0, atPos);
        rest = rest.substring(atPos + 1);
        const hostColon = rest.lastIndexOf(':');
        if (hostColon < 0) {
            return undefined;
        }
        const port = Number.parseInt(rest.substring(hostColon + 1), 10);
        return {
            method: method,
            password: password,
            address: rest.substring(0, hostColon),
            port: Number.isNaN(port) ? 0 : port,
        };
    }
}