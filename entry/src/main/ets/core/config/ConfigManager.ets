import { application } from "@kit.AbilityKit";
import { DEBUG } from "BuildProfile";
import Logger from "../../utils/Logging";
import fs from '@ohos.file.fs';
import { ConfigRoot } from "./Config";
import { IGroup, loadFromFile, saveToFile } from "./ConfigCommon";
import { Ctor } from "../common/SerializableTypes";
import { ISerializable } from "../common/ISerializable";
import { Connection } from "./Connection";
import { WireGuardSettings } from "./WgSettings";
import { CONNECTIONS_DIR, GROUPS_FILE, SETTINGS_FILE } from "../backup/BackupModel";

const TAG = 'config/ConfigManager';
const CONFIG_FILES_PATH_PREFIX = DEBUG ? 'config-debug' : 'config';

/** 一条待导入的连接：名字 + 完整内核配置。 */
export interface IImportedConnection {
    name: string;
    content: ConfigRoot;
}

export interface IImportSummary {
    created: number;
    updated: number;
    skipped: number;
}

class Hv2rayConfigRoot extends ISerializable {
    groups: IGroup[];
    connections: Connection[];

    constructor() {
        super('Hv2rayConfigRoot');
        this.groups = [];
        this.connections = [];
    }

    protected doSerialize(): object {
        const obj: object = new Object;
        obj['groups'] = this.groups;
        obj['connections'] = this.connections.map(connection => connection.Serialize());
        return obj;
    }

    protected doFill(input: object): void {
        this.groups = input['groups'] as IGroup[];
        const arrayObj = input['connections'] as object[];
        for (let i = 0; i < arrayObj.length; i++) {
            const obj = arrayObj[i] as object;
            const conn = new Connection();
            conn.Fill(obj);
            this.connections.push(conn);
        }
    }
}

function generateRandomString(length: number = 16) {
    const characters = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';
    let result = '';
    for (let i = 0; i < length; i++) {
        result += characters.charAt(Math.floor(Math.random() * characters.length));
    }
    return result;
}

/**
 * Notified whenever the in-memory group/connection set changes, so UI that keeps a
 * derived view of it (the group list on the Home page) can rebuild that view.
 */
export type ConfigChangeListener = () => void;

@ObservedV2
export class ConfigManagerImpl {
    private configPathBase: string = '/data/storage/el2/base/files/' + CONFIG_FILES_PATH_PREFIX;
    @Trace private groups: Map<string, IGroup> = new Map();
    @Trace private connections: Map<string, Connection> = new Map();
    @Trace private wgSettings: WireGuardSettings = new WireGuardSettings();
    private listeners: ConfigChangeListener[] = [];

    constructor() {
        try {
            const context = application.getApplicationContext();
            this.configPathBase = context.filesDir + '/' + CONFIG_FILES_PATH_PREFIX;
        } catch (error) {
            Logger.Error(TAG, `failed to get filesDir, using '${this.configPathBase}'`);
        }
    }

    public get allGroups() {
        return this.groups;
    }

    public get wireGuard(): WireGuardSettings {
        return this.wgSettings;
    }

    public getConnection(connId: string): Connection | undefined {
        return this.connections.get(connId);
    }

    private safeMkdir(path: string) {
        try {
            fs.mkdirSync(path, true);
        } catch (error) {
            // 13900015: already exists
            if (error.code !== 13900015) {
                Logger.Error(TAG, `failed to make configuration dir: ${JSON.stringify(error)}`);
            }
        }
    }

    private get connectionsDir(): string {
        return this.configPathBase + '/' + CONNECTIONS_DIR;
    }

    /** 配置目录的绝对路径，备份/还原在这里读写配置文件。 */
    public get configDirPath(): string {
        return this.configPathBase;
    }

    /**
     * 把配置目录指到别处，只给真机用例用：单例的路径在构造时就定成用户的配置目录了，
     * 用例要是直接跑，就会在设备上盖掉现有的 groups.json / connections/。
     * 换完目录要自己调 reloadConfigurations()，让内存里的分组和连接跟着新目录走。
     */
    public setConfigDirForTest(dir: string): void {
        if (dir.length === 0) {
            Logger.Warn(TAG, 'refusing to point the configuration at an empty directory');
            return;
        }
        this.configPathBase = dir;
    }

    public async loadConfigurations(): Promise<void> {
        this.safeMkdir(this.configPathBase);
        this.safeMkdir(this.connectionsDir);

        let root = await this.loadConfigFromFile(Hv2rayConfigRoot, GROUPS_FILE);
        if (root) {
            for (let group of root.groups) {
                this.groups.set(group.id, group);
            }

            for (let connection of root.connections) {
                this.connections.set(connection.id, connection);
            }
        }

        // settings.json 缺失或读不出时返回 undefined，这里保留内置默认值。
        const wgSettings = await this.loadConfigFromFile(WireGuardSettings, SETTINGS_FILE);
        if (wgSettings instanceof WireGuardSettings) {
            this.wgSettings = wgSettings;
        }

        this.ensureDefaultGroups();
    }

