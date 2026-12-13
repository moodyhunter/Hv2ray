// SPDX-License-Identifier: GPL-3.0-or-later

/**
 * 配置的**决策与记录格式**层：内存里的分组 / 连接 / WireGuard / 启动行为状态，组与连接的增删改、
 * 批量导入与订阅字段的全部判断，以及 groups.json / connections.json / settings.json /
 * connections/<id>.json 的解析与渲染。
 *
 * settings.json 是 `{ wireguard: {...}, startup: {...} }` 两段；老形状（顶层直接是 WireGuard 字段）
 * 只有读侧还认，写侧只写新形状——见 SettingsRecordRoot 的注释。
 *
 * 磁盘上的连接索引已经拆成独立的 connections.json；groups.json 里那一段 connections 只在**读**的时候
 * 还认（老配置 / 老备份的回退通道），渲染时不再写回去。两份索引的解析彼此独立，坏一份不带崩另一份，
 * 合并规则是"connections.json 为准，legacy 只补它没有的 id"——core/backup/ 的 parseSnapshotParts
 * 以后接的是同一条规则（下一件事，本层先把读盘做对）。
 *
 * 这个文件不 import fs / application / BuildProfile，也不 import ConfigCommon 的读写函数：
 * 读的时候输入是**已经摊平的文件文本**（ingestRecords），写的时候输出是**哪个相对路径该写什么**
 * （plan* 返回的 writes / deletes）。落盘只在 core/config/ConfigManager.ets。这与
 * core/backup/ 的 Model/Store、core/vpnlaunch/ 的 Model/Launcher 是同一个切法。
 *
 * 连接 tag（索引上的 `tags` 字段）在这一层分成两半：**词汇与数据规则**在 core/config/ConnectionTags.ts
 * （界面也要用同一份，所以那必须是纯 .ts），**派生 tag 怎么从正文算**（`derivedTagsOf`）在这里——
 * 它要复用的正是下面 `primaryEndpoint` / `addressFamily` 这两份私有判定（AGENTS.md §0.3 那条"只在一处"
 * 的规矩不许开第三个现场，而把那两份导出给 ConnectionTags 会让两个模块互相 import）。两边靠
 * `DERIVED_TAG_TYPES` / `DERIVED_TAG_SOURCES` 两份清单接上，用例
 * every_declared_derived_type_is_produced_and_reported_as_derived 钉住它们不各自漂。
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
import { connectionConfigPath, CONNECTIONS_INDEX_FILE, GROUPS_FILE, IBackupFileEntry,
    SETTINGS_FILE } from '../backup/BackupModel';
import { ConfigRoot } from './Config';
import { JsonObject } from './ConfigDefs';
import { IGroup, IGroupSubscription, IImportedConnection, IImportSummary,
    DEFAULT_GROUP_ID, SUBSCRIPTION_GROUP_ID, emptyGroupSubscription, readGroupSubscription,
    SubscriptionType } from './ConfigRecords';
import { Connection } from './Connection';
import { IConnectionTag, IDerivedTagSource, isDerivedTagType, manualTagsOf, mergeTags, normalizeTags,
    TAG_TYPE_ADDRESS_FAMILY, TAG_TYPE_PROTOCOL, TAG_VALUE_DOMAIN } from './ConnectionTags';
import { StartupSettings } from './StartupSettings';
import { WireGuardSettings } from './WgSettings';

const TAG = 'config/ConfigModel';

/**
 * groups.json 的顶层记录：只剩分组。
 *
 * 那个 connections 字段是**只读的 legacy 回退通道**：老配置（以及老备份摊出来的文件）里索引还在
 * groups.json 里，读它是为了不丢用户的数据；渲染时不再把它写回去（写只写 connections.json）。
 * 缺这个字段、或者它不是数组，都必须照常把 groups 交出去——这里一旦抛，parseRecordText 会把它吞成
 * "整份 groups.json 读不出"，于是 seedDefaultGroups 补两个空组，而 EntryAbility 紧接着的
 * saveConfigurations 就把这份空配置写回磁盘：用户的所有分组在第二次启动时消失，正文全成孤儿。
 */
class GroupsRecordRoot extends ISerializable {
    groups: IGroup[];
    connections: Connection[];

    constructor() {
        super('GroupsRecordRoot');
        this.groups = [];
        this.connections = [];
    }

    protected doSerialize(): object {
        const obj: object = new Object;
        obj['groups'] = this.groups;
        return obj;
    }

    protected doFill(input: object): void {
        this.groups = input['groups'] as IGroup[];
        // 不是数组（缺失、null、人手改成了对象）就当没有 legacy 索引：这里绝不能抛，抛了整份
        // groups.json 会被 parseRecordText 吞成 undefined，用户的所有分组就没了（见类注释）。
        const arrayObj = Array.isArray(input['connections']) ? input['connections'] as object[] : [];
        for (let i = 0; i < arrayObj.length; i++) {
            const obj = arrayObj[i] as object;
            // 与 ConnectionsIndexRoot 同一条读路：都是 new Connection() + Fill，所以那条索引上的
            // `tags` 在这里也一样过 ConnectionTags.normalizeTags（归一化只有一份，见那个类的 doFill）。
            const conn = new Connection();
            conn.Fill(obj);
            this.connections.push(conn);
        }
    }
}

/**
 * connections.json 的顶层记录：连接索引（id / name / tags / metadata）。
 * 正文不在这里，正文在 connections/<id>.json——索引只是"有哪些条连接、各叫什么名字、带哪些 tag"的那一层。
 * `tags` 的读盘与归一化在 core/config/Connection.ets 的 doFill（它过 ConnectionTags.normalizeTags），
 * 所以这份文件与下面那段 legacy 索引**走的是同一个归一化**：两份来源各写一套规则，半迁移状态下
 * 同一个 id 就会有两个答案。
 */
class ConnectionsIndexRoot extends ISerializable {
    connections: Connection[];

    constructor() {
        super('ConnectionsIndexRoot');
        this.connections = [];
    }

    protected doSerialize(): object {
        const obj: object = new Object;
        obj['connections'] = this.connections.map(connection => connection.Serialize());
        return obj;
    }

    protected doFill(input: object): void {
        // 缺字段 / 不是数组都当"这份索引是空的"，不抛：这份文件读不出只影响它自己，
        // groups.json 那份照常可用（两份解析彼此独立）。
        const arrayObj = Array.isArray(input['connections']) ? input['connections'] as object[] : [];
        for (let i = 0; i < arrayObj.length; i++) {
            const conn = new Connection();
            conn.Fill(arrayObj[i] as object);
            this.connections.push(conn);
        }
    }
}

