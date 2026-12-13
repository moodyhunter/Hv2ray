// SPDX-License-Identifier: GPL-3.0-or-later

/**
 * 备份/还原的文件结构与全部纯逻辑。
 *
 * 这个文件刻意不 import 任何系统 API（fs / hilog / application / BuildProfile）：
 * - 格式与决策规则能被用例直接覆盖，不用建 context、不用准备沙箱文件
 *   （用例在 entry/src/ohosTest/ets/test/BackupModel.test.ets）；
 * - 应用内的导出导入和系统级 BackupExtensionAbility 共用同一套格式、校验与决策规则。
 * 读写文件的部分在 core/backup/BackupStore.ets，它只搬运这里定义的数据。
 *
 * 唯一的外部 import 是 core/config/ConfigRecords.ts 里的订阅形状：这个文件不 import fs，
 * ConfigRecords 也不 import 任何带 fs 的模块，所以两边都不会把文件系统拖进来。
 * 订阅字段只在 groups.json 里，没有独立文件，所以它的词汇必须两边同源——和
 * GROUPS_FILE / connectionConfigPath 由这里单向提供给 ConfigModel 是同一个理由。
 */

import { IGroupSubscription, readGroupSubscription } from '../config/ConfigRecords';

/** 每个备份文件里的格式标识，用来拒绝其它来源的 JSON。 */
export const BACKUP_FORMAT = 'hv2ray-backup';
/** 本版本理解的备份格式版本。 */
export const BACKUP_FORMAT_VERSION = 1;
/** 仍然能读的最老格式版本。 */
export const BACKUP_MIN_SUPPORTED_VERSION = 1;

/** 配置目录内那份自带版本信息的合并快照名；系统备份以它为准。 */
export const CONSOLIDATED_BACKUP_FILE = 'backup.json';
/** 运行期配置文件名，备份里的相对路径与之一致。 */
export const GROUPS_FILE = 'groups.json';
export const SETTINGS_FILE = 'settings.json';
/**
 * 连接索引（id / name / metadata）从 groups.json 里拆出来单独放的那一份；文件名词汇同样只在这一处。
 * 它与下面的 CONNECTIONS_DIR = 'connections' 只差一个字符，看名字很容易以为是同一个东西：一个是顶层的
 * 索引文件，一个是装连接正文的目录。connectionIdOfConfigPath 的前缀判定用的是 'connections/'（带斜杠），
 * 所以它不会把这份文件误判成某条连接的正文——两处名字改任一处都要记得另一个的判定还成立。
 */
export const CONNECTIONS_INDEX_FILE = 'connections.json';
export const CONNECTIONS_DIR = 'connections';
/** 备份文件的扩展名。 */
export const BACKUP_FILE_SUFFIX = '.json';

export interface IBackupAppVersion {
    code: number;
    name: string;
}

export interface IBackupGroup {
    id: string;
    name: string;
    connections: string[];
    /**
     * 组上的订阅槽，形状与 ConfigRecords.IGroupSubscription 同一个来源（含订阅类型 type——
     * 它随共享的 readGroupSubscription 一起搬运，备份层不需要为它单开一条路，
     * BACKUP_FORMAT_VERSION 也不因此升：加字段不升版本，见 README §3.1）。
     * 这里是可选而 IGroup 里是必填：快照要能装下老备份（根本没有这个字段）和人手改坏的半成品，
     * "读出来一定要完整"这条不变量归 ConfigModel 的读路径保证（normalizeGroupSubscription）。
     * 不在这里把它读出来，还原一次备份就会把用户的订阅地址丢掉——parseSnapshotParts 是重建对象，
     * 不是搬运，未知字段会被丢掉。
     */
    subscription?: IGroupSubscription;
}

