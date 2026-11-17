// SPDX-License-Identifier: GPL-3.0-or-later

/**
 * WireGuard 出站的参数形状与 CIDR 解析。放在不 import 系统 API 的那一层是有原因的（这条界线与后缀无关）：
 * 生成内核配置的一侧（core/config/Generation.ets）要用它，而那一侧必须保持纯——
 * 决策与副作用分开，覆盖它的用例不用准备任何设备状态。所以不能经由
 * WgSettings.ets（→ ISerializable → hilog）或 utils/Common.ets（→ @kit.ArkTS）绕回系统 API。
 * 持久化类是 WireGuardSettings，它 implements 这里的接口；两边共用的只有这份形状。
 */
import type { CIDRObject } from "./Config";

export interface IWgParams {
    privateKey: string;
    peerPublicKey: string;
    peerEndpoint: string;
    localIp: string;
    mtu: number;
    keepaliveInterval: number;
    routes: string[];
}

/** 自带十进制校验：不 import Utils，那会把 @kit.ArkTS 拖进这条依赖链。 */
function isUnsignedDecimal(input: string): boolean {
    if (input.length === 0) {
        return false;
    }
    for (let i = 0; i < input.length; i++) {
        const char = input.charAt(i);
        if (char < '0' || char > '9') {
            return false;
        }
    }
    return true;
}

/**
 * Parses a CIDR notation ("100.64.0.0/10") into the config object used by
 * the WireGuard outbound. Returns undefined for anything malformed.
 */
export function parseCidr(cidr: string): CIDRObject | undefined {
    const separator = cidr.indexOf('/');
    if (separator < 0) {
        return undefined;
    }

    const ipAddr = cidr.substring(0, separator)
        .trim();
    const prefixText = cidr.substring(separator + 1)
        .trim();
    if (ipAddr.length === 0 || !isUnsignedDecimal(prefixText)) {
        return undefined;
    }

    // A colon in the address is the only marker of an IPv6 prefix range here.
    const maxPrefix = ipAddr.indexOf(':') >= 0 ? 128 : 32;
    const prefix = parseInt(prefixText);
    if (prefix > maxPrefix) {
        return undefined;
    }

    return { ipAddr: ipAddr, prefix: prefix };
}