/**
 * settings.json 的顶层记录：两段互不相干的设置，`wireguard` 与 `startup`。
 *
 * **老形状（顶层直接是那 7 个 WireGuard 字段、没有 wireguard 这个键）读侧必须继续认**：
 * 真机上现存的都是那一形状，而这个文件没有独立的迁移器——读侧的回退通道本身就是迁移通道
 * （冷启动 load 紧接 save 就把老形状写成新形状，与 groups.json 里那段 legacy 索引同一手法，
 * AGENTS.md §0.4）。写侧只写新形状。
 *
 * 两段**各自**解析、各自兜默认值：一段坏掉（人手改坏的字段、写一半被截断）不该把另一段一起
 * 退回默认。这与 connections.json / groups.json "坏一份不带崩另一份"是同一条规矩，只是这次
 * 两半在同一份文件里。注意 WireGuardSettings.doFill 在 routes 不是数组时**会抛**
 * （那是既有语义，见 drops_the_whole_settings_file_when_a_list_is_not_a_list），所以那个抛
 * 在这里被就地接住：一段读不出只丢那一段，不是整份文件。
 * 而"整份读不出"（parseRecordText 返回 undefined）仍然是全丢——那一路走的是调用方保留默认值。
 */
class SettingsRecordRoot extends ISerializable {
    wireGuard: WireGuardSettings;
    startup: StartupSettings;
    /**
     * 这一份是**老形状**：顶层没有 `wireguard` 这个键（那七个字段直接摆在顶层）。
     * 只由 doFill 写，只给 ConfigManager.saveConfigurations 的守卫读——它是"冷启动要不要
     * 把 settings.json 改写成新形状"的**唯一判据**，所以判定只能有一处。
     *
     * 文件缺失、为空、整份解不开都**不**置 true：那三种情况下内存里留的是内置默认值，
     * 拿它们去写盘等于用一份空配置盖掉磁盘上那份（可能只是坏了一小段、人工还能救的）文件。
     * 判据挂在记录对象上而不是让 ConfigManager 自己再看一眼正文，是为了不让"什么算老形状"
     * 出现第二个现场——那正是 `wireguard` 这个键名一度散在六处的坏法。
     */
    legacyFlatShape: boolean = false;

    constructor() {
        super('SettingsRecordRoot');
        this.wireGuard = new WireGuardSettings();
        this.startup = new StartupSettings();
    }

    protected doSerialize(): object {
        const obj: object = new Object();
        obj['wireguard'] = this.wireGuard.Serialize();
        obj['startup'] = this.startup.Serialize();
        return obj;
    }

    protected doFill(input: object): void {
        // JSON.parse('null') 会在这儿进来：在 null 上取属性是会抛的，而这一抛会被 parseRecordText
        // 吞成"整份 settings.json 读不出"。用 !input 而不是逐个比 null/undefined，见 parseLaunchPayload。
        if (!input) {
            return;
        }
        const raw: Object | undefined = input['wireguard'];
        const hasWireGuardSection = typeof raw === 'object' && raw !== null;
        // 有 wireguard 这个键就按新形状读；没有（老形状）或者它根本不是对象，就退回拿顶层当
        // WireGuard 段读——老文件里那 7 个字段本来就在顶层，多出来的 startup 键会被逐键白名单忽略。
        const wgSection = hasWireGuardSection ? raw as object : input;
        this.legacyFlatShape = !hasWireGuardSection;
        const wireGuard = new WireGuardSettings();
        try {
            wireGuard.Fill(wgSection);
            // 赋值放在 Fill 之后：一段读不出时留的是默认值，不是"填了一半"的那个实例。
            this.wireGuard = wireGuard;
        } catch (error) {
            Logger.Warn(TAG, `settings.json: the wireguard section is unreadable, keeping its defaults`);
        }

        const startupRaw: Object | undefined = input['startup'];
        // 没有这一段不是错误：老配置里没有它（它整个是这一版新加的），StartupSettings 的默认值
        // 就是"不自动连、跟着上次"。
        if (typeof startupRaw === 'object' && startupRaw !== null) {
            const startup = new StartupSettings();
            try {
                startup.Fill(startupRaw as object);
                this.startup = startup;
            } catch (error) {
                Logger.Warn(TAG, `settings.json: the startup section is unreadable, keeping its defaults`);
            }
        }
    }
}

/**
 * 一次改动要落盘的东西。path 一律相对配置目录，用的就是 backup/BackupModel 那套词汇
 * （GROUPS_FILE / CONNECTIONS_INDEX_FILE / SETTINGS_FILE / connectionConfigPath）——原先
 * ConfigManager 自己又拼了一遍 connections/<id>.json，两处不同源就是备份读不到配置的入口。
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
    /** 本次写入的订阅时间（0 = 这个组不是订阅组，没有打时间戳）。 */
    subscriptionUpdatedAt: number;
}

/**
 * 删组的结果。removedConnections 只含"这个组是它唯一引用"的连接——界面要按它说明删掉了多少条，
 * 而 ConfigManager 只照 changes.deletes 落盘，不自己再推一遍。
 */
export interface IGroupRemovalPlan {
    ok: boolean;
    removedConnections: string[];
    changes: IConfigChanges;
}

/** 连接与分组的 id 由它生成。界面给随机串，用例给确定序列，否则断言写不了新建连接的 id。 */
export type ConfigIdGenerator = () => string;

/**
 * 一次 ingestRecords 的现场结果，给 ConfigManager.saveConfigurations 的守卫用：
 * 冷启动的"load 紧接 save"原先**每次启动都无条件重写**两份索引，于是每次启动都有一个
 * TRUNC 截断窗口；有了这两个"要不要写"的标志，窗口就缩到"真要迁移/补种的那一次"。
 * 语义只在 ingestRecords 一处记录（seedDefaultGroups 被独立调用时不参与），
 * 判定在 ConfigModel.test.ets、落盘侧的守卫在 ConfigManager.test.ets 各自钉住。
 */