export interface IBackupConnection {
    id: string;
    name: string;
    /** groups.json 里该连接的 metadata 原样保留，未知字段不丢。 */
    metadata: object;
    /**
     * 连接索引条目上的 tag 集合（docs/plan-connection-index-and-tags.md §4）。
     * 这一层把它当**不透明结构**搬运，且刻意不 import 配置层的类型（备份层不依赖配置层的类型，
     * 与不 import ConfigModel 是同一理由）：类型定义在 core/config/ConnectionTags.ts（`IConnectionTag`），
     * 契约是字段名 `tags`、每项 `{ type: string, value: string }`——**配置层的字段名与类型必须与这里一致**，
     * 否则这里读出来的是空数组、还原后用户的 tag 全丢。
     * 与组的 subscription 槽同样是"parseSnapshotParts 必须显式搬运"的字段（AGENTS.md §0.3），
     * 但备份层不做归一化：去重、排序、空值丢弃都归配置层的 normalizeTags（docs §3 不变量 1/2/3）。
     */
    tags: object[];
    /** connections/<id>.json 的内容；没有对应文件时该字段缺失。 */
    config?: object;
}

export interface IBackupSnapshot {
    groups: IBackupGroup[];
    connections: IBackupConnection[];
    /** settings.json 的内容，原样搬运。 */
    settings: object;
}

export interface IBackupEnvelope {
    format: string;
    version: number;
    createdAt: number;
    appVersion: IBackupAppVersion;
    snapshot: IBackupSnapshot;
}

/** 一个待写入/刚读出的配置文件，path 相对配置目录。 */
export interface IBackupFileEntry {
    path: string;
    content: string;
}

export enum BackupIssueCode {
    NotJson = 'not_json',
    NotABackup = 'not_backup',
    FormatTooNew = 'format_too_new',
    FormatTooOld = 'format_too_old',
    NoGroupsFile = 'no_groups_file',
    InvalidGroup = 'invalid_group',
    DuplicatedGroup = 'duplicated_group',
    DuplicatedConnection = 'duplicated_connection',
    UnknownConnection = 'unknown_connection',
    MissingConnectionConfig = 'missing_connection_config',
    OrphanConnectionConfig = 'orphan_connection_config'
}

export interface IBackupIssue {
    code: BackupIssueCode;
    detail: string;
    /** true 表示这份数据不能用，只能保持原状或重来；false 只是提醒。 */
    fatal: boolean;
}

export interface IBackupDecodeResult {
    envelope: IBackupEnvelope | undefined;
    issues: IBackupIssue[];
}

export interface IBackupCollectResult {
    snapshot: IBackupSnapshot;
    issues: IBackupIssue[];
}

export enum BackupRestoreAction {
    /** 用合并快照重写配置文件。 */
    Repair = 'repair',
    /** 什么都不做，保留已恢复的文件。 */
    Keep = 'keep',
    /** 恢复出来的数据不可用，删掉它让应用重建默认配置。 */
    Reset = 'reset'
}

export interface IBackupRestoreInput {
    /** 备份数据来自哪个应用版本（BackupExtensionAbility 给的 BundleVersion）。 */
    sourceVersion: IBackupAppVersion;
    currentVersion: IBackupAppVersion;
    envelope: IBackupEnvelope | undefined;
    issues: IBackupIssue[];
    /** 恢复出来的 groups.json 本身是否可用。 */
    groupsUsable: boolean;
}

export interface IBackupRestorePlan {
    action: BackupRestoreAction;
    reason: string;
}

export function makeBackupIssue(code: BackupIssueCode, detail: string, fatal: boolean): IBackupIssue {
    return { code: code, detail: detail, fatal: fatal };
}

export function fatalIssuesOf(issues: IBackupIssue[]): IBackupIssue[] {
    return issues.filter((issue: IBackupIssue): boolean => issue.fatal);
}

export function hasIssueCode(issues: IBackupIssue[], code: BackupIssueCode): boolean {
    return issues.findIndex((issue: IBackupIssue): boolean => issue.code === code) >= 0;
}

export function emptyBackupSnapshot(): IBackupSnapshot {
    const snapshot: IBackupSnapshot = { groups: [], connections: [], settings: new Object() };
    return snapshot;
}

