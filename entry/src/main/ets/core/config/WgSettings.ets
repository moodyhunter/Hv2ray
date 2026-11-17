// SPDX-License-Identifier: GPL-3.0-or-later
import { ISerializable } from "../common/ISerializable";
import { IWgParams } from "./WgParams";

/**
 * User-editable WireGuard parameters, persisted in settings.json.
 * 'routes' are CIDR notations ("10.0.0.0/24") used both as the peer's
 * allowedIPs and as the local stack routes / geoip matching set.
 *
 * Keys, endpoints and addresses default to empty on purpose so that no
 * personal WireGuard information ends up in the source; they are filled in
 * the Settings page. Only protocol-neutral values keep a default.
 * 字段形状由 WgParams.ets 的 IWgParams 定义——生成配置的一侧只认那个接口。
 */
export class WireGuardSettings extends ISerializable implements IWgParams {
    privateKey: string = '';
    peerPublicKey: string = '';
    peerEndpoint: string = '';
    localIp: string = '';
    mtu: number = 1420;
    keepaliveInterval: number = 25;
    routes: string[] = [];

    constructor() {
        super('WireGuardSettings');
    }

    protected doSerialize(): object {
        const result: object = new Object();
        result['privateKey'] = this.privateKey;
        result['peerPublicKey'] = this.peerPublicKey;
        result['peerEndpoint'] = this.peerEndpoint;
        result['localIp'] = this.localIp;
        result['mtu'] = this.mtu;
        result['keepaliveInterval'] = this.keepaliveInterval;
        result['routes'] = this.routes;
        return result;
    }

    protected doFill(input: object): void {
        if (input === undefined) {
            return;
        }
        if (typeof input['privateKey'] === 'string') {
            this.privateKey = input['privateKey'] as string;
        }
        if (typeof input['peerPublicKey'] === 'string') {
            this.peerPublicKey = input['peerPublicKey'] as string;
        }
        if (typeof input['peerEndpoint'] === 'string') {
            this.peerEndpoint = input['peerEndpoint'] as string;
        }
        if (typeof input['localIp'] === 'string') {
            this.localIp = input['localIp'] as string;
        }
        if (typeof input['mtu'] === 'number') {
            this.mtu = input['mtu'] as number;
        }
        if (typeof input['keepaliveInterval'] === 'number') {
            this.keepaliveInterval = input['keepaliveInterval'] as number;
        }
        if (input['routes'] !== undefined) {
            const routes = input['routes'] as string[];
            this.routes = [];
            for (const route of routes) {
                if (typeof route === 'string' && route.length > 0) {
                    this.routes.push(route);
                }
            }
        }
    }
}