export interface IIngestFlags {
    /** 本轮真的从 groups.json 的 legacy 段合并进了至少一条 connections.json 里没有的 id（迁移要做）。 */
    migrationNeeded: boolean;
    /** seedDefaultGroups 本轮真的补上了兜底组（首启/配置被吞后的补种要做）。 */
    defaultsSeeded: boolean;
    /** 任一份索引"有正文但读不出"（文件缺失或为空不算）。这是"整份被吞成空"的现场证据。 */
    unreadableIndex: boolean;
    /**
     * settings.json 这一份是**老形状**（顶层没有 `wireguard` 键）。与 migrationNeeded 同一条
     * 语义、不同的文件：它回答"冷启动要不要把 settings.json 改写成新形状"。
     *
     * **文件缺失、为空、整份读不出都是 false**（见 SettingsRecordRoot.legacyFlatShape）：
     * 那三种情况下内存里留的是内置默认值，拿它们去写盘就等于用空配置盖掉磁盘上那份文件。
     * 判据与 groups.json 那段 legacy 索引一样只有一处，落盘侧的守卫在
     * ConfigManager.saveConfigurations。
     */
    settingsShapeOutdated: boolean;
}

function noChanges(): IConfigChanges {
    return { writes: [], deletes: [] };
}

/**
 * groups.json 里的订阅槽归一化：字段缺失（老配置）、不是对象、address 是空串或只有空格——
 * 统一变成一个"不是订阅组"的完整对象，让后面每一步都能直接读 address。
 * 规则本体在 ConfigRecords.readGroupSubscription，备份快照走的是同一个函数；
 * 两处各写一遍就是"备份里带着、读回来没了"的入口。
 */