    /**
     * 从磁盘重新读一遍配置。还原备份之后用它把新数据推进内存，
     * 并通知所有持有派生视图的界面重建。
     */
    public async reloadConfigurations(): Promise<void> {
        this.groups.clear();
        this.connections.clear();
        this.wgSettings = new WireGuardSettings();
        await this.loadConfigurations();
        this.notifyChanged();
    }

    private ensureDefaultGroups() {
        // check if 'default' group exists
        if (!this.groups.has('default')) {
            const defaultGroup: IGroup = {
                id: 'default',
                name: 'Default',
                connections: []
            };

            this.groups.set(defaultGroup.id, defaultGroup);
        }

        // check if 'subscription' group exists
        if (!this.groups.has('subscription')) {
            const subscriptionGroup: IGroup = {
                id: 'subscription',
                name: 'Subscription',
                connections: []
            };

            this.groups.set(subscriptionGroup.id, subscriptionGroup);
        }
    }

    public async addConnectionToGroup(connectionName: string, groupId: string, content: ConfigRoot) {
        const group = this.groups.get(groupId);
        if (!group) {
            Logger.Error(TAG, `group ${groupId} does not exist`);
            return;
        }
        this.insertConnectionWithoutSave(group, connectionName, content);
        await this.saveConfigurations();
        this.notifyChanged();
    }

    /**
     * 建组。同名就复用已有的组——重复导入同一个机场包不该开出两个一样的分组。
     * ssd:// 这类"一条链接一个分组"的格式需要它，之前只有私有的 ensureDefaultGroups。
     */
    public async createGroup(name: string): Promise<string> {
        const trimmed = name.trim();
        if (trimmed.length === 0) {
            return '';
        }
        for (const group of this.groups.values()) {
            if (group.name === trimmed) {
                return group.id;
            }
        }
        const created: IGroup = { id: generateRandomString(), name: trimmed, connections: [] };
        this.groups.set(created.id, created);
        await this.saveConfigurations();
        this.notifyChanged();
        return created.id;
    }

    /**
     * 批量导入（订阅、机场包）。两件事是逐条调用 addConnectionToGroup 做不到的：
     *   1. 只写一次 groups.json——否则 N 条连接会把同一个文件重写 N 次；
     *   2. 复用已有连接——先按名字命中，名字没中但 (协议, 地址, 端口) 命中就更新内容并改名。
     *      对照 Qv2ray 更新订阅的策略：节点改名或换 IP 都不该丢掉这条连接的历史。
     */
    public async importConnections(entries: IImportedConnection[], groupId: string): Promise<IImportSummary> {
        const summary: IImportSummary = { created: 0, updated: 0, skipped: 0 };
        const group = this.groups.get(groupId);
        if (!group) {
            Logger.Error(TAG, `cannot import into unknown group ${groupId}`);
            summary.skipped = entries.length;
            return summary;
        }

        for (const entry of entries) {
            const existing = this.findConnectionByName(group, entry.name)
                ?? await this.findConnectionByEndpoint(group, entry.content);
            if (existing !== undefined) {
                // 订阅里节点会改名，也常换 IP；两种情况都保留同一条连接
                existing.name = entry.name;
                await this.writeConnectionToFile(existing.id, entry.content);
                summary.updated += 1;
                continue;
            }
            this.insertConnectionWithoutSave(group, entry.name, entry.content);
            summary.created += 1;
        }

        await this.saveConfigurations();
        this.notifyChanged();
        return summary;
    }

    private insertConnectionWithoutSave(group: IGroup, connectionName: string, content: ConfigRoot): void {
        const conn = new Connection();
        conn.id = generateRandomString();
        conn.name = connectionName;
        this.connections.set(conn.id, conn);
        group.connections.push(conn.id);
        // 连接内容是各自的文件；groups.json 由调用方统一写一次
        this.writeConnectionToFile(conn.id, content).catch((error: Error) => {
            Logger.Error(TAG, `failed to write a connection file: ${error.message}`);
        });
    }

    private findConnectionByName(group: IGroup, name: string): Connection | undefined {
        const trimmed = name.trim();
        if (trimmed.length === 0) {
            return undefined;
        }
        for (const connId of group.connections) {
            const conn = this.connections.get(connId);
            if (conn !== undefined && conn.name === trimmed) {
                return conn;
            }
        }
        return undefined;
    }

    /**
     * 按 (协议, 地址, 端口) 认同一条连接。要看每条连接的配置，所以只在按名字没命中时才做，
     * 并且只扫本组的连接——一个订阅组通常就是几十个节点，代价可控。
     */
    private async findConnectionByEndpoint(group: IGroup, probe: ConfigRoot): Promise<Connection | undefined> {
        const probeKey = ConfigManagerImpl.endpointKeyOf(probe);
        if (probeKey.length === 0) {
            return undefined;
        }
        for (const connId of group.connections) {
            const conn = this.connections.get(connId);
            if (conn === undefined) {
                continue;
            }
            const content = await this.loadConnectionFromFile(connId);
            if (content !== undefined && ConfigManagerImpl.endpointKeyOf(content) === probeKey) {
                return conn;
            }
        }
        return undefined;
    }

