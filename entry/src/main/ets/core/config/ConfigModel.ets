// SPDX-License-Identifier: GPL-3.0-or-later

/**
 * 配置的**决策与记录格式**层：内存里的分组 / 连接 / WireGuard 状态，增删改与批量导入的全部判断，
 * 以及 groups.json / settings.json / connections/<id>.json 的解析与渲染。
 *
 * 这个文件不 import fs / application / BuildProfile，也不 import ConfigCommon 的读写函数：
 * 读的时候输入是**已经摊平的文件文本**（ingestRecords），写的时候输出是**哪个相对路径该写什么**
 * （plan* 返回的 writes / deletes）。落盘只在 core/config/ConfigManager.ets。这与
 * core/backup/ 的 Model/Store、core/vpnlaunch/ 的 Model/Launcher 是同一个切法。
 *
 * 这里允许 import Logger（以及经 ISerializable 传进来的 hilog）：本层"纯"的标准是**用例不用建
 * context、不用准备沙箱文件**，不是零系统 API——ISerializable 的日志按决定保持原样。
 * 格式与决策的用例在 entry/src/ohosTest/ets/test/ConfigModel.test.ets。
 *
 * groups / connections / wgSettings 是被 @Trace 的活状态：界面按 id 复用同一个 Connection 实例来
 * 驱动更新（见 pages/components/HomeCommon.ets 的注释，改名不换实例就是靠它的 @Trace name）。
 * 所以这一层不能改成无状态的规则函数，也不许在写盘前后重建这些实例。
 */

import Logger from '../../utils/Logging';
import { ISerializable } from '../common/ISerializable';
import { Ctor, extendsBase } from '../common/SerializableTypes';
import { connectionConfigPath, GROUPS_FILE, IBackupFileEntry, SETTINGS_FILE } from '../backup/BackupModel';
import { ConfigRoot } from './Config';
import { IGroup, IImportedConnection, IImportSummary } from './ConfigRecords';
import { Connection } from './Connection';
import { WireGuardSettings } from './WgSettings';

const TAG = 'config/ConfigModel';

/** groups.json 的顶层记录：分组 + 连接索引。它只描述磁盘上的那份形状，不是内存状态。 */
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

/**
 * 一次改动要落盘的东西。path 一律相对配置目录，用的就是 backup/BackupModel 那套词汇
 * （GROUPS_FILE / SETTINGS_FILE / connectionConfigPath）——原先 ConfigManager 自己又拼了一遍
 * connections/<id>.json，两处不同源就是备份读不到配置的入口。
 */
export interface IConfigChanges {
    writes: IBackupFileEntry[];
    deletes: string[];
}

/** 改动没有生效（目标不存在、名字为空）：调用方不写盘也不通知界面。 */
export interface IOperationPlan {
    ok: boolean;
    changes: IConfigChanges;
}

/** id 为空串表示名字不合法；复用了已有的组时 created 是 false——不产生第二次写盘。 */
export interface IGroupPlan {
    id: string;
    created: boolean;
    changes: IConfigChanges;
}

export interface IImportPlan {
    /** false = groupId 不存在，summary.skipped 是全部条目。 */
    ok: boolean;
    summary: IImportSummary;
    changes: IConfigChanges;
}

/** 连接与分组的 id 由它生成。界面给随机串，用例给确定序列，否则断言写不了新建连接的 id。 */
export type ConfigIdGenerator = () => string;

function noChanges(): IConfigChanges {
    return { writes: [], deletes: [] };
}

/**
 * 文件正文 → 记录对象。规则与原先 ConfigCommon.loadFromFile 逐字一致：ISerializable 子类走
 * new + Fill，其它（ConfigRoot 是 JsonObject，不是 ISerializable）直接 JSON.parse 后转型。
 * 空文本和解析失败都返回 undefined：调用方都按 undefined 走"读不到"的分支，一个空对象会被
 * 当成合法配置继续传下去。origin 只用于日志。
 */
