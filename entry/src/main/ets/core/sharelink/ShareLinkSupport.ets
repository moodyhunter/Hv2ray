import { util } from '@kit.ArkTS';
import Logger from '../../utils/Logging';
import { IBase64Codec, IShareLinkDecodeResult } from './ShareLinkIO';
import { createShareLinkImporters, decodeWithImporters } from './ShareLinkRegistry';

const TAG = 'core/sharelink';

/**
 * 真机侧的 base64 实现。两个坑只有跑在设备上才会遇到，都已经在实现里避开：
 *   - 输入不是 4 的整数倍时 decodeSync 不报错，而是把余下的字符直接截掉（短一个字节）；
 *   - 输入自带 '=' 时同样按截断处理。
 * 所以先剥掉原有 padding，再按长度补齐成 4 的整数倍，只解一次。
 * base64url（'-'/'_'）先换回标准字母表，对照 Qv2ray 的 SafeBase64Decode。
 */
export class ArkTsBase64Codec implements IBase64Codec {
    public decode(input: string): string | undefined {
        const std = input.replace(/-/g, '+').replace(/_/g, '/').replace(/=+$/, '');
        if (std.length === 0) {
            return '';
        }
        const padding = (4 - (std.length % 4)) % 4;
        try {
            const base64 = new util.Base64Helper();
            const decoder = new util.TextDecoder();
            return decoder.decodeToString(base64.decodeSync(std + '='.repeat(padding)));
        } catch (err) {
            return undefined;
        }
    }
}

const CODEC = new ArkTsBase64Codec();
const DEFAULT_IMPORTERS = createShareLinkImporters(CODEC);

/** 给订阅正文用的 base64 解码（含 base64url 与缺 padding 的输入）。 */
export function decodeBase64(input: string): string | undefined {
    return CODEC.decode(input);
}

/**
 * 解析一条分享链接。结果里的 reason / notes 一定要回传给调用方（UI 会显示），
 * 日志只是同一份信息的另一份拷贝，方便事后排查。
 */
export function decodeShareLink(link: string): IShareLinkDecodeResult {
    const result = decodeWithImporters(DEFAULT_IMPORTERS, link);
    if (!result.ok) {
        Logger.Error(TAG, `rejected ${truncateForLog(link)}: ${result.reason}`);
    }
    for (const note of result.notes) {
        Logger.Warn(TAG, `${truncateForLog(link)}: ${note}`);
    }
    return result;
}

function truncateForLog(link: string): string {
    const head = link.length > 48 ? link.substring(0, 48) + '…' : link;
    return head;
}