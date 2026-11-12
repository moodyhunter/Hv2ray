import { IBase64Codec, IShareLinkDecodeResult, IShareLinkImporter, rejectLink } from './ShareLinkIO';
import { VMessShareLinkImporter } from './VMess';
import { VMessUrlShareLinkImporter } from './VMessUrl';
import { VLESSShareLinkImporter } from './VLESS';
import { ShadowsocksShareLinkImporter } from './Shadowsocks';
import { SocksHttpShareLinkImporter } from './SocksHttp';
import { SsdShareLinkImporter } from './SSD';

/**
 * 解析器注册表（纯逻辑，不 import 系统 API）：新增一种链接只需要在这里加一行。
 *
 * 分派规则照搬 Qv2ray 的 ConvertConfigFromString：谁认领谁负责。matcher 命中但解不出来，
 * 直接带原因返回，不让后面的解析器再抢一次——否则会给出更难懂的错误。
 */
export function createShareLinkImporters(codec: IBase64Codec): IShareLinkImporter[] {
    return [
        new VMessShareLinkImporter(codec),
        new VMessUrlShareLinkImporter(),
        new VLESSShareLinkImporter(),
        new ShadowsocksShareLinkImporter(codec),
        new SsdShareLinkImporter(codec),
        new SocksHttpShareLinkImporter('socks', 'socks'),
        new SocksHttpShareLinkImporter('http', 'http'),
    ];
}

export function decodeWithImporters(importers: IShareLinkImporter[], link: string): IShareLinkDecodeResult {
    const trimmed = link.trim();
    for (const importer of importers) {
        if (!importer.matcher(trimmed)) {
            continue;
        }
        return importer.decode(trimmed);
    }
    return rejectLink('没有解析器认领这条链接（不支持的链接格式）');
}