export function createBackupEnvelope(snapshot: IBackupSnapshot, createdAt: number,
    appVersion: IBackupAppVersion): IBackupEnvelope {
    return {
        format: BACKUP_FORMAT,
        version: BACKUP_FORMAT_VERSION,
        createdAt: createdAt,
        appVersion: appVersion,
        snapshot: snapshot
    };
}

export function encodeBackupEnvelope(envelope: IBackupEnvelope): string {
    return JSON.stringify(envelope, undefined, 2);
}

/** 解析并校验一份备份文件。不可用的数据返回 fatal issue，而不是半成品。 */
export function decodeBackupEnvelope(text: string): IBackupDecodeResult {
    const trimmed = text.trim();
    if (trimmed.length === 0 || trimmed === 'null') {
        return {
            envelope: undefined,
            issues: [makeBackupIssue(BackupIssueCode.NotJson, 'the backup file is empty', true)]
        };
    }

    let raw: object;
    try {
        raw = JSON.parse(trimmed);
    } catch (error) {
        return {
            envelope: undefined,
            issues: [makeBackupIssue(BackupIssueCode.NotJson, 'the backup file is not valid JSON', true)]
        };
    }

    if (readStringField(raw, 'format') !== BACKUP_FORMAT) {
        return {
            envelope: undefined,
            issues: [makeBackupIssue(BackupIssueCode.NotABackup, 'not a Hv2ray backup file', true)]
        };
    }

    const versionField = asField(raw, 'version');
    if (typeof versionField !== 'number') {
        return {
            envelope: undefined,
            issues: [makeBackupIssue(BackupIssueCode.NotABackup, 'the backup file has no format version', true)]
        };
    }
    const version = versionField as number;
    if (version > BACKUP_FORMAT_VERSION) {
        return {
            envelope: undefined,
            issues: [makeBackupIssue(BackupIssueCode.FormatTooNew,
                `backup format ${version} is newer than ${BACKUP_FORMAT_VERSION}`, true)]
        };
    }
    if (version < BACKUP_MIN_SUPPORTED_VERSION) {
        return {
            envelope: undefined,
            issues: [makeBackupIssue(BackupIssueCode.FormatTooOld,
                `backup format ${version} is older than ${BACKUP_MIN_SUPPORTED_VERSION}`, true)]
        };
    }

    const issues: IBackupIssue[] = [];
    const snapshotRaw = asField(raw, 'snapshot');
    if (typeof snapshotRaw !== 'object') {
        return {
            envelope: undefined,
            issues: [makeBackupIssue(BackupIssueCode.NoGroupsFile, 'the backup file has no payload', true)]
        };
    }

    let snapshot: IBackupSnapshot;
    try {
        // 备份信封的 snapshot 本来就把索引内联在同一份对象里（没有单独的 connections.json 这一层），
        // 所以第二个入参传 undefined：走的就是 parseSnapshotParts 的"只有一份来源"分支，不需要特殊代码。
        snapshot = parseSnapshotParts(snapshotRaw as object, undefined, issues);
    } catch (error) {
        return {
            envelope: undefined,
            issues: [makeBackupIssue(BackupIssueCode.NotABackup, 'the backup payload cannot be read', true)]
        };
    }

    const envelope: IBackupEnvelope = {
        format: BACKUP_FORMAT,
        version: version,
        createdAt: readNumberField(raw, 'createdAt'),
        appVersion: readAppVersion(asField(raw, 'appVersion')),
        snapshot: snapshot
    };
    return { envelope: envelope, issues: issues };
}

/**
 * 解析 { groups, connections } 这一层。groups.json 的顶层形状和备份信封里的
 * snapshot 用的就是同一层，所以两条路径共用这个函数。
 *
 * 连接索引现在有两个来源，两个入参就是这两份正文（后一份读不到时传 undefined）：
 * connections.json 为准，groups.json 里那段 legacy 索引只补前者没有的 id。规则本体在
 * indexSourcesOf()，与 ConfigModel.ingestRecords 是同一条。
 */
