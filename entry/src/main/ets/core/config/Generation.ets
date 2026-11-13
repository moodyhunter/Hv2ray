import { CIDRObject, ConfigRoot, GeoIP, Inbound, JsonValue, Outbound } from "./Config";
import {
    API_INBOUND_TAG,
    API_OUTBOUND_TAG,
    DIRECT_OUTBOUND_TAG,
    GEOIP_PATH,
    GEOSITE_PATH,
    HTTP_INBOUND_TAG,
    STATS_PORT,
    TUN_INBOUND_TAG,
    WG_OUTBOUND_TAG,
} from "./ConfigTags";
import { IWgParams, parseCidr } from "./WgParams";

export const TUN_INTERFACE_MTU = 1500;

/**
 * 在持久化的连接配置上追加运行期需要的入站/出站与规则。
 *
 * 这里不发日志：本文件必须保持纯（不 import hilog / fs / @kit.ArkTS），
 * 生成结果才能在不碰设备状态的情况下被 entry/src/ohosTest/ets/test/LaunchPlan.test.ets 覆盖。
 * 跳过或忽略了什么一律进 notes，由调用方（core/vpnlaunch/VpnLauncher.ets）落日志。
 */
export class ConfigurationBuilder {
    private configRoot: Required<ConfigRoot>;
    /** 生成过程中折叠或丢弃的东西，措辞与 sharelink 的 notes 一致。 */
    public readonly notes: string[] = [];

    constructor(input: ConfigRoot) {
        // structuredClone 在本工程 SDK 的 ArkTS 里不存在（Cannot find name 'structuredClone'），
        // 所以这里只能用 JSON 往返做深拷贝；code-linter 的 bad-deep-clone-check 因此消不掉。
        const configRoot: ConfigRoot = JSON.parse(JSON.stringify(input));
        if (configRoot.inbounds === undefined) {
            configRoot.inbounds = [];
        }
        if (configRoot.outbounds === undefined) {
            configRoot.outbounds = [];
        }
        if (configRoot.router === undefined) {
            configRoot.router = { domainStrategy: 'IpIfNonMatch', rule: [] };
        }
        if (configRoot.services === undefined) {
            configRoot.services = {};
        }
        this.configRoot = configRoot as Required<ConfigRoot>;
    }

    addStatsApi(): void {
        const statsInbound: Inbound = {
            listen: '127.0.0.1',
            port: STATS_PORT,
            settings: {
                'networks': ['TCP'],
                "address": "127.0.0.1"
            },
            protocol: 'dokodemo-door',
            tag: API_INBOUND_TAG,
        };

        const commander: Record<string, JsonValue> = {
            'name': ['stats'],
            'tag': API_OUTBOUND_TAG,
        };
        const policy: Record<string, JsonValue> = {
            'system': {
                'stats': {
                    "inboundUplink": true,
                    "inboundDownlink": true,
                    "outboundUplink": true,
                    "outboundDownlink": true,
                }
            },
        };


        this.configRoot.inbounds.push(statsInbound);
        this.configRoot.services['commander'] = commander;
        this.configRoot.services['stats'] = {};
        this.configRoot.services['policy'] = policy;
        this.configRoot.router.rule.unshift({
            tag: API_OUTBOUND_TAG,
            inboundTag: [API_INBOUND_TAG]
        });

    }

    addTunInbound(fdPlaceholder: string) {
        this.configRoot.services['tun'] = {
            "name": fdPlaceholder,
            "mtu": TUN_INTERFACE_MTU,
            "tag": TUN_INBOUND_TAG,
            "ips": [
                {
                    "ip": [192, 18, 0, 1],
                    "prefix": 24
                }
            ],
            "routes": [
                {
                    "ip": [0, 0, 0, 0],
                    "prefix": 0
                }
            ],
            "enablePromiscuousMode": true,
            "enableSpoofing": true,
            "sniffingSettings": {
                enabled: true,
                destinationOverride: ["http", "tls", "quic"],
                metadataOnly: false,
            }
        };
    }

    addHttpInbound(): void {
        const httpInbound: Inbound = {
            protocol: 'http',
            tag: HTTP_INBOUND_TAG,
            listen: '0.0.0.0',
            port: STATS_PORT
        };
        this.configRoot.inbounds.push(httpInbound);
    }

    addFreedomOutbound(prepend: boolean = false): void {
        const directOutbound: Outbound = {
            protocol: 'freedom',
            tag: DIRECT_OUTBOUND_TAG,
            settings: {}
        };
        if (prepend) {
            this.configRoot.outbounds.unshift(directOutbound);
        } else {
            this.configRoot.outbounds.push(directOutbound);
        }
    }

    addRules(): void {
        // return;
        this.configRoot.router.rule.push({
            tag: DIRECT_OUTBOUND_TAG,
            inboundTag: [TUN_INBOUND_TAG],
            geoDomain: [{
                code: 'cn',
                filePath: GEOSITE_PATH,
            }]
        });
        this.configRoot.router.rule.push({
            tag: DIRECT_OUTBOUND_TAG,
            inboundTag: [TUN_INBOUND_TAG],
            geoip: [{
                code: 'cn',
                filePath: GEOIP_PATH,
            }]
        });
    }

    addWireguard(wg: IWgParams): void {
        if (wg.privateKey.length === 0 || wg.peerPublicKey.length === 0
            || wg.peerEndpoint.length === 0 || wg.localIp.length === 0) {
            // WireGuard is not configured yet; handing the kernel an empty key or
            // endpoint would fail when the outbound starts.
            this.notes.push(`WireGuard 参数不完整，已跳过 ${WG_OUTBOUND_TAG}`);
            return;
        }

        const CIDRs: CIDRObject[] = [];
        for (const route of wg.routes) {
            const cidr = parseCidr(route);
            if (cidr === undefined) {
                this.notes.push(`路由 "${route}" 不是合法的 CIDR，已忽略`);
                continue;
            }
            CIDRs.push(cidr);
        }
        if (CIDRs.length === 0) {
            // Without routes there is nothing to steer into the WireGuard outbound.
            this.notes.push(`没有可用的 WireGuard 路由，已跳过 ${WG_OUTBOUND_TAG}`);
            return;
        }

        this.configRoot.outbounds.push({
            tag: WG_OUTBOUND_TAG,
            protocol: 'wireguard',
            settings: {
                "wgDevice": {
                    "privateKey": wg.privateKey,
                    "mtu": wg.mtu,
                    "peers": [
                        {
                            "publicKey": wg.peerPublicKey,
                            "endpoint": wg.peerEndpoint,
                            "allowedIps": CIDRs.map((cidr: CIDRObject) => {
                                return `${cidr.ipAddr}/${cidr.prefix}`;
                            }),
                            "persistentKeepaliveInterval": wg.keepaliveInterval
                        }
                    ]
                },
                "stack": {
                    "mtu": wg.mtu,
                    "ips": [
                        { "ipAddr": wg.localIp, "prefix": 32 },
                    ],
                    "routes": CIDRs,
                    "dualStackUdp": true
                },
                "listenOnSystemNetwork": true,
                "domainStrategy": "USE_IP"
            },
        });

        const gepIp: GeoIP = {
            cidr: CIDRs,
            filePath: ''
        };
        this.configRoot.router.rule.unshift({
            inboundTag: [TUN_INBOUND_TAG],
            tag: WG_OUTBOUND_TAG,
            geoip: [gepIp]
        })

    }

    build(): ConfigRoot {
        return this.configRoot;
    }
}
