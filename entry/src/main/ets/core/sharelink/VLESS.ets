import { IShareLinkDecodeResult, IShareLinkImporter, acceptLink, rejectLink } from './ShareLinkIO';
import { JsonValue } from '../config/Config';
import {
    StreamIntent,
    VLESS_PARAMS,
    applyLinkParams,
    buildOutbound,
    buildStream,
    getParam,
    isSupportedTransport,
    isUuid,
    linkKind,
    nameOrFallback,
    normalizeTransport,
    parseLink,
    parseQuery,
    requireEndpoint,
} from './LinkParsing';

/**
 * vless://<uuid>@<host>:<port>?type=<transport>&…[#remark]
 * 参数名表在 VLESS_PARAMS（与 vmess URL 形态只差键名）。产物是 V5 的扁平 settings。
 *
 * 注意与 vmess 旧格式的差别：旧格式对脏值兜底，URL 形态则直接拒绝——
 * 因为这类链接的每个键都是显式给出的，折成别的取值只会得到一个行为不同、又没人说明的节点。
 */
export class VLESSShareLinkImporter implements IShareLinkImporter {
    public readonly name: string = 'vless';

    matcher(link: string): boolean {
        return linkKind(link) === 'vless';
    }

    decode(link: string): IShareLinkDecodeResult {
        // 唯一的提示出口是 intent.notes（见 buildStream）；另建 sink 会丢掉折叠说明
        const intent = new StreamIntent();
        const notes = intent.notes;
        const parsed = parseLink(link);
        if (parsed === undefined) {
            return rejectLink('vless 链接形式不合法');
        }

        const endpoint = requireEndpoint(parsed.host, parsed.port, (text: string): void => notes.add(text));
        if (endpoint === undefined) {
            return rejectLink(notes.asList().join('；'));
        }

        const uuid = parsed.userInfo.trim();
        if (uuid.length === 0) {
            return rejectLink('vless 链接缺少用户 ID');
        }
        if (!isUuid(uuid)) {
            notes.add('用户 ID 不是标准 UUID 形式，已按原样写入');
        }

        const params = parseQuery(parsed.query);
        const transport = normalizeTransport(getParam(params, 'type', 'tcp'));
        if (!isSupportedTransport(transport)) {
            return rejectLink(`vless 链接要求的不支持的传输类型 "${transport}" 在本工程里没有实现`);
        }

        intent.transport = transport;
        applyLinkParams(params, VLESS_PARAMS, intent);
        if (intent.security !== 'none' && intent.security !== 'tls') {
            // xtls / reality 属于 Xray 那一支，V2Fly 的 V5 里没有对应实现
            return rejectLink(`vless 链接要求的传输安全 "${intent.security}" 在 V2Fly 的 V5 里没有实现`);
        }

        const settings: Record<string, JsonValue> = {
            'address': endpoint.address,
            'port': endpoint.port,
            'uuid': uuid,
        };
        const built = buildStream(intent);
        const outbound = buildOutbound('vless', settings, built.stream);
        const name = nameOrFallback(parsed.remark, 'vless', endpoint.address, endpoint.port);
        return acceptLink({ name: name, outbound: outbound }, built.notes, '');
    }
}