export function parseSnapshotParts(groupsRaw: object, connectionsRaw: object | undefined,
    issues: IBackupIssue[]): IBackupSnapshot {
    const snapshot = emptyBackupSnapshot();

    const groupList = asField(groupsRaw, 'groups') as object[];
    const seenGroups = new Map<string, boolean>();
    if (typeof groupList === 'object') {
        for (let i = 0; i < groupList.length; i++) {
            const item = groupList[i] as object;
            const id = readStringField(item, 'id');
            if (id.length === 0) {
                issues.push(makeBackupIssue(BackupIssueCode.InvalidGroup, `group #${i} has no id`, false));
                continue;
            }
            if (seenGroups.get(id) !== undefined) {
                issues.push(makeBackupIssue(BackupIssueCode.DuplicatedGroup, `duplicated group ${id}`, false));
                continue;
            }
            seenGroups.set(id, true);
            const members: string[] = [];
            const referenced = asField(item, 'connections') as string[];
            if (typeof referenced === 'object') {
                for (let j = 0; j < referenced.length; j++) {
                    const connId = referenced[j];
                    if (typeof connId === 'string' && connId.length > 0 && members.indexOf(connId) < 0) {
                        members.push(connId);
                    }
                }
            }
            // 订阅槽要跟着快照走：这里不读出来，还原一次备份就把用户的订阅地址丢了
            // （parseSnapshotParts 是重建对象，不是搬运，未知字段会被丢掉）。
            const group: IBackupGroup = { id: id, name: readStringField(item, 'name'), connections: members };
            const subscription = readGroupSubscription(item);
            if (subscription !== undefined) {
                group.subscription = subscription;
            }
            snapshot.groups.push(group);
        }
    }

    // 连接索引：按来源顺序读，前面的赢（见 indexSourcesOf）。跨来源的同 id 不报 duplicated_connection——
    // 半迁移状态本来就有两份，ConfigModel 读盘也不为它报错。
    const knownIds = new Map<string, boolean>();
    const sources = indexSourcesOf(groupsRaw, connectionsRaw);
    for (let source = 0; source < sources.length; source++) {
        const entries = sources[source];
        const seenConnections = new Map<string, boolean>();
        for (let i = 0; i < entries.length; i++) {
            const item = entries[i] as object;
            const id = readStringField(item, 'id');
            if (id.length === 0) {
                issues.push(makeBackupIssue(BackupIssueCode.InvalidGroup, `connection #${i} has no id`, false));
                continue;
            }
            if (seenConnections.get(id) !== undefined) {
                issues.push(makeBackupIssue(BackupIssueCode.DuplicatedConnection,
                    `duplicated connection ${id}`, false));
                continue;
            }
            seenConnections.set(id, true);
            if (knownIds.get(id) !== undefined) {
                continue;
            }
            knownIds.set(id, true);
            const metadataRaw = asField(item, 'metadata');
            const configRaw = asField(item, 'config');
            const connection: IBackupConnection = {
                id: id,
                name: readStringField(item, 'name'),
                metadata: typeof metadataRaw === 'object' ? metadataRaw as object : new Object(),
                // tags 必须在这里显式读出来：这是"重建对象"而不是搬运，不读的字段还原时就没了
                // （与上面组里的 subscription 槽是同一条坑，AGENTS.md §0.3 点名的就是这里）。
                tags: readConnectionTags(asField(item, 'tags'))
            };
            // 备份信封把连接配置内联在这里；配置目录里它另存一份独立文件，
            // 由 collectBackupSnapshot 覆盖，不认索引里的那份残留。
            if (typeof configRaw === 'object') {
                connection.config = configRaw as object;
            }
            snapshot.connections.push(connection);
        }
    }

    // 分组引用了不存在的连接：去掉这个引用，其余数据照旧可用。
    for (const group of snapshot.groups) {
        const kept: string[] = [];
        for (const connId of group.connections) {
            if (knownIds.get(connId) !== undefined) {
                kept.push(connId);
            } else {
                issues.push(makeBackupIssue(BackupIssueCode.UnknownConnection,
                    `group ${group.id} references unknown connection ${connId}`, false));
            }
        }
        group.connections = kept;
    }

    const settingsRaw = asField(groupsRaw, 'settings');
    snapshot.settings = typeof settingsRaw === 'object' ? settingsRaw as object : new Object();
    return snapshot;
}

