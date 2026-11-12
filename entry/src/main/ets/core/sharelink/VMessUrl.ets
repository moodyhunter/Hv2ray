import { IShareLinkDecodeResult, IShareLinkImporter, acceptLink, rejectLink } from './ShareLinkIO';
import { JsonValue } from '../config/Config';
import {
    StreamIntent,
    VMESS_URL_PARAMS,
    applyLinkParams,
    buildOutbound,
    buildStream,
    isSupportedTransport,
    linkKind,
    nameOrFallback,
    normalizeTransport,
    parseLink,
    parseQuery,
    requireEndpoint,
    splitUuidAlterId,
} from './LinkParsing';

/**
 * vmess://<transport>[+tls]:<uuid>-<alterId>@<host>:<port>/?<query>[#remark]
 * 即 Qv2ray 的 vmess_new 形态。判据是"vmess:// 且 authority 里含 '@'"（见 linkKind）。
 */
export class VMessUrlShareLinkImporter implements IShareLinkImporter {
    public readonly name: string = 'vmess-url';

    matcher(link: string): boolean {
        return linkKind(link) === 'vmess-url';
    }

    decode(link: string): IShareLinkDecodeResult {
        // 唯一的提示出口是 intent.notes（见 buildStream）；另建 sink 会丢掉折叠说明
        const intent = new StreamIntent();
        const notes = intent.notes;
        const parsed = parseLink(link);
        if (parsed === undefined) {
            return rejectLink('vmess（URL 形态）链接形式不合法');
        }

        const endpoint = requireEndpoint(parsed.host, parsed.port, (text: string): void => notes.add(text));
        if (endpoint === undefined) {
            return rejectLink(notes.asList().join('；'));
        }

        // userInfo 是 <transport>[+tls]:<uuid>-<alterId>
        const colonPos = parsed.userInfo.indexOf(':');
        if (colonPos <= 0) {
            return rejectLink('vmess（URL 形态）链接缺少 "<传输>:<用户 ID>" 部分');
        }
        const netPart = parsed.userInfo.substring(0, colonPos);

        let transport = '';
        let useTls = false;
        for (const token of netPart.split('+')) {
            if (token === 'tls') {
                useTls = true;
            } else {
                transport = normalizeTransport(token);
            }
        }
        if (!isSupportedTransport(transport)) {
            return rejectLink(`vmess（URL 形态）链接要求的传输类型 "${netPart}" 在本工程里没有实现`);
        }

        const credential = splitUuidAlterId(parsed.userInfo.substring(colonPos + 1),
            (text: string): void => notes.add(text));
        if (credential === undefined) {
            return rejectLink(notes.asList().join('；'));
        }
        if (credential.alterId !== 0) {
            // V5 的 VMess 出站只有 address/port/uuid，alterId 没有落点
            notes.add('链接里的 alterId 在 V5 的 VMess 出站里没有落点，已忽略（VMess AEAD 是唯一行为）');
        }

        intent.transport = transport;
        if (useTls) {
            intent.security = 'tls';
        }
        applyLinkParams(parseQuery(parsed.query), VMESS_URL_PARAMS, intent);

        const settings: Record<string, JsonValue> = {
            'address': endpoint.address,
            'port': endpoint.port,
            'uuid': credential.uuid,
        };
        const built = buildStream(intent);
        const outbound = buildOutbound('vmess', settings, built.stream);
        const name = nameOrFallback(parsed.remark, 'vmess', endpoint.address, endpoint.port);
        return acceptLink({ name: name, outbound: outbound }, built.notes, '');
    }
}