    private static endpointKeyOf(content: ConfigRoot): string {
        const outbounds = content.outbounds;
        if (outbounds === undefined || outbounds.length === 0) {
            return '';
        }
        const outbound = outbounds[0];
        const settings = outbound.settings;
        if (outbound.protocol === undefined || settings === undefined) {
            return '';
        }
        const address = settings['address'];
        const port = settings['port'];
        if (typeof address !== 'string' || address.length === 0 || port === undefined) {
            return '';
        }
        return outbound.protocol + '|' + address + '|' + port.toString();
    }

    public getGroupOfConnection(connId: string): IGroup | undefined {
        for (const group of this.groups.values()) {
            if (group.connections.includes(connId)) {
                return group;
            }
        }
        return undefined;
    }

    public async removeConnection(connId: string): Promise<boolean> {
        if (!this.connections.has(connId)) {
            Logger.Error(TAG, `cannot remove unknown connection ${connId}`);
            return false;
        }

        for (const group of this.groups.values()) {
            const index = group.connections.indexOf(connId);
            if (index >= 0) {
                group.connections.splice(index, 1);
            }
        }
        this.connections.delete(connId);

        try {
            await fs.unlink(this.connectionFilePath(connId));
        } catch (error) {
            Logger.Error(TAG, `failed to remove connection file: ${JSON.stringify(error)}`);
        }

        const persisted = await this.saveConfigurations();
        this.notifyChanged();
        return persisted;
    }

    public async renameConnection(connId: string, name: string): Promise<boolean> {
        const trimmed = name.trim();
        if (trimmed.length === 0) {
            Logger.Error(TAG, `refusing to rename ${connId} to an empty name`);
            return false;
        }

        const conn = this.connections.get(connId);
        if (!conn) {
            Logger.Error(TAG, `cannot rename unknown connection ${connId}`);
            return false;
        }

        conn.name = trimmed;
        const persisted = await this.saveConfigurations();
        this.notifyChanged();
        return persisted;
    }

    public async moveConnection(connId: string, targetGroupId: string): Promise<boolean> {
        const target = this.groups.get(targetGroupId);
        if (!target || !this.connections.has(connId)) {
            Logger.Error(TAG, `cannot move ${connId} to unknown group ${targetGroupId}`);
            return false;
        }

        for (const group of this.groups.values()) {
            const index = group.connections.indexOf(connId);
            if (index >= 0) {
                group.connections.splice(index, 1);
            }
        }
        target.connections.push(connId);

        const persisted = await this.saveConfigurations();
        this.notifyChanged();
        return persisted;
    }

    public async updateConnectionContent(connId: string, content: ConfigRoot): Promise<boolean> {
        if (!this.connections.has(connId)) {
            Logger.Error(TAG, `cannot update content of unknown connection ${connId}`);
            return false;
        }

        const persisted = await this.writeConnectionToFile(connId, content);
        this.notifyChanged();
        return persisted;
    }

    public onChanged(listener: ConfigChangeListener): void {
        this.listeners.push(listener);
    }

    public offChanged(listener: ConfigChangeListener): void {
        const index = this.listeners.indexOf(listener);
        if (index >= 0) {
            this.listeners.splice(index, 1);
        }
    }

    private notifyChanged(): void {
        for (const listener of this.listeners) {
            listener();
        }
    }

    private async loadConfigFromFile<T>(ctor: Ctor<T>, fileName: string): Promise<T | undefined> {
        return await loadFromFile(ctor, this.configPathBase + '/' + fileName);
    }

    public async writeConfigToFile<T>(t: T, fileName: string): Promise<boolean> {
        return await saveToFile(t, this.configPathBase + '/' + fileName);
    }

    private connectionFilePath(connId: string): string {
        return this.connectionsDir + '/' + connId + '.json';
    }

    public async loadConnectionFromFile(connId: string): Promise<ConfigRoot | undefined> {
        return await loadFromFile(ConfigRoot, this.connectionFilePath(connId));
    }

    private async writeConnectionToFile(connId: string, content: ConfigRoot): Promise<boolean> {
        return await saveToFile(content, this.connectionFilePath(connId));
    }

    public async saveConfigurations(): Promise<boolean> {
        Logger.Info(TAG, `saveConfigurations in`)
        let root = new Hv2rayConfigRoot();
        root.groups = Array.from(this.groups.values());
        root.connections = Array.from(this.connections.values());
        return await this.writeConfigToFile(root, GROUPS_FILE);
    }

    public async saveWireGuardSettings(settings: WireGuardSettings): Promise<boolean> {
        Logger.Info(TAG, `saveWireGuardSettings in`)
        const written = await this.writeConfigToFile(settings, SETTINGS_FILE);
        if (!written) {
            Logger.Error(TAG, `failed to persist ${SETTINGS_FILE}, keeping previous settings`);
            return false;
        }
        this.wgSettings = settings;
        return true;
    }
}


export const ConfigManager = new ConfigManagerImpl();