/**
 * 连接索引的**来源顺序**（唯一一处）：第一个数组来自 connections.json，第二个来自 groups.json 里
 * 那段 legacy 索引；只有后者时（老配置、老备份摊出来的文件、备份信封的 snapshot）就只有一个来源。
 * 调用方按数组顺序读，后面的来源只补前面没有的 id。
 *
 * 这条规则与 ConfigModel.ingestRecords 是同一条：那边读配置目录，这里读快照摊出来的同一批文件。
 * 两边规则写得不一样，就是"备份里没有的索引在配置目录里有"（或反过来）——还原后 groups.json 引用着
 * 一份索引里没有的连接，界面上那条连接凭空没了。BackupModel 刻意不 import ConfigModel
 * （不把自己的用例拖进 @ObservedV2 的活状态里），所以"同源"只能靠注释指向对方 + 两边各自的用例钉住。
 */
function indexSourcesOf(groupsRaw: object, connectionsRaw: object | undefined): object[][] {
    const legacy = connectionEntriesOf(groupsRaw);
    if (connectionsRaw === undefined) {
        return [legacy];
    }
    return [connectionEntriesOf(connectionsRaw), legacy];
}

/** 一份顶层对象里的 connections 数组：缺失、不是对象、不是数组都当"这份索引是空的"，不抛。 */
function connectionEntriesOf(raw: object): object[] {
    const list = asField(raw, 'connections');
    return typeof list === 'object' ? list as object[] : [];
}

/**
 * 索引条目上的 `tags`：形状是 `{ type: string, value: string }` 的数组（契约与类型定义的位置见
 * IBackupConnection.tags 的注释——这里不 import core/config/ConnectionTags.ts，把它当不透明结构）。
 * 缺失、不是数组 → 空数组；type 或 value 不是字符串的项整个丢弃，合法的项**原样**带过去（项上不认识的
 * 额外字段也不丢，与 metadata 同一条理由：磁盘上的数据不能在读回时消失）。
 * 不去重、不排序、不滤空 value——归一化是配置层 normalizeTags 的职责，备份层只负责"重建对象时不丢字段"。
 */
function readConnectionTags(raw: Object | undefined): object[] {
    if (typeof raw !== 'object' || raw === null || !Array.isArray(raw)) {
        return [];
    }
    const entries = raw as object[];
    const tags: object[] = [];
    for (let i = 0; i < entries.length; i++) {
        const entry = entries[i];
        if (typeof entry !== 'object' || entry === null) {
            continue;
        }
        if (typeof asField(entry, 'type') === 'string' && typeof asField(entry, 'value') === 'string') {
            tags.push(entry);
        }
    }
    return tags;
}

/**
 * 把快照摊平成配置目录里的文件。config 缺失的连接不写正文文件。
 *
 * 写序照 ConfigModel 那条不变量（docs §3 第 4 条）：连接正文 → connections.json → groups.json。
 * groups.json 引用连接索引的 id，连接索引引用正文文件，所以引用方永远最后写——中途被杀掉最多留下
 * 一份没人引用的正文（备份侧报 orphan_connection_config），不会留下引用了不存在东西的索引。
 * settings.json 谁也不引用，放最前。
 */
