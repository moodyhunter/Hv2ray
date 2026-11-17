// SPDX-License-Identifier: GPL-3.0-or-later

/**
 * 配置里所有 tag、端口与资源路径的单一来源。
 *
 * 这些字面量以前散在 sharelink 的每个解析器、Generation 与 HomeDetail 里（'outbound' 有 6 处、
 * 'direct' 4 处、18888 两处）。它们是一组互相引用的契约：路由规则用 tag 指向出站，
 * 出站 tag 与 want 参数里的 proxyTag/directTag 也必须一致——改一处没改另一处就是静默的路由错误。
 */

// 用户选中的那条连接的主出站；分享链接解析器写的必须是这个值。
export const PROXY_OUTBOUND_TAG = 'outbound';
// 直连出站（Generation.addFreedomOutbound 与规则里的 direct 目标）。
export const DIRECT_OUTBOUND_TAG = 'direct';
// WireGuard 出站。
export const WG_OUTBOUND_TAG = 'wg-outbound';
// Stats API 相关的入站/出站。
export const API_INBOUND_TAG = 'api-inbound';
export const API_OUTBOUND_TAG = 'api-outbound';
// TUN 入站 tag（VpnAbility 建好接口后由 Generation 填占位符）。
export const TUN_INBOUND_TAG = 'tun';
// 本地 HTTP 入站（浏览器转发用）。
export const HTTP_INBOUND_TAG = 'http-in';

// Stats 端口：inbounds 里是字符串，传给 VCoreManager 的是数字，两处必须同源。
export const STATS_PORT = '18888';
export const STATS_PORT_VALUE = 18888;

// geo 数据文件落在应用沙箱里；V2Fly 的 V5 需要在规则里显式给出 filePath。
export const GEOSITE_PATH = '/data/storage/el2/base/files/geosite.dat';
export const GEOIP_PATH = '/data/storage/el2/base/files/geoip.dat';