function normalizeGroupSubscription(group: IGroup): void {
    const read = readGroupSubscription(group);
    group.subscription = read === undefined ? emptyGroupSubscription() : read;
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

/** 主出站里那一段可用端点：协议、address、端口（原样转成串），连带 settings 本身。 */
interface IEndpointParts {
    protocol: string;
    address: string;
    port: string;
    settings: JsonObject;
}

/**
 * 从正文里读主出站的端点。身份键和界面上的族属标记都走这一份——两处各解一遍就是新的不同源
 * （ConfigTags 那条规矩在读侧的翻版）。任何一段取不出来就返回 undefined，调用方按
 * "这条说不出端点"处理：宁可什么都不写，也不要猜一个错的。
 */
function primaryEndpoint(content: ConfigRoot): IEndpointParts | undefined {
    const outbounds = content.outbounds;
    if (outbounds === undefined || outbounds.length === 0) {
        return undefined;
    }
    const outbound = outbounds[0];
    const protocol = outbound.protocol;
    const settings = outbound.settings;
    if (protocol === undefined || settings === undefined) {
        return undefined;
    }
    const address = settings['address'];
    const port = settings['port'];
    if (typeof address !== 'string' || address.length === 0 || port === undefined) {
        return undefined;
    }
    return { protocol: protocol, address: address, port: port.toString(), settings: settings };
}

/**
 * 端点键：(协议, 地址, 端口)。它是下面 identityKeyOf 的前半段——导入匹配走的是那一个，这里只是
 * 被它复用；单独导出是因为"正文的形状对不对"看这三段就够（订阅侧的用例按它钉）。
 * 取不出可用字段时返回空串，空串不参与匹配——否则两条都缺 address 的连接会被认成同一条。
 */
export function endpointKeyOf(content: ConfigRoot): string {
    const endpoint = primaryEndpoint(content);
    if (endpoint === undefined) {
        return '';
    }
    return endpoint.protocol + '|' + endpoint.address + '|' + endpoint.port;
}

/**
 * 出站 settings 里的用户身份，只认本仓 sharelink 解析器写出来的两个字段：vmess/vless 是 uuid，
 * shadowsocks/SSD 是 password。别的形状（内核标准的 logins/vnext）这里不猜：取不到就退回纯端点键，
 * 最差是分不出"端点相同、只有用户身份看不出差别"的两条，而那两条在配置里本来就等价。
 */
function userIdOf(settings: JsonObject): string {
    const uuid = settings['uuid'];
    if (typeof uuid === 'string' && uuid.length > 0) {
        return uuid;
    }
    const password = settings['password'];
    if (typeof password === 'string' && password.length > 0) {
        return password;
    }
    return '';
}

/**
 * 认同一条连接用的完整身份键：端点 +（取得到时）用户身份。
 *
 * 只有端点不够。同一个机场经常把两条节点用**同一个名字**发出来，一条解析到 IPv4、一条解析到
 * IPv6；也可能是同一台服务器上两个只差 uuid 的账号。名字相同而端点/用户身份不同就是两条节点，
 * 谁都不能覆盖另一条。端点取不出来时仍然返回空串（不参与匹配），没有用户身份的协议（socks/http）
 * 就退回纯端点键。
 */
export function identityKeyOf(content: ConfigRoot): string {
    const endpoint = primaryEndpoint(content);
    if (endpoint === undefined) {
        return '';
    }
    const base = endpoint.protocol + '|' + endpoint.address + '|' + endpoint.port;
    const userId = userIdOf(endpoint.settings);
    return userId.length === 0 ? base : base + '|' + userId;
}

const FAMILY_IPV4 = 'IPv4';
const FAMILY_IPV6 = 'IPv6';
// addressFamily 的取值就是索引上那条 AddressFamily tag 的**值**（docs §4：'4' / '6' / 空串），
// 不是界面文字。上面那两串是上一版族属标记的显示文字，下一包（界面改读 tag + 展示表）一起退役。
const FAMILY_VALUE_IPV4 = '4';
const FAMILY_VALUE_IPV6 = '6';
const IPV4_PATTERN = /^(\d{1,3}\.){3}\d{1,3}$/;
const IPV6_PATTERN = /^[0-9a-fA-F.:]+$/;

/** 配置里的 IPv6 常写成 [2001:db8::1]（带端口时更是必须这么写），判族属前先把方括号去掉。 */
function bareAddress(address: string): string {
    const trimmed = address.trim();
    if (trimmed.startsWith('[') && trimmed.endsWith(']')) {
        return trimmed.substring(1, trimmed.length - 1);
    }
    return trimmed;
}

/**
 * address 属于哪一族：FAMILY_VALUE_IPV4('4') / FAMILY_VALUE_IPV6('6') / 空串（域名或读不出的写法）。
 * 只有字面量 IP 才给族属：域名里出现数字（"1.2.3.4.example"）不算，所以 IPv4 那一支
 * 还要把每段过一遍 ≤255。这一层判不出"这个域名解析到 v4 还是 v6"，那是 DNS 的事。
 *
 * 空串在这里只表示"这串 address 不是字面量 IP"，**不表示"端点读不出来"**——那是上一层
 * （addressFamilyValueOf）的事，它据此把 'domain' 和"没有这条 tag"分开。上一版把两件事都压成空串，
 * 是因为界面上都是"不显示"；docs D8 之后 'domain' 是有值但展示表里关掉，所以必须分得开。
 */
function addressFamily(address: string): string {
    const bare = bareAddress(address);
    if (bare.length === 0) {
        return '';
    }
    const hexGroups = bare.split(':');
    if (hexGroups.length > 1) {
        // 真正的 IPv6 字面量至少带两个 ':'（"::1" 也是）；只带一个的更像是把 "1.2.3.4:443"
        // 整段写进 address 那种手滑，不能算 v6——标不出就退成 'domain'，贴一个错的族属比不贴更坏。
        return hexGroups.length >= 3 && IPV6_PATTERN.test(bare) ? FAMILY_VALUE_IPV6 : '';
    }
    if (!IPV4_PATTERN.test(bare)) {
        return '';
    }
    for (const octet of bare.split('.')) {
        if (Number.parseInt(octet, 10) > 255) {
            return '';
        }
    }
    return FAMILY_VALUE_IPV4;
}

/**
 * 主出站那条 AddressFamily tag 的值：'4' / '6' / 'domain'。
 * 空串 = **这一条不打**：正文里连端点都读不出来（缺 outbounds / settings / port）。
 * 有 address 但不是字面量 IP（域名、写坏的 IP）才是 'domain'——这一层判不出它解析到哪一族。
 * 判定完全复用 primaryEndpoint + addressFamily："端点怎么取"和"什么算字面量 IP"各只有一份。
 */
function addressFamilyValueOf(content: ConfigRoot): string {
    const endpoint = primaryEndpoint(content);
    if (endpoint === undefined) {
        return '';
    }
    const family = addressFamily(endpoint.address);
    return family.length === 0 ? TAG_VALUE_DOMAIN : family;
}

/** 主出站的协议名，原样（vmess / vless / shadowsocks / …）。端点读不出来 → 空串，不打这条 tag。 */
function protocolValueOf(content: ConfigRoot): string {
    const endpoint = primaryEndpoint(content);
    return endpoint === undefined ? '' : endpoint.protocol;
}

/**
 * 派生 tag 的注册表——**扩展一个派生类型就是在这里加一行**（外加 ConnectionTags 里
 * TAG_TYPE_ORDER / DERIVED_TAG_TYPES 各一行；两份清单不同步会被
 * every_declared_derived_type_is_produced_and_reported_as_derived 那条用例抓到）。放在这个文件而不是
 * ConnectionTags.ts 的理由见文件头：取值要用 primaryEndpoint / addressFamily，而那两处判定不许有第二个现场。
 * 取值返回空串就是"这条说不出"。
 */
const DERIVED_TAG_SOURCES: IDerivedTagSource[] = [
    { type: TAG_TYPE_ADDRESS_FAMILY, valueOf: addressFamilyValueOf },
    { type: TAG_TYPE_PROTOCOL, valueOf: protocolValueOf }
];

/**
 * 这份正文算得出的派生 tag（顺序与去重已经过 normalizeTags）。没有正文（undefined）、或者端点读不出，
 * 相应那几条就是**没有**而不是"空值"——索引上不留没信息的条目（docs §4）。
 * 只有这里列出的类型是派生的：`isDerivedTagType` 为假的 type 一律当用户可编辑的 tag，
 * 刷新派生时原样保留（见 applyContentTags）。
 */
export function derivedTagsOf(content: ConfigRoot | undefined): IConnectionTag[] {
    if (content === undefined) {
        return [];
    }
    const derived: IConnectionTag[] = [];
    for (const source of DERIVED_TAG_SOURCES) {
        if (!isDerivedTagType(source.type)) {
            // 注册表里有、词汇表里没有：这条会被当 manual 写进索引，用户就能把它改掉。出声，不静默。
            Logger.Warn(TAG, `derived tag source '${source.type}' is missing from DERIVED_TAG_TYPES`);
        }
        const value = source.valueOf(content);
        if (value.length === 0) {
            continue;
        }
        derived.push({ type: source.type, value: value });
    }
    return normalizeTags(derived);
}

/**
 * 这条连接在主出站上写的是哪一族地址：FAMILY_IPV4 / FAMILY_IPV6 / 空串（界面上留空）。
 *
 * **这是上一版族属标记的最后一层**：本包之后界面改读索引上的 AddressFamily tag（docs D5/D7/D8），
 * 这个函数与 ConfigManager 那套缓存一起退役，所以现在只做一次映射：把 tag 的值（'4' / '6'，见
 * addressFamilyValueOf）换成那两串界面文字，不在这儿再判一遍 IP。
 *
 * 空串就是"界面上不显示"，三种原因都算：address 是域名或写坏的 IP（'domain' 那一支——旧那套里没有
 * 第三种值，展示表也把它关掉），正文里连端点都读不出来，或者没有正文（undefined）。
 */
export function endpointFamilyOf(content: ConfigRoot | undefined): string {
    if (content === undefined) {
        return '';
    }
    const value = addressFamilyValueOf(content);
    if (value === FAMILY_VALUE_IPV4) {
        return FAMILY_IPV4;
    }
    if (value === FAMILY_VALUE_IPV6) {
        return FAMILY_IPV6;
    }
    return '';
}

/**
 * 批量导入里"按名字命中"能不能复用这条连接。它还没被本批占用就行；已经被占用时，只有两边的身份
 * 都说得出且不同才拒绝——身份取不出来就没有证据说明它们是两条节点，保持原来的"同名即同一条"。
 */
function allowsNameReuse(claimedKey: string | undefined, probeKey: string): boolean {
    if (claimedKey === undefined) {
        return true;
    }
    return claimedKey.length === 0 || probeKey.length === 0 || claimedKey === probeKey;
}

@ObservedV2
export class ConfigModel {
    @Trace private groups: Map<string, IGroup> = new Map();
    @Trace private connections: Map<string, Connection> = new Map();
    @Trace private wgSettings: WireGuardSettings = new WireGuardSettings();
    @Trace private startupSettings: StartupSettings = new StartupSettings();
    private readonly makeId: ConfigIdGenerator;
    /**
     * 最近一次 ingestRecords 的现场结果（语义见 IIngestFlags）。初始全 false 的含义是
     * "还没读过盘"：此时 saveConfigurations 的守卫会走"无迁移，跳过"那一支，
     * 与没有 load 就没有可写内容的直觉一致。
     */
    private ingestFlags: IIngestFlags = { migrationNeeded: false, defaultsSeeded: false, unreadableIndex: false,
        settingsShapeOutdated: false };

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

    public get startup(): StartupSettings {
        return this.startupSettings;
    }

    /** 最近一次 ingestRecords 的现场结果，只读。守卫逻辑在 ConfigManager.saveConfigurations。 */
    public get lastIngestFlags(): IIngestFlags {
        return this.ingestFlags;
    }

    public setWireGuard(settings: WireGuardSettings): void {
        this.wgSettings = settings;
    }

    /** 与 setWireGuard 对称：settings.json 只在落盘成功之后才推进它（见 saveStartupSettings）。 */
    public setStartup(startup: StartupSettings): void {
        this.startupSettings = startup;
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
        // 两份设置一起复位：reloadConfigurations() 走的就是这个，漏一份就是"上一轮的启动设置
        // 粘到下一轮"，而 settings.json 里没有那一段时读侧无从纠正（缺失 = 保留内存里的值）。
        this.startupSettings = new StartupSettings();
    }

    // ---------------------------------------------------------------- 读：摊平的文件文本 → 内存

    /**
     * groups.json / settings.json / connections.json 的正文（读不到就传 undefined）。这里只推进内存、
     * 不通知界面：通知由调用方决定，loadConfigurations() 冷启动时不通知，reloadConfigurations() 才通知。
     *
     * 连接索引有两个来源，两份解析**彼此独立**（一份坏不能带崩另一份），合并规则按 docs 的 P1-2 第 3 条：
     *   - connections.json 为准；
     *   - groups.json 里的 legacy 段只补前者没有的 id —— 半迁移状态（两份都在、内容已经有点漂）也稳定，
     *     而且下次 saveConfigurations 就把合并后的那一份整体写到新文件里。
     * 插入顺序是"connections.json 的顺序 + 只存在于 legacy 的那几条"：渲染时按 Map 的插入顺序落盘，
     * 所以读—写往返不会把索引打乱。
     *
     * `tags` 在这里**不需要也没有**再处理一遍：两条来源造索引条目走的是同一条读路（两个 Root 的 doFill
     * 都是 `new Connection()` + `Fill`），归一化在 Connection.doFill → ConnectionTags.normalizeTags 里做，
     * 只有一份。在这层再补一次就是第三个现场——那种写法下一眼看不出"legacy 那条到底归没归过"。
     */
    public ingestRecords(groupsText: string | undefined, settingsText: string | undefined,
        connectionsText: string | undefined): void {
        const merged: Map<string, Connection> = new Map();
        let migrationNeeded = false;
        let unreadableIndex = false;
        let settingsShapeOutdated = false;

        const index = parseRecordText(ConnectionsIndexRoot, connectionsText, CONNECTIONS_INDEX_FILE);
        if (index !== undefined) {
            for (const connection of index.connections) {
                merged.set(connection.id, connection);
            }
        } else if (connectionsText !== undefined && connectionsText.length > 0) {
            // "有正文但读不出"与"文件缺失/为空"是两回事：前者是写坏的现场（截断窗口留下的半份
            // JSON），后者是老配置本来就没有这份文件。守卫要区分的就是这个（IIngestFlags）。
            unreadableIndex = true;
        }

        const root = parseRecordText(GroupsRecordRoot, groupsText, GROUPS_FILE);
        if (root) {
            for (const group of root.groups) {
                // 读边界归一化：磁盘上的 subscription 可能是老配置里没有、也可能是人手改坏了一半。
                normalizeGroupSubscription(group);
                this.groups.set(group.id, group);
            }

            for (const connection of root.connections) {
                // 只补新索引里没有的 id：同一个 id 两处都有时以 connections.json 为准。
                if (merged.get(connection.id) === undefined) {
                    merged.set(connection.id, connection);
                    // 只有"真的补进了一条"才算迁移要做：新格式的 groups.json 没有 legacy 段，
                    // 这里循环空转，标志保持 false——那正是"冷启动不必回写"的常见形状。
                    migrationNeeded = true;
                }
            }
        } else if (groupsText !== undefined && groupsText.length > 0) {
            unreadableIndex = true;
        }

        for (const connection of merged.values()) {
            this.connections.set(connection.id, connection);
        }

        // settings.json 缺失或读不出时按 undefined 处理，这里保留内置默认值（两份都是：
        // 一段坏掉由 SettingsRecordRoot 自己兜住默认值，整份读不出才走到这里）。
        // settingsShapeOutdated 只在"读得出正文、且顶层没有 wireguard 键"时为 true
        // ——上面这个 if 不进就是 false，所以文件缺失与整份读不出天然不会触发回写。
        const settings = parseRecordText(SettingsRecordRoot, settingsText, SETTINGS_FILE);
        if (settings !== undefined) {
            this.wgSettings = settings.wireGuard;
            this.startupSettings = settings.startup;
            settingsShapeOutdated = settings.legacyFlatShape;
        }

        // 标志只在 ingestRecords 的语境里取用：seedDefaultGroups 也被独立调用（那是补种，
        // 不是"这一轮读到了什么"），所以在这里先问一句、不让它自己记账。
        const defaultsSeeded = !this.groups.has(DEFAULT_GROUP_ID) || !this.groups.has(SUBSCRIPTION_GROUP_ID);
        this.seedDefaultGroups();
        this.ingestFlags = { migrationNeeded: migrationNeeded, defaultsSeeded: defaultsSeeded,
            unreadableIndex: unreadableIndex, settingsShapeOutdated: settingsShapeOutdated };
    }

    /**
     * 兜底组的种子：配置文件里没有它们就补上，界面才有地方放连接（"换组"和导入都需要落点）。
     * id 用 ConfigRecords 里的常量——界面要按同一批 id 判断"这个组不给删"，两处各写一遍字面量就是不同源。
     */
    public seedDefaultGroups(): void {
        if (!this.groups.has(DEFAULT_GROUP_ID)) {
            const defaultGroup: IGroup = {
                id: DEFAULT_GROUP_ID,
                name: 'Default',
                connections: [],
                subscription: emptyGroupSubscription()
            };

            this.groups.set(defaultGroup.id, defaultGroup);
        }

        if (!this.groups.has(SUBSCRIPTION_GROUP_ID)) {
            const subscriptionGroup: IGroup = {
                id: SUBSCRIPTION_GROUP_ID,
                name: 'Subscription',
                connections: [],
                subscription: emptyGroupSubscription()
            };

            this.groups.set(subscriptionGroup.id, subscriptionGroup);
        }
    }

    // ---------------------------------------------------------------- 写：内存 → 要落盘的正文

    /**
     * groups.json：只剩分组。索引那一半不再写回来（读侧的 legacy 回退是单向的，写到 connections.json）。
     * 保留这个函数而不是并进 renderIndexRecords()：用例要单独断言 groups 那一半的形状。
     */
    public renderGroupsRecord(): IBackupFileEntry {
        const root = new GroupsRecordRoot();
        root.groups = Array.from(this.groups.values());
        return { path: GROUPS_FILE, content: renderRecordText(root) };
    }

    /** connections.json：连接索引。 */
    public renderConnectionsIndexRecord(): IBackupFileEntry {
        const root = new ConnectionsIndexRoot();
        root.connections = Array.from(this.connections.values());
        return { path: CONNECTIONS_INDEX_FILE, content: renderRecordText(root) };
    }

    /**
     * 两份索引的写计划，**顺序固定**为 connections.json → groups.json：groups.json 是引用方，
     * 引用方永远最后写（docs §3 第 4 条，把既有那条"索引写成功时它指向的正文已经在磁盘上"照原样延长）。
     *
     * 所有改动索引的 plan 都从这里取，而不是各自拼两份：这十处漏一处就是"索引与组不同批写"，
     * 那种坏法在真机上只会表现成"下次启动少了几条连接"，很难归因。只动组名、成员归属、订阅槽的改动
     * 也一样带上 connections.json——两份必须同批写，否则下次读到的就是半迁移状态。
     * 要连正文一起写的用 appendIndexRecords()，保证顺序是 正文 → connections.json → groups.json。
     */
    public renderIndexRecords(): IBackupFileEntry[] {
        const writes: IBackupFileEntry[] = [];
        writes.push(this.renderConnectionsIndexRecord());
        writes.push(this.renderGroupsRecord());
        return writes;
    }

    /** 把两份索引接在已经排好的正文后面（写序的唯一定义处是 renderIndexRecords）。 */
    private appendIndexRecords(writes: IBackupFileEntry[]): void {
        for (const write of this.renderIndexRecords()) {
            writes.push(write);
        }
    }

    /**
     * settings.json：`wireguard` + `startup` 两段一起写。
     *
     * **传实例而不是用当前值**：settings.json 只在写成功后才推进内存（见 saveWireGuardSettings /
     * saveStartupSettings），渲染器要能渲染"还没存上的那一份"。
     * 传**两份**而不是只传要改的那一份，是因为这个文件是一整份 TRUNC 重写：只渲染其中一段，
     * 另一段就会在这一次写入里被抹成默认值——"在设置页改了 WireGuard 参数，自动连接设置没了"
     * 就是这么来的。两个调用点（ConfigManager.saveWireGuardSettings / saveStartupSettings）
     * 各自把另一段从内存里的当前值带上。
     */
    public renderSettingsRecord(wireGuard: WireGuardSettings, startup: StartupSettings): IBackupFileEntry {
        const root = new SettingsRecordRoot();
        root.wireGuard = wireGuard;
        root.startup = startup;
        return { path: SETTINGS_FILE, content: renderRecordText(root) };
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
        const conn = this.insertConnection(group, connectionName, content);
        const writes: IBackupFileEntry[] = [this.renderConnectionRecord(conn.id, content)];
        this.appendIndexRecords(writes);
        return {
            ok: true,
            changes: {
                writes: writes,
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
        const created: IGroup = {
            id: this.makeId(), name: trimmed, connections: [], subscription: emptyGroupSubscription()
        };
        this.groups.set(created.id, created);
        return {
            id: created.id,
            created: true,
            changes: { writes: this.renderIndexRecords(), deletes: [] }
        };
    }

    /**
     * 组改名。只动 groups.json 里的显示名，成员与订阅槽都不碰——它们和名字没有派生关系，
     * 改名字不该让一个订阅组失掉地址或上次的更新时间。
     * 同名不去重：planCreateGroup 复用同名组是"导入别开两个组"，这里是用户明确要换名。
     */
    public planRenameGroup(groupId: string, name: string): IOperationPlan {
        const trimmed = name.trim();
        const group = this.groups.get(groupId);
        if (trimmed.length === 0 || group === undefined) {
            Logger.Error(TAG, `cannot rename group ${groupId} to '${trimmed}'`);
            return { ok: false, changes: noChanges() };
        }
        group.name = trimmed;
        return { ok: true, changes: { writes: this.renderIndexRecords(), deletes: [] } };
    }

    /**
     * 设订阅地址与订阅类型。空串表示取消订阅——把整个订阅槽清掉（连 updatedAt 与 type 一起归默认），
     * 因为"有地址但没有上次时间"和"没有地址但有上次时间"都是没有意义的中间态。
     * 地址只 trim，不做 URL 规范化：规范化会让存进去的和用户看到的不一样，而抓不抓得通
     * 是抓取那一层用 reason 说明的事（docs/qv2ray-group-subscription.md 里 Qv2ray 也是原样存）。
     *
     * type 默认 Auto，与改字段之前的调用方兼容；**"只改类型"也是合法的一次改动**：
     * 地址不变时 updatedAt 照旧保留，但写计划照常产生——类型真的变了，groups.json 就得重写。
     */
    public planSetGroupSubscription(groupId: string, address: string,
        type: SubscriptionType = SubscriptionType.Auto): IOperationPlan {
        const group = this.groups.get(groupId);
        if (group === undefined) {
            Logger.Error(TAG, `cannot set a subscription on unknown group ${groupId}`);
            return { ok: false, changes: noChanges() };
        }
        const trimmed = address.trim();
        if (trimmed.length === 0) {
            group.subscription = emptyGroupSubscription();
        } else {
            // 地址没变就别把上次的时间抹成"从没更新过"；换了地址就是另一份订阅，时间归零。
            // type 不参与这个判断：它总是按传入值存，哪怕地址一个字没动。
            const sameAddress = group.subscription.address === trimmed;
            const next: IGroupSubscription = {
                address: trimmed,
                updatedAt: sameAddress ? group.subscription.updatedAt : 0,
                type: type
            };
            group.subscription = next;
        }
        return { ok: true, changes: { writes: this.renderIndexRecords(), deletes: [] } };
    }

    /**
     * 删组，并连带删掉它引用的连接（含 connections/<id>.json）。三条规则要写明白：
     *   - 兜底组不给删：DEFAULT_GROUP_ID 删了 seedDefaultGroups 会补回来，而界面需要一个落点；
     *     SUBSCRIPTION_GROUP_ID 同理。界面按同一批常量先把这个菜单项藏掉，这里再兜一层。
     *   - 只删"这个组是它唯一引用"的连接。引用数当场从 groups 里推，不落计数器——
     *     Qv2ray 存了 __qvConnectionRefCount，订阅更新时直接改列表不动它，于是计数会漂、
     *     坏数据要等下次启动才被回收（docs/qv2ray-groups.md §6.2）。
     *   - 正在跑的连接不算阻碍：连接与启动没有引用关系（VpnLauncher 按 id 起内核），
     *       删掉正在用的连接是另一条既有行为，这里不新增判定。
     */
    public planRemoveGroup(groupId: string): IGroupRemovalPlan {
        const group = this.groups.get(groupId);
        if (group === undefined || groupId === DEFAULT_GROUP_ID || groupId === SUBSCRIPTION_GROUP_ID) {
            Logger.Error(TAG, `refusing to remove group ${groupId}`);
            return { ok: false, removedConnections: [], changes: noChanges() };
        }

        const removed: string[] = [];
        const deletes: string[] = [];
        for (const connId of group.connections) {
            if (removed.indexOf(connId) >= 0) {
                // 同一个组里重复列同一个 id 是坏数据（planRemove 也遇过），但不能因此多算一条删除、
                // 或者对同一个文件 unlink 两次——那会让界面上的计数和日志都失真。
                continue;
            }
            if (this.countGroupReferences(connId, groupId) > 0) {
                // 还有别的组引用它：摘掉本组的引用就够了，正文要留着。
                continue;
            }
            removed.push(connId);
            deletes.push(connectionConfigPath(connId));
            this.connections.delete(connId);
        }

        this.groups.delete(groupId);
        return { ok: true, removedConnections: removed, changes: { writes: this.renderIndexRecords(), deletes: deletes } };
    }

    /** 除了 fromGroupId 以外还有几个组引用这条连接。0 表示删掉这个组它就成了孤儿。 */
    private countGroupReferences(connId: string, fromGroupId: string): number {
        let count = 0;
        for (const group of this.groups.values()) {
            if (group.id !== fromGroupId && group.connections.indexOf(connId) >= 0) {
                count += 1;
            }
        }
        return count;
    }

    /**
     * 批量导入（订阅、机场包）的判断。两件事是逐条调用 addConnectionToGroup 做不到的：
     *   1. 只写一次索引——否则 N 条连接会把 connections.json / groups.json 各重写 N 次；
     *   2. 复用已有连接——身份键（协议 / 地址 / 端口 + 用户身份）相同就是同一条，先把它定下来；
     *      身份没中但名字相同也复用（节点换 IP、换 uuid 时不丢历史）。名字这一级是**本批一次性**的：
     *      同一个名字已经被一条身份不同的正文占用过就不再抢，所以订阅里同名的 IPv4/IPv6 两条会留下
     *      两条连接。对照 Qv2ray 更新订阅的策略：节点改名或换 IP 都不该丢掉这条连接的历史。
     *
     * existingContents 是调用方**一次性**读出的该组连接正文（读不到的就不要放进来）。原先这里是
     * 逐条 candidate 逐个 loadConnectionFromFile，N 条订阅最坏 O(N²) 次打开文件；而且新建连接的
     * 正文当时是 fire-and-forget 写出去的，同一批里重复的端点能不能被认同取决于那次写有没有完成。
     * 现在匹配只看 planned（existingContents 的副本 + 本次已计划正文的连接），结果与写的调度无关。
     *
     * importedAt 由调用方给（界面上是 Date.now()，用例给固定值）：时间戳是这次导入的事实之一，
     * 但决策层不该自己去取时钟——那会让每个用例都依赖运行时刻。目标组带订阅地址时把
     * subscription.updatedAt 推进到它；普通组不受影响。本期只有界面读这个值（显示"上次更新于"），
     * 没有自动刷新，所以不存 updateInterval——存了不用就是 Qv2ray 那个没有任何写入点的 importSource。
     *
     * 两条分支（复用 / 新建）都刷派生 tag：这一批本来就要重写这些连接的正文，标记不在同一批里换，
     * 磁盘上留下的就是旧正文对应的值（docs §3 不变量 2）。manual 一条都不动——订阅源不知道用户手加了什么。
     */
    public planImport(groupId: string, entries: IImportedConnection[],
        existingContents: Map<string, ConfigRoot>, importedAt: number): IImportPlan {
        const summary: IImportSummary = { created: 0, updated: 0, skipped: 0 };
        const group = this.groups.get(groupId);
        if (!group) {
            Logger.Error(TAG, `cannot import into unknown group ${groupId}`);
            summary.skipped = entries.length;
            return { ok: false, summary: summary, subscriptionUpdatedAt: 0, changes: noChanges() };
        }

        const planned = new Map<string, ConfigRoot>();
        existingContents.forEach((content: ConfigRoot, connId: string): void => {
            planned.set(connId, content);
        });

        // 第一趟只做身份认同，并且不改任何状态：这样"哪条连接被更强的证据占用"是先定下来的。
        // 单趟贪婪会有序列依赖——先按名字命中的一条会把正文写进 planned，后面那条本来能按身份
        // 精确命中的节点就只能开新 id，历史挂错了节点。
        const claimed = new Map<string, string>();
        const probeKeys: string[] = [];
        const byIdentity: (Connection | undefined)[] = [];
        for (const entry of entries) {
            const probeKey = identityKeyOf(entry.content);
            const target = this.findByIdentity(group, probeKey, planned);
            probeKeys.push(probeKey);
            byIdentity.push(target);
            if (target !== undefined && !claimed.has(target.id)) {
                claimed.set(target.id, probeKey);
            }
        }

        const writes: IBackupFileEntry[] = [];
        for (let index = 0; index < entries.length; index++) {
            const entry = entries[index];
            const probeKey = probeKeys[index];
            // 身份 → 名字 → 本批刚建出来的同身份（正文里重复出现的同一条链接）
            const existing = byIdentity[index]
                ?? this.findByName(group, entry.name, probeKey, claimed)
                ?? this.findByIdentity(group, probeKey, planned);
            if (existing !== undefined) {
                // 订阅里节点会改名，也常换 IP；两种情况都保留同一条连接
                existing.name = entry.name;
                // 复用分支同样要刷派生 tag：这条连接的正文这一次也被重写，标记不跟着换就是过期值。
                this.applyContentTags(existing, entry.content);
                writes.push(this.renderConnectionRecord(existing.id, entry.content));
                planned.set(existing.id, entry.content);
                claimed.set(existing.id, probeKey);
                summary.updated += 1;
                continue;
            }
            const conn = this.insertConnection(group, entry.name, entry.content);
            writes.push(this.renderConnectionRecord(conn.id, entry.content));
            planned.set(conn.id, entry.content);
            claimed.set(conn.id, probeKey);
            summary.created += 1;
        }

        const isSubscription = group.subscription.address.length > 0;
        if (isSubscription) {
            group.subscription.updatedAt = importedAt;
        }

        // 连接正文在前，然后 connections.json、最后 groups.json：索引写成功时它指向的文件已经在磁盘上了。
        this.appendIndexRecords(writes);
        return {
            ok: true,
            summary: summary,
            subscriptionUpdatedAt: isSubscription ? importedAt : 0,
            changes: { writes: writes, deletes: [] }
        };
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
            changes: { writes: this.renderIndexRecords(), deletes: [connectionConfigPath(connId)] }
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
        // 名字只存在索引里（现在这份索引就是 connections.json），连接正文不用动。
        return { ok: true, changes: { writes: this.renderIndexRecords(), deletes: [] } };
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

        return { ok: true, changes: { writes: this.renderIndexRecords(), deletes: [] } };
    }

    /**
     * 改正文。写计划从这一版起是**三份**：`connections/<id>.json` → `connections.json` → `groups.json`。
     *
     * Phase 1 这里特意只写正文一个文件——那时索引里没有一样是从正文派生出来的东西。现在有了：
     * 派生 tag 就存在 connections.json 的条目上，**必须与算出它的那份正文同批落盘**
     * （docs §3 不变量 2）。少了索引那两份，磁盘上留着的就是旧正文对应的标记，下次冷启动读回来
     * 界面上就是一个过期标记——比不显示更难归因。groups.json 一起带不是这里新增了改动，
     * 而是 renderIndexRecords 那条"两份索引必须同批写"的规则（漏一处就是半迁移状态）。
     */
    public planUpdateContent(connId: string, content: ConfigRoot): IOperationPlan {
        const conn = this.connections.get(connId);
        if (conn === undefined) {
            Logger.Error(TAG, `cannot update content of unknown connection ${connId}`);
            return { ok: false, changes: noChanges() };
        }
        this.applyContentTags(conn, content);
        const writes: IBackupFileEntry[] = [this.renderConnectionRecord(connId, content)];
        this.appendIndexRecords(writes);
        return { ok: true, changes: { writes: writes, deletes: [] } };
    }

    // ---------------------------------------------------------------- 内部

    /**
     * 只改内存和索引实例；连接正文由调用方放进 writes——两份索引各只写一次。
     * `content` 是这条连接即将落盘的正文：新建路径**必须**同时把它交给这里，否则索引里那条就是
     * 没有派生 tag 的记录（要补只能靠下一次读盘）。派生 tag 因此不需要每个调用点记得刷一次。
     */
    private insertConnection(group: IGroup, connectionName: string, content: ConfigRoot | undefined): Connection {
        const conn = new Connection();
        conn.id = this.makeId();
        conn.name = connectionName;
        this.applyContentTags(conn, content);
        this.connections.set(conn.id, conn);
        group.connections.push(conn.id);
        return conn;
    }

    /**
     * R1（docs §3 不变量 2/3）：正文换了，就把这条连接的派生 tag 换成按新正文算出来的那份，
     * manual（含磁盘上读回来的未知 type）一条都不动——`mergeTags` 只丢派生类型的旧值。
     * 写它的时机只有"同一次操作同时产出新正文"这一条：界面改 manual 走 planSetTags（下一包），
     * 备份还原不重算派生值。内存实例先更新，索引由调用方经 appendIndexRecords 带进**同一份**写计划。
     */
    private applyContentTags(conn: Connection, content: ConfigRoot | undefined): void {
        conn.tags = mergeTags(manualTagsOf(conn.tags), derivedTagsOf(content));
    }

    /**
     * 按身份键认同一条连接（协议 / 地址 / 端口 + 用户身份）：订阅里节点改名，或者同一条链接在
     * 正文里出现两次。身份取不出来（空串）就不参与——否则两条都缺 address 的会被认成同一条。
     * 要读每条连接的正文，所以只扫本组——一个订阅组通常就是几十个节点，代价可控。
     */
    private findByIdentity(group: IGroup, probeKey: string,
        planned: Map<string, ConfigRoot>): Connection | undefined {
        if (probeKey.length === 0) {
            return undefined;
        }
        for (const connId of group.connections) {
            const conn = this.connections.get(connId);
            if (conn === undefined) {
                continue;
            }
            const content = planned.get(connId);
            if (content !== undefined && identityKeyOf(content) === probeKey) {
                return conn;
            }
        }
        return undefined;
    }

    /**
     * 只有名字相同：节点换 IP、换 uuid 时保留同一条连接的历史。但这个名字命中如果在本批已经被
     * 一条身份不同的正文占用过就不再复用——机场用同一个名字发 IPv4/IPv6 两条节点时，两条都要留下，
     * 谁也不能把另一条覆盖掉。
     */
    private findByName(group: IGroup, entryName: string, probeKey: string,
        claimed: Map<string, string>): Connection | undefined {
        const name = entryName.trim();
        if (name.length === 0) {
            return undefined;
        }
        for (const connId of group.connections) {
            const conn = this.connections.get(connId);
            if (conn !== undefined && conn.name === name && allowsNameReuse(claimed.get(connId), probeKey)) {
                return conn;
            }
        }
        return undefined;
    }
}