export function renderBackupConfigFiles(snapshot: IBackupSnapshot): IBackupFileEntry[] {
    const files: IBackupFileEntry[] = [];

    files.push({ path: SETTINGS_FILE, content: JSON.stringify(snapshot.settings, undefined, 2) });

    for (const connection of snapshot.connections) {
        const config = connection.config;
        if (config !== undefined) {
            files.push({ path: connectionConfigPath(connection.id), content: JSON.stringify(config, undefined, 2) });
        }
    }

    // 连接索引写进它自己那份文件；groups.json 从这一版起只有 groups（读侧仍认那段 legacy，见 indexSourcesOf）。
    // 条目按 IBackupConnection 的完整形状原样序列化，tags 与 metadata 一起带回去——parseSnapshotParts 显式
    // 读出来的字段不能在这一头又丢了（用例：BackupModel.test.ets 的 connectionTagsCarryTest）。
    // 条目里还会多带一份 config：这不影响正确性——ConfigModel 读索引用的 Connection.Fill 只认索引字段
    // （id / name / tags / metadata），运行期正文始终从 connections/<id>.json 读，而
    // collectBackupSnapshot 也只把内联那份当缓存（独立文件在就覆盖、不在就清空并报 missing_connection_config），
    // 所以两个方向都稳定。保持写完整形状是为了不在这里再造一遍索引的字段表。
    // 缺失的可选字段不写 null（undefined 不被 JSON.stringify 序列化）：tags 是必填、读侧缺失给空数组，
    // 所以它始终以数组形式落盘，索引文件始终自描述——与组的 subscription 槽同一个做法。
    const indexRoot: object = new Object();
    indexRoot['connections'] = snapshot.connections;
    files.push({ path: CONNECTIONS_INDEX_FILE, content: JSON.stringify(indexRoot, undefined, 2) });

    const groupsRoot: object = new Object();
    groupsRoot['groups'] = snapshot.groups;
    files.push({ path: GROUPS_FILE, content: JSON.stringify(groupsRoot, undefined, 2) });

    return files;
}

/** 反向：把配置目录里的文件收成快照。单个文件读不动只产生 issue，不影响其余数据。 */
export function collectBackupSnapshot(files: IBackupFileEntry[]): IBackupCollectResult {
    const issues: IBackupIssue[] = [];
    let snapshot = emptyBackupSnapshot();

    // 连接索引优先读独立那份文件。它**不存在不是错误**（老配置本来就没有，索引还在 groups.json 里），
    // 所以这里不产生任何 issue；读不出（空文件 / 坏 JSON）才提醒一句，并且照样回落到 legacy 那一段——
    // 坏掉的 connections.json 绝不能把 groups.json 一起废掉。
    const indexFile = findFileEntry(files, CONNECTIONS_INDEX_FILE);
    let indexRaw: object | undefined = undefined;
    if (indexFile !== undefined) {
        try {
            indexRaw = JSON.parse(indexFile.content) as object;
        } catch (error) {
            issues.push(makeBackupIssue(BackupIssueCode.NotJson,
                `${CONNECTIONS_INDEX_FILE} is not valid JSON, falling back to ${GROUPS_FILE}`, false));
        }
    }

    const groupsFile = findFileEntry(files, GROUPS_FILE);
    if (groupsFile === undefined) {
        issues.push(makeBackupIssue(BackupIssueCode.NoGroupsFile, `no ${GROUPS_FILE} to read from`, true));
    } else {
        try {
            snapshot = parseSnapshotParts(JSON.parse(groupsFile.content) as object, indexRaw, issues);
        } catch (error) {
            issues.push(makeBackupIssue(BackupIssueCode.NoGroupsFile, `${GROUPS_FILE} is not valid JSON`, true));
        }
    }

    const settingsFile = findFileEntry(files, SETTINGS_FILE);
    if (settingsFile !== undefined) {
        try {
            snapshot.settings = JSON.parse(settingsFile.content) as object;
        } catch (error) {
            issues.push(makeBackupIssue(BackupIssueCode.NotJson, `${SETTINGS_FILE} is not valid JSON`, false));
        }
    }

    const knownIds = new Map<string, boolean>();
    for (const connection of snapshot.connections) {
        knownIds.set(connection.id, true);
    }
    for (const file of files) {
        const connId = connectionIdOfConfigPath(file.path);
        if (connId === undefined) {
            continue;
        }
        if (knownIds.get(connId) === undefined) {
            issues.push(makeBackupIssue(BackupIssueCode.OrphanConnectionConfig,
                `${file.path} is not referenced by ${CONNECTIONS_INDEX_FILE}`, false));
        }
    }

    for (const connection of snapshot.connections) {
        const configFile = findFileEntry(files, connectionConfigPath(connection.id));
        if (configFile === undefined) {
            // 索引里可能留着上一次还原写进去的内联 config，独立文件不在就当没有。
            connection.config = undefined;
            issues.push(makeBackupIssue(BackupIssueCode.MissingConnectionConfig,
                `connection ${connection.id} has no configuration file`, false));
            continue;
        }
        try {
            connection.config = JSON.parse(configFile.content) as object;
        } catch (error) {
            connection.config = undefined;
            issues.push(makeBackupIssue(BackupIssueCode.MissingConnectionConfig,
                `the configuration file of ${connection.id} is not valid JSON`, false));
        }
    }

    return { snapshot: snapshot, issues: issues };
}