export function parseRecordText<T>(ctor: Ctor<T>, text: string | undefined, origin: string): T | undefined {
    if (text === undefined || text.length === 0) {
        return undefined;
    }
    try {
        if (extendsBase(ISerializable, ctor)) {
            const input: object = JSON.parse(text);
            const obj: T = new ctor();
            (obj as ISerializable)
                .Fill(input);
            return obj as T;
        } else {
            return JSON.parse(text) as T;
        }
    } catch (e) {
        Logger.Error(TAG, `failed to parse JSON in '${origin}'`);
        return undefined;
    }
}

/** 记录对象 → 文件正文。缩进保持 2 空格：备份文件的可读性与逐行 diff 依赖它。 */
export function renderRecordText(value: Object): string {
    if (value instanceof ISerializable) {
        return JSON.stringify(value.Serialize(), undefined, 2);
    }
    return JSON.stringify(value, undefined, 2);
}

/**
 * 认同一条连接用的端点键：(协议, 地址, 端口)。取不出可用字段时返回空串，空串不参与匹配——
 * 否则两条都缺 address 的连接会被认成同一条。
 */
export function endpointKeyOf(content: ConfigRoot): string {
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

@ObservedV2
export class ConfigModel {
    @Trace private groups: Map<string, IGroup> = new Map();
    @Trace private connections: Map<string, Connection> = new Map();
    @Trace private wgSettings: WireGuardSettings = new WireGuardSettings();
    private readonly makeId: ConfigIdGenerator;

    constructor(makeId: ConfigIdGenerator) {
        this.makeId = makeId;
    }

    // ---------------------------------------------------------------- 活状态的访问器
    // 交出的必须是同一个 Map / 同一个 Connection 实例：Home 的行缓存按 id 复用它们。

    public get allGroups(): Map<string, IGroup> {
        return this.groups;
    }

    public get allConnections(): Map<string, Connection> {
        return this.connections;
    }

    public get wireGuard(): WireGuardSettings {
        return this.wgSettings;
    }

    public setWireGuard(settings: WireGuardSettings): void {
        this.wgSettings = settings;
    }

    public getConnection(connId: string): Connection | undefined {
        return this.connections.get(connId);
    }

    public getGroup(groupId: string): IGroup | undefined {
        return this.groups.get(groupId);
    }

    public getGroupOfConnection(connId: string): IGroup | undefined {
        for (const group of this.groups.values()) {
            if (group.connections.includes(connId)) {
                return group;
            }
        }
        return undefined;
    }

    /** 只清状态，不读盘。reloadConfigurations() 用它把磁盘内容重新推进内存。 */
    public clear(): void {
        this.groups.clear();
        this.connections.clear();
        this.wgSettings = new WireGuardSettings();
    }

    // ---------------------------------------------------------------- 读：摊平的文件文本 → 内存

    /**
     * groups.json / settings.json 的正文（读不到就传 undefined）。这里只推进内存、不通知界面：
     * 通知由调用方决定，loadConfigurations() 冷启动时不通知，reloadConfigurations() 才通知。
     */
    public ingestRecords(groupsText: string | undefined, settingsText: string | undefined): void {
        const root = parseRecordText(Hv2rayConfigRoot, groupsText, GROUPS_FILE);
        if (root) {
            for (const group of root.groups) {
                this.groups.set(group.id, group);
            }

            for (const connection of root.connections) {
                this.connections.set(connection.id, connection);
            }
        }

        // settings.json 缺失或读不出时按 undefined 处理，这里保留内置默认值。
        const wgSettings = parseRecordText(WireGuardSettings, settingsText, SETTINGS_FILE);
        if (wgSettings !== undefined) {
            this.wgSettings = wgSettings;
        }

        this.seedDefaultGroups();
    }

    /** 默认组与订阅组的兜底：配置文件里没有它们就补上，界面才有地方放连接。 */
    public seedDefaultGroups(): void {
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

    // ---------------------------------------------------------------- 写：内存 → 要落盘的正文

    public renderGroupsRecord(): IBackupFileEntry {
        const root = new Hv2rayConfigRoot();
        root.groups = Array.from(this.groups.values());
        root.connections = Array.from(this.connections.values());
        return { path: GROUPS_FILE, content: renderRecordText(root) };
    }

    /** 传实例而不是用当前值：settings.json 只在写成功后才推进内存（见 saveWireGuardSettings）。 */
    public renderSettingsRecord(settings: WireGuardSettings): IBackupFileEntry {
        return { path: SETTINGS_FILE, content: renderRecordText(settings) };
    }

    public renderConnectionRecord(connId: string, content: ConfigRoot): IBackupFileEntry {
        return { path: connectionConfigPath(connId), content: renderRecordText(content) };
    }

    // ---------------------------------------------------------------- 决策

    public planAddConnection(groupId: string, connectionName: string,
        content: ConfigRoot): IOperationPlan {
        const group = this.groups.get(groupId);
        if (!group) {
            Logger.Error(TAG, `group ${groupId} does not exist`);
            return { ok: false, changes: noChanges() };
        }
        const conn = this.insertConnection(group, connectionName);
        return {
            ok: true,
            changes: {
                writes: [this.renderConnectionRecord(conn.id, content), this.renderGroupsRecord()],
                deletes: []
            }
        };
    }

    /**
     * 建组。同名就复用已有的组——重复导入同一个机场包不该开出两个一样的分组。
     * 只有"Default"/"Subscription" 的兜底在 seedDefaultGroups，这条是给用户输入用的。
     */
    public planCreateGroup(name: string): IGroupPlan {
        const trimmed = name.trim();
        if (trimmed.length === 0) {
            return { id: '', created: false, changes: noChanges() };
        }
        for (const group of this.groups.values()) {
            if (group.name === trimmed) {
                return { id: group.id, created: false, changes: noChanges() };
            }
        }
        const created: IGroup = { id: this.makeId(), name: trimmed, connections: [] };
        this.groups.set(created.id, created);
        return {
            id: created.id,
            created: true,
            changes: { writes: [this.renderGroupsRecord()], deletes: [] }
        };
    }

    /**
     * 批量导入（订阅、机场包）的判断。两件事是逐条调用 addConnectionToGroup 做不到的：
     *   1. 只写一次 groups.json——否则 N 条连接会把同一个文件重写 N 次；
     *   2. 复用已有连接——先按名字命中，名字没中但 (协议, 地址, 端口) 命中就更新内容并改名。
     *      对照 Qv2ray 更新订阅的策略：节点改名或换 IP 都不该丢掉这条连接的历史。
     *
     * existingContents 是调用方**一次性**读出的该组连接正文（读不到的就不要放进来）。原先这里是
     * 逐条 candidate 逐个 loadConnectionFromFile，N 条订阅最坏 O(N²) 次打开文件；而且新建连接的
     * 正文当时是 fire-and-forget 写出去的，同一批里重复的端点能不能被认同取决于那次写有没有完成。
     * 现在匹配只看 planned（existingContents 的副本 + 本次已计划正文的连接），结果与写的调度无关。
     */
    public planImport(groupId: string, entries: IImportedConnection[],
        existingContents: Map<string, ConfigRoot>): IImportPlan {
        const summary: IImportSummary = { created: 0, updated: 0, skipped: 0 };
        const group = this.groups.get(groupId);
        if (!group) {
            Logger.Error(TAG, `cannot import into unknown group ${groupId}`);
            summary.skipped = entries.length;
            return { ok: false, summary: summary, changes: noChanges() };
        }

        const planned = new Map<string, ConfigRoot>();
        existingContents.forEach((content: ConfigRoot, connId: string): void => {
            planned.set(connId, content);
        });

        const writes: IBackupFileEntry[] = [];
        for (const entry of entries) {
            const existing = this.findConnectionByName(group, entry.name)
                ?? this.findConnectionByEndpoint(group, entry.content, planned);
            if (existing !== undefined) {
                // 订阅里节点会改名，也常换 IP；两种情况都保留同一条连接
                existing.name = entry.name;
                writes.push(this.renderConnectionRecord(existing.id, entry.content));
                planned.set(existing.id, entry.content);
                summary.updated += 1;
                continue;
            }
            const conn = this.insertConnection(group, entry.name);
            writes.push(this.renderConnectionRecord(conn.id, entry.content));
            planned.set(conn.id, entry.content);
            summary.created += 1;
        }

        // 连接正文在前、groups.json 在后：索引写成功时它指向的文件已经在磁盘上了。
        writes.push(this.renderGroupsRecord());
        return { ok: true, summary: summary, changes: { writes: writes, deletes: [] } };
    }

    public planRemove(connId: string): IOperationPlan {
        if (!this.connections.has(connId)) {
            Logger.Error(TAG, `cannot remove unknown connection ${connId}`);
            return { ok: false, changes: noChanges() };
        }

        for (const group of this.groups.values()) {
            const index = group.connections.indexOf(connId);
            if (index >= 0) {
                group.connections.splice(index, 1);
            }
        }
        this.connections.delete(connId);

        return {
            ok: true,
            changes: { writes: [this.renderGroupsRecord()], deletes: [connectionConfigPath(connId)] }
        };
    }

    public planRename(connId: string, name: string): IOperationPlan {
        const trimmed = name.trim();
        if (trimmed.length === 0) {
            Logger.Error(TAG, `refusing to rename ${connId} to an empty name`);
            return { ok: false, changes: noChanges() };
        }

        const conn = this.connections.get(connId);
        if (!conn) {
            Logger.Error(TAG, `cannot rename unknown connection ${connId}`);
            return { ok: false, changes: noChanges() };
        }

        conn.name = trimmed;
        // 名字只存在 groups.json 里，连接正文不用动。
        return { ok: true, changes: { writes: [this.renderGroupsRecord()], deletes: [] } };
    }

    public planMove(connId: string, targetGroupId: string): IOperationPlan {
        const target = this.groups.get(targetGroupId);
        if (!target || !this.connections.has(connId)) {
            Logger.Error(TAG, `cannot move ${connId} to unknown group ${targetGroupId}`);
            return { ok: false, changes: noChanges() };
        }

        for (const group of this.groups.values()) {
            const index = group.connections.indexOf(connId);
            if (index >= 0) {
                group.connections.splice(index, 1);
            }
        }
        target.connections.push(connId);

        return { ok: true, changes: { writes: [this.renderGroupsRecord()], deletes: [] } };
    }

    public planUpdateContent(connId: string, content: ConfigRoot): IOperationPlan {
        if (!this.connections.has(connId)) {
            Logger.Error(TAG, `cannot update content of unknown connection ${connId}`);
            return { ok: false, changes: noChanges() };
        }
        return { ok: true, changes: { writes: [this.renderConnectionRecord(connId, content)], deletes: [] } };
    }

    // ---------------------------------------------------------------- 内部

    /** 只改内存和索引；连接正文由调用方放进 writes——groups.json 要统一写一次。 */
    private insertConnection(group: IGroup, connectionName: string): Connection {
        const conn = new Connection();
        conn.id = this.makeId();
        conn.name = connectionName;
        this.connections.set(conn.id, conn);
        group.connections.push(conn.id);
        return conn;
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
    private findConnectionByEndpoint(group: IGroup, probe: ConfigRoot,
        planned: Map<string, ConfigRoot>): Connection | undefined {
        const probeKey = endpointKeyOf(probe);
        if (probeKey.length === 0) {
            return undefined;
        }
        for (const connId of group.connections) {
            const conn = this.connections.get(connId);
            if (conn === undefined) {
                continue;
            }
            const content = planned.get(connId);
            if (content !== undefined && endpointKeyOf(content) === probeKey) {
                return conn;
            }
        }
        return undefined;
    }
}