/**
 * 系统还原后的处理决策。原则是：能修就修，拿不准就不动用户的数据，
 * 只有恢复出来的东西确实不可用才推倒重来。
 */
export function planBackupRestore(input: IBackupRestoreInput): IBackupRestorePlan {
    if (input.sourceVersion.code > input.currentVersion.code) {
        return {
            action: BackupRestoreAction.Keep,
            reason: `data comes from ${input.sourceVersion.name} (${input.sourceVersion.code}), ` +
                `newer than this build (${input.currentVersion.code})`
        };
    }

    const fatal = fatalIssuesOf(input.issues);
    if (input.envelope === undefined || fatal.length > 0) {
        if (input.groupsUsable) {
            return { action: BackupRestoreAction.Keep, reason: 'the restored configuration files are usable' };
        }
        return {
            action: BackupRestoreAction.Reset,
            reason: fatal.length > 0 ? fatal[0].detail : 'no consolidated snapshot to repair from'
        };
    }

    return { action: BackupRestoreAction.Repair, reason: `rebuilding from ${CONSOLIDATED_BACKUP_FILE}` };
}

/** 备份文件名带上导出时间，方便在文件管理器里区分。 */
export function suggestBackupFileName(createdAt: number): string {
    const date = new Date(createdAt);
    const pad = (value: number): string => `${value < 10 ? '0' : ''}${value}`;
    return `hv2ray-backup-${date.getFullYear()}${pad(date.getMonth() + 1)}${pad(date.getDate())}` +
        `-${pad(date.getHours())}${pad(date.getMinutes())}${BACKUP_FILE_SUFFIX}`;
}

export function connectionConfigPath(connId: string): string {
    return CONNECTIONS_DIR + '/' + connId + BACKUP_FILE_SUFFIX;
}

/** 属于 connections/ 下的配置文件时返回连接 id，否则 undefined。 */
export function connectionIdOfConfigPath(path: string): string | undefined {
    const prefix = CONNECTIONS_DIR + '/';
    if (!path.startsWith(prefix) || !path.endsWith(BACKUP_FILE_SUFFIX)) {
        return undefined;
    }
    const connId = path.substring(prefix.length, path.length - BACKUP_FILE_SUFFIX.length);
    return connId.length === 0 || connId.indexOf('/') >= 0 ? undefined : connId;
}

function findFileEntry(files: IBackupFileEntry[], path: string): IBackupFileEntry | undefined {
    for (const file of files) {
        if (file.path === path) {
            return file;
        }
    }
    return undefined;
}

function readAppVersion(raw: Object | undefined): IBackupAppVersion {
    if (typeof raw !== 'object') {
        return { code: 0, name: '' };
    }
    const value = raw as object;
    return { code: readNumberField(value, 'code'), name: readStringField(value, 'name') };
}

/** 动态字段访问集中在这里：其它地方拿到的一定是具体类型。 */
function asField(raw: object, key: string): Object | undefined {
    return (raw as Record<string, Object | undefined>)[key];
}

function readStringField(raw: object, key: string): string {
    const value = asField(raw, key);
    return typeof value === 'string' ? value as string : '';
}

function readNumberField(raw: object, key: string): number {
    const value = asField(raw, key);
    return typeof value === 'number' ? value as number : 0;
}
