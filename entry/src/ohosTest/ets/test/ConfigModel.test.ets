// SPDX-License-Identifier: GPL-3.0-or-later

/**
 * 配置模型（决策 + 记录格式）的用例：纯逻辑，不建 context、不碰文件系统。
 *
 * 这一层能这么跑起来的前提是 ConfigModel 不 import fs / application / BuildProfile，
 * 也不 import ConfigCommon 那几个读写函数：输入是摊平的文件正文，输出是要落盘的
 * { path, content } 与要删的相对路径。落盘只在 core/config/ConfigManager.ets。
 * 注意"纯"这里指用例不用准备设备状态；Logger 仍然在用（ISerializable 的日志保持原样），
 * hilog 在测试进程里本来就能跑。
 *
 * 断言集中在最容易悄悄坏掉的东西上：磁盘格式（备份/还原按它读）、连接索引拆成 connections.json 之后
 * 的**双读单写**（老格式里的 legacy 索引读得到、新索引优先、坏一份不带崩另一份）、索引上 `tags` 那份
 * 字段（派生值怎么算、归一化与顺序、manual 不被自动改动、以及它和正文同批落盘——R1）、
 * settings.json 拆成 `wireguard` + `startup` 两段之后的**双形状读**（老的扁平形状读得进来、
 * 一段坏不带崩另一段、认不出的枚举退回默认）与"渲染两份实例"（存一段不许抹掉另一段）、
 * 导入时"身份优先、名字其次"的匹配（同名但 IPv4/IPv6、uuid 不同就是两条节点），以及"改一个连接不许把索引写 N 遍"。
 * id 用确定序列，否则新建连接的 id 没法断言。
 */

import { describe, expect, it, TestType } from '@ohos/hypium';
import { connectionConfigPath, CONNECTIONS_INDEX_FILE, GROUPS_FILE,
    SETTINGS_FILE } from '../../../main/ets/core/backup/BackupModel';
import { ConfigRoot } from '../../../main/ets/core/config/Config';
import {
    ConfigIdGenerator,
    ConfigModel,
    derivedTagsOf,
    endpointFamilyOf,
    endpointKeyOf,
    identityKeyOf,
    IConfigChanges,
    IGroupPlan,
    IImportPlan,
    IOperationPlan
} from '../../../main/ets/core/config/ConfigModel';
import {
    DEFAULT_GROUP_ID,
    IGroup,
    IImportedConnection,
    SUBSCRIPTION_GROUP_ID,
    SubscriptionType
} from '../../../main/ets/core/config/ConfigRecords';
import {
    DERIVED_TAG_TYPES,
    IConnectionTag,
    isDerivedTagType,
    manualTagsOf,
    mergeTags,
    normalizeTags,
    sameTagSet,
    tagsSignature
} from '../../../main/ets/core/config/ConnectionTags';
import { StartupSettings } from '../../../main/ets/core/config/StartupSettings';
import { WireGuardSettings } from '../../../main/ets/core/config/WgSettings';
import { AutoConnectPolicy, LaunchMode, StartupModePreference } from '../../../main/ets/core/vpnlaunch/LaunchModel';

// ---------------------------------------------------------------- 测试输入

/** 确定序列的 id 生成器：新建的组/连接按 c1、c2… 递增，断言才写得出来。 */
function makeIdSequence(): ConfigIdGenerator {
    let next = 0;
    return (): string => {
        next += 1;
        return `c${next}`;
    };
}

function rootOf(protocol: string, address: string, port: number): ConfigRoot {
    return JSON.parse('{"inbounds":[],"outbounds":[{"tag":"outbound","protocol":"' + protocol
        + '","settings":{"address":"' + address + '","port":' + port + ',"uuid":"u"}}],"router":{"rule":[]}}') as ConfigRoot;
}

/** 同一台服务器上两个不同 uuid 的账号：端点相同，只有用户身份不同。 */
function rootWithUser(protocol: string, address: string, port: number, user: string): ConfigRoot {
    return JSON.parse('{"inbounds":[],"outbounds":[{"tag":"outbound","protocol":"' + protocol
        + '","settings":{"address":"' + address + '","port":' + port + ',"uuid":"' + user
        + '"}}],"router":{"rule":[]}}') as ConfigRoot;
}

function entryOf(name: string, protocol: string, address: string, port: number): IImportedConnection {
    return { name: name, content: rootOf(protocol, address, port) };
}

function emptyContents(): Map<string, ConfigRoot> {
    return new Map<string, ConfigRoot>();
}

/**
 * planImport 要一个明确的时间戳（界面上是 Date.now()）。用例给定值：断言 subscription.updatedAt
 * 写得出来，而且不会因为跑到半夜就变红。
 */
const FIXED_IMPORT_AT = 1700000000000;

/** 建一个 fresh 模型：默认组 + 订阅组都在，连接索引为空（三份正文都读不到）。 */
function seededModel(): ConfigModel {
    const model = new ConfigModel(makeIdSequence());
    model.ingestRecords(undefined, undefined, undefined);
    return model;
}

/**
 * 夹具用的三份正文。members 是 groups 数组那一段，indexMembers 是连接索引那一段
 * （元素形状就是 Connection.Serialize()：id / name / metadata）。
 * 拆文件之前索引内联在 groups.json 里，拆出来之后是独立的 connections.json——两条读路都要有用例，
 * 所以这里三种形状都给一份，别在用例里手写一遍拼接。
 */
function legacyGroupsText(members: string, indexMembers: string): string {
    return '{"groups":' + members + ',"connections":' + indexMembers + '}';
}

function groupsTextOf(members: string): string {
    return '{"groups":' + members + '}';
}

function connectionsIndexText(indexMembers: string): string {
    return '{"connections":' + indexMembers + '}';
}

function writePaths(changes: IConfigChanges): string {
    return changes.writes.map((write): string => write.path).join(',');
}

function writeWith(changes: IConfigChanges, path: string): string | undefined {
    for (const write of changes.writes) {
        if (write.path === path) {
            return write.content;
        }
    }
    return undefined;
}

/**
 * settings.json 的正文夹具：只填两个顶层键之间那一段（`"wireguard": {...},\n  "startup": {...}`）。
 * 空串就是"只有 wireguard 那一段"——老形状与"没有 startup 段"两种形状都靠它拼出来，别在用例里
 * 手写一遍花括号，否则改一次磁盘形状要改十几处。
 */
function settingsText(sections: string): string {
    return `{\n  ${sections}\n}`;
}

/** 两段设置的内置默认值："什么都不做"。新用户第一次打开这个开关时界面上说的必须是真的。 */
function expectStartupDefaults(model: ConfigModel): void {
    expect(model.startup.autoConnect).assertEqual(AutoConnectPolicy.None);
    expect(model.startup.fixedConnectionId).assertEqual('');
    expect(model.startup.mode).assertEqual(StartupModePreference.FollowLast);
    expect(model.startup.lastConnectionId).assertEqual('');
    expect(model.startup.lastMode).assertUndefined();
}

function memberIds(model: ConfigModel, groupId: string): string {
    const group: IGroup | undefined = model.getGroup(groupId);
    return group === undefined ? '' : group.connections.join(',');
}

/** 某个连接在这次写计划里的正文；没有就返回空串，断言写成 includes 更好读。 */
function connectionText(changes: IConfigChanges, connId: string): string {
    const text = writeWith(changes, connectionConfigPath(connId));
    return text === undefined ? '' : text;
}

// ---------------------------------------------------------------- tag 的夹具

/**
 * tag 的 type 名与取值一律按字面量写：那两串就是磁盘上的词汇（connections.json 的条目字段，
 * 备份层按同一形状原样搬运，界面按它做展示表）。写成导入的常量，"改格式"这件事在用例里就看不见了。
 */
function tagOf(type: string, value: string): IConnectionTag {
    return { type: type, value: value };
}

/** 一组 tag 的一行可读形式：`AddressFamily=4,Protocol=vmess`。顺序、取值、条数全在这一串里。 */
function tagText(tags: IConnectionTag[]): string {
    return tags.map((tag: IConnectionTag): string => tag.type + '=' + tag.value).join(',');
}

/** 内存里那条连接当前的 tags——R1 的结果就是从这儿读出来的，界面上的行也读它。 */
function liveTags(model: ConfigModel, connId: string): IConnectionTag[] {
    const conn = model.getConnection(connId);
    return conn === undefined ? [] : conn.tags;
}

export default function configModelTest() {
    describe('configModelTest', () => {
        // ------------------------------------------------------------ 记录格式（磁盘契约）

        it('renders_groups_json_in_the_shape_the_backup_reads', TestType.FUNCTION, (): void => {
            const model = seededModel();
            const plan: IOperationPlan = model.planAddConnection('default', 'node-a', rootOf('vmess', 'a.example', 443));
            expect(plan.ok).assertTrue();

            const text = writeWith(plan.changes, GROUPS_FILE);
            expect(text !== undefined).assertTrue();
            if (text === undefined) {
                return;
            }
            // 2 空格缩进与字段名是备份读的东西，变了就是整片 diff 变色 / 还原读不到。
            expect(text.startsWith('{\n  "groups": [\n')).assertTrue();
            expect(text.includes('"id": "default"')).assertTrue();
            // 索引不再内联在 groups.json 里：groups.json 只有 groups，那条连接在 connections.json。
            // 顶层那个键（缩进 2）才是索引；组里也有一个 connections 数组（成员 id），所以必须按层级判。
            // 这一句钉的是"单写"这个决定（docs P1-8 (a)）——写回去就是双写，两份会漂。
            expect(text.includes('"id": "c1"')).assertFalse();
            expect(text.includes('\n  "connections":')).assertFalse();

            const indexText = writeWith(plan.changes, CONNECTIONS_INDEX_FILE);
            expect(indexText !== undefined).assertTrue();
            if (indexText === undefined) {
                return;
            }
            expect(indexText.startsWith('{\n  "connections": [\n')).assertTrue();
            expect(indexText.includes('"id": "c1"')).assertTrue();
            expect(indexText.includes('"name": "node-a"')).assertTrue();
            expect(indexText.includes('"metadata": {}')).assertTrue();
            // 写序：连接正文 → connections.json → groups.json（引用方永远最后写）。
            expect(writePaths(plan.changes))
                .assertEqual(`${connectionConfigPath('c1')},${CONNECTIONS_INDEX_FILE},${GROUPS_FILE}`);
            const connectionText = writeWith(plan.changes, connectionConfigPath('c1'));
            expect(connectionText !== undefined && connectionText.includes('"address": "a.example"')).assertTrue();
        });

        it('reads_back_what_it_rendered', TestType.FUNCTION, (): void => {
            const first = seededModel();
            const added = first.planAddConnection('default', 'node-a', rootOf('vmess', 'a.example', 443));
            const groupsText = writeWith(added.changes, GROUPS_FILE);
            const indexText = writeWith(added.changes, CONNECTIONS_INDEX_FILE);
            expect(groupsText !== undefined && indexText !== undefined).assertTrue();
            if (groupsText === undefined || indexText === undefined) {
                return;
            }

            const second = new ConfigModel(makeIdSequence());
            second.ingestRecords(groupsText, undefined, indexText);
            expect(second.getConnection('c1')?.name).assertEqual('node-a');
            expect(memberIds(second, 'default')).assertEqual('c1');
            // 逐字往返：同一份数据再渲染一次必须还是那段文本，否则还原会越写越变。
            // 拆成两份之后"逐字"这件事必须两份各自成立——索引挪了家，不能靠 groups.json 那份来对。
            expect(second.renderGroupsRecord().content).assertEqual(groupsText);
            expect(second.renderConnectionsIndexRecord().content).assertEqual(indexText);
        });

        // ------------------------------------------------------------ 索引拆文件的读路（P1-0 / 迁移矩阵）

        it('tolerates_a_groups_json_without_a_connections_section', TestType.FUNCTION, (): void => {
            // 这就是 P1-0 那个坑，也是本包的头号风险：新格式的 groups.json 里没有 connections 段。
            // 原先那行 input['connections'] as object[] 之后直接取 .length 会抛，而 parseRecordText
            // 把异常吞成 undefined → 整份 groups.json 被判不可用 → seedDefaultGroups 补两个空组 →
            // EntryAbility 紧接着的 saveConfigurations 把这份空配置写回磁盘：用户的分组在第二次启动时没了。
            // 这条用例钉的就是"没有这一段也照常可用"。
            const model = new ConfigModel(makeIdSequence());
            model.ingestRecords('{"groups":[{"id":"default","name":"Default","connections":["keep"],'
                + '"subscription":{"address":"https://example.test/sub","updatedAt":12}},'
                + '{"id":"mine","name":"Mine","connections":[]}]}', undefined, undefined);
            const group = model.getGroup('default');
            expect(group !== undefined).assertTrue();
            if (group === undefined) {
                return;
            }
            expect(group.name).assertEqual('Default');
            expect(group.subscription.address).assertEqual('https://example.test/sub');
            expect(model.getGroup('mine')?.name).assertEqual('Mine');
            expect(memberIds(model, 'default')).assertEqual('keep');
            // 索引没被这份文件带崩，但这里确实没有任何来源说得出这条连接——空索引 + 补上兜底组。
            expect(model.allConnections.size).assertEqual(0);
            expect(model.getGroup(SUBSCRIPTION_GROUP_ID) !== undefined).assertTrue();
        });

        it('tolerates_a_connections_section_that_is_not_an_array', TestType.FUNCTION, (): void => {
            // 人手改过的文件写得出来这些形状；null 连 typeof 守卫都过不了，只有一处判据能全挡住。
            const shapes: string[] = ['null', '{}', '"connections"', '7'];
            for (const shape of shapes) {
                const model = new ConfigModel(makeIdSequence());
                model.ingestRecords(legacyGroupsText('[{"id":"default","name":"Default","connections":[]}]', shape),
                    undefined, undefined);
                expect(model.getGroup('default') !== undefined).assertTrue();
                expect(model.allConnections.size).assertEqual(0);
            }
        });

        it('reads_the_index_out_of_the_legacy_section', TestType.FUNCTION, (): void => {
            // 只有老格式：索引完整读出来（读兼容是双读单写里的"双读"）。
            const model = new ConfigModel(makeIdSequence());
            model.ingestRecords(legacyGroupsText(
                '[{"id":"default","name":"Default","connections":["one","two"]}]',
                '[{"id":"one","name":"n-one","metadata":{}},{"id":"two","name":"n-two","metadata":{}}]'),
            undefined, undefined);
            expect(model.allConnections.size).assertEqual(2);
            expect(model.getConnection('one')?.name).assertEqual('n-one');
            expect(model.getConnection('two')?.name).assertEqual('n-two');
            expect(memberIds(model, 'default')).assertEqual('one,two');
            // 老格式读进来，写出去就是新格式：顶层不再有 connections 这一段（按缩进判，组里那个
            // 成员数组同名）。
            const rendered = model.renderGroupsRecord().content;
            expect(rendered.includes('\n  "connections":')).assertFalse();
            expect(model.renderConnectionsIndexRecord().content.includes('"name": "n-one"')).assertTrue();
        });

        it('prefers_connections_json_when_both_indexes_are_present', TestType.FUNCTION, (): void => {
            // 半迁移 / 手改：两份都有。规则是 connections.json 为准，legacy 只补它没有的 id。
            const model = new ConfigModel(makeIdSequence());
            model.ingestRecords(legacyGroupsText(
                '[{"id":"default","name":"Default","connections":["shared","only-legacy"]}]',
                '[{"id":"shared","name":"from-groups","metadata":{}},'
                + '{"id":"only-legacy","name":"legacy-only","metadata":{}}]'),
            undefined, connectionsIndexText(
                '[{"id":"shared","name":"from-index","metadata":{}},{"id":"only-index","name":"index-only","metadata":{}}]'));
            expect(model.getConnection('shared')?.name).assertEqual('from-index');
            expect(model.getConnection('only-index')?.name).assertEqual('index-only');
            // legacy 里那份独有的 id 仍然补得进来：两份合并而不是二选一。
            expect(model.getConnection('only-legacy')?.name).assertEqual('legacy-only');
            expect(model.allConnections.size).assertEqual(3);
        });

        it('keeps_groups_usable_when_the_connections_index_is_broken', TestType.FUNCTION, (): void => {
            // 坏一份不能带崩另一份：connections.json 是坏 JSON（人或同步写坏了一半）。
            const model = new ConfigModel(makeIdSequence());
            model.ingestRecords(legacyGroupsText(
                '[{"id":"default","name":"Default","connections":["one"]}]',
                '[{"id":"one","name":"n-one","metadata":{}}]'),
            undefined, '{ oops');
            expect(model.getGroup('default')?.name).assertEqual('Default');
            expect(model.allConnections.size).assertEqual(1);
            expect(model.getConnection('one')?.name).assertEqual('n-one');
        });

        it('keeps_the_index_usable_when_groups_json_is_broken', TestType.FUNCTION, (): void => {
            // 另一个方向：groups.json 读不出（这是既有语义，整份都不生效 + 补兜底组），
            // 但 connections.json 那份索引照常可用——两份解析彼此独立。
            const model = new ConfigModel(makeIdSequence());
            model.ingestRecords('{ oops', undefined,
                connectionsIndexText('[{"id":"one","name":"n-one","metadata":{}}]'));
            expect(model.allConnections.size).assertEqual(1);
            expect(model.getConnection('one')?.name).assertEqual('n-one');
            expect(Array.from(model.allGroups.keys()).join(',')).assertEqual(`${DEFAULT_GROUP_ID},${SUBSCRIPTION_GROUP_ID}`);
        });

        it('reports_migration_needed_only_when_the_legacy_section_contributes_an_id',
            TestType.FUNCTION, (): void => {
                // IIngestFlags.migrationNeeded 钉的是"冷启动要不要回写"的第一半：只有 legacy 段
                // 真的补进了 connections.json 里没有的 id 才算。落盘侧的守卫（ConfigManager 的
                // "无迁移不回写"）按它决定跳过还是重写，标志一漂，截断窗口就回到"每次启动"。
                const legacyOnly = new ConfigModel(makeIdSequence());
                legacyOnly.ingestRecords(legacyGroupsText(
                    '[{"id":"default","name":"Default","connections":["one"]}]',
                    '[{"id":"one","name":"n-one","metadata":{}}]'), undefined, undefined);
                expect(legacyOnly.lastIngestFlags.migrationNeeded).assertTrue();

                // 半迁移：legacy 里的 id 已经全在 connections.json 里——合并没有**补进**任何东西，
                // 迁移不必做（connections.json 为准，那条规则没产生新事实）。
                const overlap = new ConfigModel(makeIdSequence());
                overlap.ingestRecords(legacyGroupsText(
                    '[{"id":"default","name":"Default","connections":["one"]}]',
                    '[{"id":"one","name":"from-groups","metadata":{}}]'),
                undefined, connectionsIndexText('[{"id":"one","name":"from-index","metadata":{}}]'));
                expect(overlap.lastIngestFlags.migrationNeeded).assertFalse();

                // 纯新格式：两份都在、没有 legacy 段——最常见的冷启动形状，不必回写。
                const modern = new ConfigModel(makeIdSequence());
                modern.ingestRecords(
                    groupsTextOf('[{"id":"default","name":"Default","connections":[]},'
                        + '{"id":"subscription","name":"Subscription","connections":[]}]'),
                    undefined, connectionsIndexText('[]'));
                expect(modern.lastIngestFlags.migrationNeeded).assertFalse();
                // defaultsSeeded 也在这里钉一半：兜底组都从文件里读到了，没有补种。
                expect(modern.lastIngestFlags.defaultsSeeded).assertFalse();
            });

        it('reports_defaults_seeded_only_when_this_round_added_a_builtin_group',
            TestType.FUNCTION, (): void => {
                // 首启（三份都读不到）：兜底组是这一轮补的——冷启动必须把补种结果写下去，
                // 否则"首启两份都没有"这一格永远是空的。
                const fresh = new ConfigModel(makeIdSequence());
                fresh.ingestRecords(undefined, undefined, undefined);
                expect(fresh.lastIngestFlags.defaultsSeeded).assertTrue();
                expect(fresh.lastIngestFlags.migrationNeeded).assertFalse();

                // 只缺一个兜底组也算补种：磁盘上的 groups.json 少一段就是少一段。
                const partial = new ConfigModel(makeIdSequence());
                partial.ingestRecords(
                    groupsTextOf('[{"id":"default","name":"Default","connections":[]}]'),
                    undefined, undefined);
                expect(partial.lastIngestFlags.defaultsSeeded).assertTrue();
            });

        it('distinguishes_a_missing_file_from_an_unreadable_index', TestType.FUNCTION, (): void => {
            // IIngestFlags.unreadableIndex 钉的是"不拿空盖好数据"的判据：**有正文但读不出**
            // 与"文件缺失/为空"必须分得开——老配置本来就没有 connections.json，那不是坏。
            const bothBuiltin = '[{"id":"default","name":"Default","connections":[]},'
                + '{"id":"subscription","name":"Subscription","connections":[]}]';

            // 全缺失：读不到，但没有一份是"坏的"。
            const missing = new ConfigModel(makeIdSequence());
            missing.ingestRecords(undefined, undefined, undefined);
            expect(missing.lastIngestFlags.unreadableIndex).assertFalse();

            // 缺失与空文本都不算坏：空文件是写一半被清掉的形状，读侧与"没有"同义。
            const empty = new ConfigModel(makeIdSequence());
            empty.ingestRecords('', '', '');
            expect(empty.lastIngestFlags.unreadableIndex).assertFalse();

            // groups.json 有正文但解不开。
            const brokenGroups = new ConfigModel(makeIdSequence());
            brokenGroups.ingestRecords('{ oops', undefined, undefined);
            expect(brokenGroups.lastIngestFlags.unreadableIndex).assertTrue();

            // connections.json 坏、groups.json 好：坏一份也记（守卫要的是"任一份"）。
            const brokenIndex = new ConfigModel(makeIdSequence());
            brokenIndex.ingestRecords(groupsTextOf(bothBuiltin), undefined, '{ oops');
            expect(brokenIndex.lastIngestFlags.unreadableIndex).assertTrue();

            // settings.json 坏不算：它不是索引，吞了也只是回到内置默认值。
            const brokenSettings = new ConfigModel(makeIdSequence());
            brokenSettings.ingestRecords(groupsTextOf(bothBuiltin), 'not json', undefined);
            expect(brokenSettings.lastIngestFlags.unreadableIndex).assertFalse();
        });

        it('indexes_the_two_files_in_the_order_the_disk_writes_them', TestType.FUNCTION, (): void => {
            // 统一入口的写序：connections.json 在前、groups.json 在后；两处调用（建组只动 groups）
            // 也必须带齐两份，漏一处就是"索引与组不同批写"。
            const model = seededModel();
            const created = model.planCreateGroup('Air');
            expect(writePaths(created.changes)).assertEqual(`${CONNECTIONS_INDEX_FILE},${GROUPS_FILE}`);
            const renamed = model.planRenameGroup(created.id, 'Air Port');
            expect(writePaths(renamed.changes)).assertEqual(`${CONNECTIONS_INDEX_FILE},${GROUPS_FILE}`);
            expect(model.renderIndexRecords()[0].path).assertEqual(CONNECTIONS_INDEX_FILE);
            expect(model.renderIndexRecords()[1].path).assertEqual(GROUPS_FILE);
        });

        it('keeps_builtin_defaults_when_settings_are_unreadable', TestType.FUNCTION, (): void => {
            const model = seededModel();
            model.ingestRecords(undefined, 'not json', undefined);
            expect(model.wireGuard.mtu).assertEqual(1420);
            expect(model.wireGuard.privateKey).assertEqual('');
            // 整份读不出时**两段都**退回默认值：缺失与读不出都不是错误（AGENTS.md §0.4 那条）。
            expectStartupDefaults(model);

            // 渲染用的是传进去的那两份，不是当前值：saveWireGuardSettings / saveStartupSettings
            // 都只在写成功后才推进内存。
            const pending = new WireGuardSettings();
            pending.privateKey = 'pending';
            pending.mtu = 1280;
            const startup = new StartupSettings();
            startup.autoConnect = AutoConnectPolicy.Fixed;
            startup.fixedConnectionId = 'fixed-it';
            const rendered = model.renderSettingsRecord(pending, startup);
            expect(rendered.path).assertEqual(SETTINGS_FILE);
            expect(rendered.content.includes('"privateKey": "pending"')).assertTrue();
            expect(rendered.content.includes('"fixedConnectionId": "fixed-it"')).assertTrue();
            // 一段还没存上，另一段照旧：两份互不影响（这正是 renderSettingsRecord 收两份的理由）。
            expect(model.wireGuard.privateKey).assertEqual('');
            expect(model.startup.autoConnect).assertEqual(AutoConnectPolicy.None);
            model.setWireGuard(pending);
            model.setStartup(startup);
            expect(model.wireGuard.mtu).assertEqual(1280);
            expect(model.startup.fixedConnectionId).assertEqual('fixed-it');
        });

        it('reads_the_new_two_section_settings_shape', TestType.FUNCTION, (): void => {
            // 新形状：两段并列。逐字往返也要成立——否则还原会越写越变。
            const model = new ConfigModel(makeIdSequence());
            model.ingestRecords(undefined, settingsText(
                '"wireguard": { "privateKey": "k", "mtu": 1300, "routes": ["100.64.0.0/10"] },\n'
                + '  "startup": { "autoConnect": "fixed", "fixedConnectionId": "c-fixed", '
                + '"mode": "wgOnly", "lastConnectionId": "c-last", "lastMode": "wgOnly" }'), undefined);

            expect(model.wireGuard.privateKey).assertEqual('k');
            expect(model.wireGuard.mtu).assertEqual(1300);
            expect(JSON.stringify(model.wireGuard.routes)).assertEqual('["100.64.0.0/10"]');
            expect(model.startup.autoConnect).assertEqual(AutoConnectPolicy.Fixed);
            expect(model.startup.fixedConnectionId).assertEqual('c-fixed');
            expect(model.startup.mode).assertEqual(StartupModePreference.WgOnly);
            expect(model.startup.lastConnectionId).assertEqual('c-last');
            expect(model.startup.lastMode).assertEqual(LaunchMode.WgOnly);

            const rendered = model.renderSettingsRecord(model.wireGuard, model.startup);
            expect(rendered.path).assertEqual(SETTINGS_FILE);
            // 2 空格缩进与两个顶层键名是备份/还原按它读的东西。
            expect(rendered.content.startsWith('{\n  "wireguard": {\n')).assertTrue();
            expect(rendered.content.includes('\n  "startup": {\n')).assertTrue();
            expect(rendered.content.includes('"lastMode": "wgOnly"')).assertTrue();
            // 逐字往返。
            const second = new ConfigModel(makeIdSequence());
            second.ingestRecords(undefined, rendered.content, undefined);
            expect(second.renderSettingsRecord(second.wireGuard, second.startup).content).assertEqual(rendered.content);
        });

        it('reads_the_old_flat_settings_shape_as_the_wireguard_section', TestType.FUNCTION, (): void => {
            // 老形状：顶层直接是那 7 个字段、没有 wireguard 这个键，也没有 startup。真机上现存的都是它，
            // 读侧的回退通道本身就是迁移通道（冷启动 load 紧接 save 会写成新形状）。
            const model = new ConfigModel(makeIdSequence());
            model.ingestRecords(undefined,
                '{\n  "privateKey": "k",\n  "mtu": 1300,\n  "routes": ["100.64.0.0/10", ""]\n}', undefined);
            expect(model.wireGuard.privateKey).assertEqual('k');
            expect(model.wireGuard.mtu).assertEqual(1300);
            // 空串被 doFill 丢掉，这是既有行为，钉住它别在重构里漂走。
            expect(JSON.stringify(model.wireGuard.routes)).assertEqual('["100.64.0.0/10"]');
            // 没有 startup 那一段就是默认值，不是错误、也不抛。
            expectStartupDefaults(model);
            const rendered = model.renderSettingsRecord(model.wireGuard, model.startup);
            expect(rendered.path).assertEqual(SETTINGS_FILE);
            // 写出去只写新形状：WireGuard 那一段进了 wireguard 子对象。
            expect(rendered.content.startsWith('{\n  "wireguard": {\n    "privateKey": "k",')).assertTrue();
            expect(rendered.content.includes('\n  "startup": {\n')).assertTrue();
        });

        it('renders_both_sections_so_saving_one_cannot_erase_the_other', TestType.FUNCTION, (): void => {
            // 两份实例同时进一份正文，而且渲染的是**传进来的**那两份：saveWireGuardSettings 只带新的
            // wireguard、saveStartupSettings 只带新的 startup，另一份都由调用方从内存里取当前值带上。
            const model = seededModel();
            const wireGuard = new WireGuardSettings();
            wireGuard.peerEndpoint = 'wg.example:51820';
            const startup = new StartupSettings();
            startup.mode = StartupModePreference.Full;
            startup.lastConnectionId = 'c-last';
            startup.lastMode = LaunchMode.FullVpn;

            const rendered = model.renderSettingsRecord(wireGuard, startup);
            expect(rendered.content.includes('"peerEndpoint": "wg.example:51820"')).assertTrue();
            expect(rendered.content.includes('"mode": "full"')).assertTrue();
            expect(rendered.content.includes('"lastConnectionId": "c-last"')).assertTrue();
            // 两段各自完整：没设的键照样写出来（文件始终自描述，读侧不必猜缺键算什么）。
            expect(rendered.content.includes('"autoConnect": "none"')).assertTrue();
            expect(rendered.content.includes('"fixedConnectionId": ""')).assertTrue();
            expect(rendered.content.includes('"lastMode": "full"')).assertTrue();
            expect(rendered.content.includes('"privateKey": ""')).assertTrue();
        });

        it('falls_back_to_defaults_for_an_unrecognizable_startup_value', TestType.FUNCTION, (): void => {
            // settings.json 是人也能改的文件。枚举认不出（人手改的、将来删掉的成员）退回默认；
            // lastMode 认不出就是 undefined——"说不出上次的模式"与"上次的模式是某个默认值"是两回事。
            const model = new ConfigModel(makeIdSequence());
            model.ingestRecords(undefined, settingsText(
                '"wireguard": { "privateKey": "kept" },\n'
                + '  "startup": { "autoConnect": "whatever", "fixedConnectionId": 7, "mode": "WHATEVER", '
                + '"lastConnectionId": null, "lastMode": "sometimes" }'), undefined);
            // wireguard 那一段没坏，照常读进来：一段坏不带崩另一段。
            expect(model.wireGuard.privateKey).assertEqual('kept');
            expect(model.startup.autoConnect).assertEqual(AutoConnectPolicy.None);
            expect(model.startup.fixedConnectionId).assertEqual('');
            expect(model.startup.mode).assertEqual(StartupModePreference.FollowLast);
            expect(model.startup.lastConnectionId).assertEqual('');
            expect(model.startup.lastMode).assertUndefined();

            // 整段缺失 / 不是对象 / 是 null：三种都是"默认值"，一个都不许抛。
            for (const section of ['', ',\n  "startup": {}', ',\n  "startup": null',
                ',\n  "startup": 7', ',\n  "startup": "followLast"']) {
                const broken = new ConfigModel(makeIdSequence());
                broken.ingestRecords(undefined,
                    '{\n  "wireguard": { "privateKey": "kept" }' + section + '\n}', undefined);
                expect(broken.wireGuard.privateKey).assertEqual('kept');
                expectStartupDefaults(broken);
            }

            // lastMode 缺失与写成空串是同一个意思：没有上一次。
            const absent = new ConfigModel(makeIdSequence());
            absent.ingestRecords(undefined, settingsText('"wireguard": { "privateKey": "k" },\n'
                + '  "startup": { "lastConnectionId": "c1" }'), undefined);
            expect(absent.startup.lastConnectionId).assertEqual('c1');
            expect(absent.startup.lastMode).assertUndefined();
        });

        it('keeps_the_wireguard_defaults_when_only_that_section_is_broken', TestType.FUNCTION, (): void => {
            // 一段坏掉只丢那一段：routes 不是数组时 WireGuardSettings.doFill 会抛（既有语义，见下一条），
            // 那个抛在这里被 SettingsRecordRoot 就地接住，startup 那一段照常读得进来。
            const model = new ConfigModel(makeIdSequence());
            model.ingestRecords(undefined, settingsText(
                '"wireguard": { "privateKey": "k", "routes": 7 },\n'
                + '  "startup": { "autoConnect": "last" }'), undefined);
            expect(model.wireGuard.privateKey).assertEqual('');
            expect(model.wireGuard.routes.length).assertEqual(0);
            expect(model.wireGuard.mtu).assertEqual(1420);
            expect(model.startup.autoConnect).assertEqual(AutoConnectPolicy.Last);
        });

        it('keeps_the_defaults_when_a_settings_value_has_the_wrong_type', TestType.FUNCTION, (): void => {
            // settings.json 是人也能改的文件。类型不对的字段保持原值而不是写成 undefined：
            // 那会顺着 IWgParams 流进 Generation，变成在 undefined 上取 .length 这种运行期错误。
            const model = new ConfigModel(makeIdSequence());
            model.ingestRecords(undefined, '{ "privateKey": 7, "peerPublicKey": null,'
                + ' "peerEndpoint": true, "localIp": [], "mtu": "1420", "keepaliveInterval": null }', undefined);
            expect(model.wireGuard.privateKey).assertEqual('');
            expect(model.wireGuard.peerPublicKey).assertEqual('');
            expect(model.wireGuard.peerEndpoint).assertEqual('');
            expect(model.wireGuard.localIp).assertEqual('');
            expect(model.wireGuard.mtu).assertEqual(1420);
            expect(model.wireGuard.keepaliveInterval).assertEqual(25);
        });

        it('drops_the_whole_settings_section_when_a_list_is_not_a_list', TestType.FUNCTION, (): void => {
            // routes 不是数组时，doFill 里那条 for..of 会抛。一段之内的语义仍然是"全有或全无"：
            // 抛了就连先填进去的 privateKey 一起不要（SettingsRecordRoot 把赋值放在 Fill 之后），
            // 不留"半份"的中间态。**变的只是它不再连累另一段**——那个抛现在被就地接住，
            // 见上一条 keeps_the_wireguard_defaults_when_only_that_section_is_broken。
            const model = new ConfigModel(makeIdSequence());
            model.ingestRecords(undefined, '{ "privateKey": "k", "routes": 7 }', undefined);
            expect(model.wireGuard.privateKey).assertEqual('');
            expect(model.wireGuard.routes.length).assertEqual(0);
            expect(model.wireGuard.mtu).assertEqual(1420);
        });

        // ------------------------------------------------------------ 默认组与建组

        it('seeds_default_and_subscription_groups_only_once', TestType.FUNCTION, (): void => {
            const model = seededModel();
            model.ingestRecords(undefined, undefined, undefined);
            // 用 ConfigRecords 里的常量而不是字面量：界面按同一批 id 判断"这个组不给删"，
            // 两边各写一遍字面量就没有任何机械保证了。
            expect(Array.from(model.allGroups.keys()).join(','))
                .assertEqual(`${DEFAULT_GROUP_ID},${SUBSCRIPTION_GROUP_ID}`);
            expect(model.allGroups.get(DEFAULT_GROUP_ID)?.name).assertEqual('Default');
        });

        it('reuses_a_group_with_the_same_name_and_writes_nothing_for_it', TestType.FUNCTION, (): void => {
            const model = seededModel();
            const plan: IGroupPlan = model.planCreateGroup('  Air  ');
            expect(plan.id).assertEqual('c1');
            expect(plan.created).assertTrue();
            // 建组只改 groups.json，但写计划里必须同时带上 connections.json：两份索引不同批写，
            // 中间被杀掉就留下"索引有了、组没了"或反之的半迁移状态。
            expect(plan.changes.writes.length).assertEqual(2);

            // 名字存的是 trim 后的；再建一次同名应当复用，并且不产生第二次写盘。
            const again = model.planCreateGroup('Air');
            expect(again.id).assertEqual('c1');
            expect(again.created).assertFalse();
            expect(again.changes.writes.length).assertEqual(0);
            expect(model.allGroups.get('c1')?.name).assertEqual('Air');

            expect(model.planCreateGroup('   ').id).assertEqual('');
        });

        // ------------------------------------------------------------ 批量导入的匹配

        it('reuses_a_same_named_connection_when_no_identity_hits', TestType.FUNCTION, (): void => {
            // 身份这一级没命中（这里连正文都没给），名字这一级必须还认得出：换 IP、甚至换协议
            // 都还是同一条连接，历史不丢。
            const model = seededModel();
            model.planAddConnection('subscription', 'node-a', rootOf('vmess', 'a.example', 443));

            const plan: IImportPlan = model.planImport('subscription',
                [entryOf('node-a', 'ss', 'b.example', 8388)], emptyContents(), FIXED_IMPORT_AT);
            expect(plan.ok).assertTrue();
            expect(plan.summary.updated).assertEqual(1);
            expect(plan.summary.created).assertEqual(0);
            expect(plan.summary.skipped).assertEqual(0);
            // 同一条连接：换了内容、换了协议也还是它，历史不丢。
            expect(model.getConnection('c1') !== undefined).assertTrue();
            expect(memberIds(model, 'subscription')).assertEqual('c1');
            expect(writePaths(plan.changes))
                .assertEqual(`${connectionConfigPath('c1')},${CONNECTIONS_INDEX_FILE},${GROUPS_FILE}`);
        });

        it('matches_by_endpoint_when_the_name_is_gone', TestType.FUNCTION, (): void => {
            const model = seededModel();
            model.planAddConnection('subscription', 'node-a', rootOf('vmess', 'a.example', 443));
            const contents = new Map<string, ConfigRoot>();
            contents.set('c1', rootOf('vmess', 'a.example', 443));

            const plan = model.planImport('subscription', [entryOf('renamed-node', 'vmess', 'a.example', 443)],
                contents, FIXED_IMPORT_AT);
            expect(plan.summary.updated).assertEqual(1);
            expect(plan.summary.created).assertEqual(0);
            // 改名不换实例：界面靠 Connection 自己的 @Trace name 刷新。
            expect(model.getConnection('c1')?.name).assertEqual('renamed-node');
            expect(model.allConnections.size).assertEqual(1);
        });

        it('treats_duplicate_endpoints_inside_one_import_as_one_connection', TestType.FUNCTION, (): void => {
            const model = seededModel();
            // 两条名字不同、端点相同的：第一条建出来以后，第二条必须在内存里认同它——
            // 原先这取决于"刚 fire-and-forget 出去的文件写完没有"，会偶发开出两条。
            const plan = model.planImport('subscription',
                [entryOf('node-a', 'vmess', 'same.example', 443), entryOf('node-b', 'vmess', 'same.example', 443)],
                emptyContents(), FIXED_IMPORT_AT);
            expect(plan.summary.created).assertEqual(1);
            expect(plan.summary.updated).assertEqual(1);
            expect(model.allConnections.size).assertEqual(1);
            expect(model.getConnection('c1')?.name).assertEqual('node-b');
        });

        it('creates_a_connection_when_neither_match_hits', TestType.FUNCTION, (): void => {
            const model = seededModel();
            const plan = model.planImport('subscription', [entryOf('node-new', 'vmess', 'new.example', 1234)],
                emptyContents(), FIXED_IMPORT_AT);
            expect(plan.summary.created).assertEqual(1);
            expect(model.getConnection('c1')?.name).assertEqual('node-new');
            // 顺序也要钉：连接正文在前，然后是两份索引（connections.json → groups.json）。
            expect(writePaths(plan.changes))
                .assertEqual(`${connectionConfigPath('c1')},${CONNECTIONS_INDEX_FILE},${GROUPS_FILE}`);
        });

        it('writes_the_index_files_once_per_import', TestType.FUNCTION, (): void => {
            const model = seededModel();
            const plan = model.planImport('subscription',
                [entryOf('n1', 'vmess', 'h1.example', 1), entryOf('n2', 'vmess', 'h2.example', 2),
                    entryOf('n3', 'vmess', 'h3.example', 3)], emptyContents(), FIXED_IMPORT_AT);
            expect(plan.summary.created).assertEqual(3);
            // 逐条调用做不到这件事：同一个 groups.json 只该写一次——索引拆出来之后这条对
            // connections.json 同样成立，一条也不能多写。
            const groupsWrites = plan.changes.writes.filter((write): boolean => write.path === GROUPS_FILE);
            const indexWrites = plan.changes.writes
                .filter((write): boolean => write.path === CONNECTIONS_INDEX_FILE);
            expect(groupsWrites.length).assertEqual(1);
            expect(indexWrites.length).assertEqual(1);
            // 三条正文 + 两份索引。
            expect(plan.changes.writes.length).assertEqual(5);
            expect(writePaths(plan.changes)).assertEqual(`${connectionConfigPath('c1')},${connectionConfigPath('c2')},`
                + `${connectionConfigPath('c3')},${CONNECTIONS_INDEX_FILE},${GROUPS_FILE}`);
            // 索引里三条都在，且带上了它们的名字。
            const indexText = writeWith(plan.changes, CONNECTIONS_INDEX_FILE);
            expect(indexText !== undefined && indexText.includes('"name": "n1"')).assertTrue();
            expect(indexText !== undefined && indexText.includes('"name": "n3"')).assertTrue();
        });

        it('skips_everything_for_an_unknown_group', TestType.FUNCTION, (): void => {
            const model = seededModel();
            const plan = model.planImport('no-such-group', [entryOf('n1', 'vmess', 'h1.example', 1),
                entryOf('n2', 'vmess', 'h2.example', 2)], emptyContents(), FIXED_IMPORT_AT);
            expect(plan.ok).assertFalse();
            expect(plan.summary.skipped).assertEqual(2);
            expect(plan.summary.created).assertEqual(0);
            expect(plan.changes.writes.length).assertEqual(0);
            expect(plan.changes.deletes.length).assertEqual(0);
        });

        it('refuses_to_match_on_an_incomplete_endpoint', TestType.FUNCTION, (): void => {
            // 取不出可用字段就返回空串，空串不参与匹配——否则两条都缺 address 的会被认成同一条。
            expect(endpointKeyOf(JSON.parse('{"outbounds":[]}') as ConfigRoot)).assertEqual('');
            expect(endpointKeyOf(JSON.parse('{"outbounds":[{"settings":{"address":"h","port":1}}]}') as ConfigRoot))
                .assertEqual('');
            expect(endpointKeyOf(JSON.parse('{"outbounds":[{"protocol":"vmess"}]}') as ConfigRoot)).assertEqual('');
            expect(endpointKeyOf(JSON.parse('{"outbounds":[{"protocol":"vmess","settings":{"port":1}}]}') as ConfigRoot))
                .assertEqual('');
            expect(endpointKeyOf(JSON.parse('{"outbounds":[{"protocol":"vmess","settings":{"address":"","port":1}}]}') as ConfigRoot))
                .assertEqual('');
            expect(endpointKeyOf(rootOf('vmess', 'h.example', 443))).assertEqual('vmess|h.example|443');

            const model = seededModel();
            const noAddress = JSON.parse('{"outbounds":[{"protocol":"vmess","settings":{"port":1}}]}') as ConfigRoot;
            const plan = model.planImport('subscription', [
                { name: 'x', content: noAddress },
                { name: 'y', content: noAddress }
            ], emptyContents(), FIXED_IMPORT_AT);
            expect(plan.summary.created).assertEqual(2);
        });

        it('builds_the_identity_key_from_the_endpoint_plus_the_user_id', TestType.FUNCTION, (): void => {
            // 认同连接看的是身份键：光有端点分不出同一台服务器上的两个账号。
            expect(identityKeyOf(rootWithUser('vmess', 's.example', 443, 'u1')))
                .assertEqual('vmess|s.example|443|u1');
            const ss = JSON.parse('{"outbounds":[{"protocol":"shadowsocks","settings":{"address":"h","port":1,'
                + '"password":"pw"}}]}') as ConfigRoot;
            expect(identityKeyOf(ss)).assertEqual('shadowsocks|h|1|pw');
            // 没有用户身份的协议（socks/http）退回纯端点键；端点取不出来仍然是空串
            const socks = JSON.parse('{"outbounds":[{"protocol":"socks","settings":{"address":"h","port":1}}]}') as ConfigRoot;
            expect(endpointKeyOf(socks)).assertEqual('socks|h|1');
            expect(identityKeyOf(socks)).assertEqual('socks|h|1');
            expect(identityKeyOf(JSON.parse('{"outbounds":[]}') as ConfigRoot)).assertEqual('');
        });

        // ------------------------------------------------------------ 族属标记（上一版界面读的那一层）
        // 这三条现在钉的是 endpointFamilyOf —— 'IPv4' / 'IPv6' / 空串的**界面文字**，ConfigManager 的
        // 族属缓存还在用它，下一包（界面改读索引上的 tag）一起退役。判定本身的值域已经变成
        // '4' / '6' / 空串，那部分由下面的 tag 用例钉；两种写法在这里是同一批输入。

        it('labels_a_literal_ip_with_its_family', TestType.FUNCTION, (): void => {
            // 那一行只有三个取值：'IPv4' / 'IPv6' / 空串。两个常量在 ConfigModel 里没有导出，
            // 界面原样显示这个串，所以用例按字面量钉——改串就是改界面文案，得连着一起改。
            expect(endpointFamilyOf(rootOf('vmess', '1.2.3.4', 443))).assertEqual('IPv4');
            expect(endpointFamilyOf(rootOf('vmess', '2001:db8::1', 443))).assertEqual('IPv6');
            // 正文里写成 "[2001:db8::1]"（跟端口连写时必须这么写）是同一台机器；大写十六进制要认；
            // "::1" 这种缩写形式仍然是 IPv6。
            expect(endpointFamilyOf(rootOf('vmess', '[2001:db8::1]', 443))).assertEqual('IPv6');
            expect(endpointFamilyOf(rootOf('vmess', '2001:DB8::1', 443))).assertEqual('IPv6');
            expect(endpointFamilyOf(rootOf('vmess', '::1', 443))).assertEqual('IPv6');
        });

        it('leaves_a_domain_alone_when_no_family_can_be_told', TestType.FUNCTION, (): void => {
            // 只有字面量 IP 才标：域名解析到 v4 还是 v6 是 DNS 的事，这一层不猜，也不退一步去写地址
            // （原先同名提示那三级里的"说不出族属就贴地址"已经退役——列表上那一行现在只说族属）。
            // 注意这只是**界面文字**层的空串；tag 那一层这些形状各有其值（'domain'），
            // 由 derives_the_family_and_protocol_from_the_body 钉住——docs D8 之后"不显示"不等于"数据上没有"。
            expect(endpointFamilyOf(rootOf('vmess', 'a.example', 443))).assertEqual('');
            // 域名里出现数字不算 IPv4；每一段过一遍 ≤255 才能把 "999.1.1.1" 这种挡掉。
            expect(endpointFamilyOf(rootOf('vmess', '1.2.3.4.example', 443))).assertEqual('');
            expect(endpointFamilyOf(rootOf('vmess', '999.1.1.1', 443))).assertEqual('');
            expect(endpointFamilyOf(rootOf('vmess', '256.0.0.1', 443))).assertEqual('');
            // 只带一个 ':' 的不是 IPv6：那是把 "1.2.3.4:443" 整段写进 address 的手滑，
            // 认成 v6 就是贴一个错的族属，比不贴更坏。
            expect(endpointFamilyOf(rootOf('vmess', '1.2.3.4:443', 8443))).assertEqual('');
        });

        it('says_nothing_when_the_endpoint_cannot_be_read', TestType.FUNCTION, (): void => {
            // 没有正文（读不到、或还没落盘）就说不出族属：留空，而不是给一个"未知"。
            expect(endpointFamilyOf(undefined)).assertEqual('');
            // 端点的任何一段取不出来都算"说不出端点"。判定只有 primaryEndpoint 一份，
            // 所以这里缺什么都是同一个答案：空串（与 endpointKeyOf 那一条钉的是同一批形状；
            // tag 那一侧同一个形状对应的是"两条派生都没有"，见 derives_no_tag_when_the_endpoint_cannot_be_read）。
            expect(endpointFamilyOf(JSON.parse('{}') as ConfigRoot)).assertEqual('');
            expect(endpointFamilyOf(JSON.parse('{"outbounds":[]}') as ConfigRoot)).assertEqual('');
            expect(endpointFamilyOf(JSON.parse('{"outbounds":[{"protocol":"vmess"}]}') as ConfigRoot)).assertEqual('');
            expect(endpointFamilyOf(
                JSON.parse('{"outbounds":[{"protocol":"vmess","settings":{"address":"1.2.3.4"}}]}') as ConfigRoot))
                .assertEqual('');
            expect(endpointFamilyOf(
                JSON.parse('{"outbounds":[{"settings":{"address":"1.2.3.4","port":443}}]}') as ConfigRoot))
                .assertEqual('');
            // address 是空串也走这一支：端点说不出来，和"域名"那种说得出来但标不出是两回事，
            // 只是界面上的结果相同。
            expect(endpointFamilyOf(
                JSON.parse('{"outbounds":[{"protocol":"vmess","settings":{"address":"","port":443}}]}') as ConfigRoot))
                .assertEqual('');
        });

        // ------------------------------------------------------------ tag：从正文派生（docs §4）

        it('derives_the_family_and_protocol_from_the_body', TestType.FUNCTION, (): void => {
            // 派生 tag 就是两条，顺序按 TAG_TYPE_ORDER（AddressFamily → Protocol）。
            // AddressFamily 的值域现在是 '4' / '6' / 'domain' 三种：'domain' 是 docs D8 那条
            // "落盘但界面按展示表关掉"，界面上不显示不再等于数据上没有。
            expect(tagText(derivedTagsOf(rootOf('vmess', '1.2.3.4', 443))))
                .assertEqual('AddressFamily=4,Protocol=vmess');
            // 带方括号的 IPv6（跟端口连写时必须这么写）、大写十六进制、'::1' 缩写，都是同一族。
            expect(tagText(derivedTagsOf(rootOf('vmess', '[2001:db8::1]', 443))))
                .assertEqual('AddressFamily=6,Protocol=vmess');
            expect(tagText(derivedTagsOf(rootOf('trojan', '2001:DB8::1', 443))))
                .assertEqual('AddressFamily=6,Protocol=trojan');
            expect(tagText(derivedTagsOf(rootOf('vless', '::1', 443)))).assertEqual('AddressFamily=6,Protocol=vless');
            // 有 address 但不是字面量 IP → 'domain'：域名、写坏的 IPv4（每段要过 ≤255）、
            // 把 "1.2.3.4:443" 整段塞进 address 的手滑（只带一个 ':' 不算 v6）。
            expect(tagText(derivedTagsOf(rootOf('vmess', 'a.example', 443))))
                .assertEqual('AddressFamily=domain,Protocol=vmess');
            expect(tagText(derivedTagsOf(rootOf('shadowsocks', '999.1.1.1', 8388))))
                .assertEqual('AddressFamily=domain,Protocol=shadowsocks');
            expect(tagText(derivedTagsOf(rootOf('vmess', '256.0.0.1', 443))))
                .assertEqual('AddressFamily=domain,Protocol=vmess');
            expect(tagText(derivedTagsOf(rootOf('vmess', '1.2.3.4:443', 8443))))
                .assertEqual('AddressFamily=domain,Protocol=vmess');
            // 协议名原样带上，不映射、不改大小写：这一条要能在界面上对回正文里的那个出站。
            expect(tagText(derivedTagsOf(rootOf('Custom', '1.2.3.4', 443)))).assertEqual('AddressFamily=4,Protocol=Custom');
        });

        it('derives_no_tag_when_the_endpoint_cannot_be_read', TestType.FUNCTION, (): void => {
            // 没有正文（读不到、或还没落盘）→ 一条都不打，而不是打一个空值或"unknown"。
            expect(derivedTagsOf(undefined).length).assertEqual(0);
            // 端点的任何一段取不出来都算"说不出端点"：AddressFamily 与 Protocol 两条都没有——
            // 一条只说得出协议的正文，贴个协议名上去会让人以为这条连接别的都能说。
            // 判定只有 primaryEndpoint 一份，所以这几行与 endpointKeyOf / endpointFamilyOf 那几条
            // 钉的是同一批形状。
            expect(derivedTagsOf(JSON.parse('{}') as ConfigRoot).length).assertEqual(0);
            expect(derivedTagsOf(JSON.parse('{"outbounds":[]}') as ConfigRoot).length).assertEqual(0);
            expect(derivedTagsOf(JSON.parse('{"outbounds":[{"protocol":"vmess"}]}') as ConfigRoot).length)
                .assertEqual(0);
            expect(derivedTagsOf(
                JSON.parse('{"outbounds":[{"protocol":"vmess","settings":{"address":"1.2.3.4"}}]}') as ConfigRoot)
                .length).assertEqual(0);
            expect(derivedTagsOf(
                JSON.parse('{"outbounds":[{"settings":{"address":"1.2.3.4","port":443}}]}') as ConfigRoot).length)
                .assertEqual(0);
            // address 是空串：端点读不出，走的是上面那一支，不是 'domain'。
            expect(derivedTagsOf(
                JSON.parse('{"outbounds":[{"protocol":"vmess","settings":{"address":"","port":443}}]}') as ConfigRoot)
                .length).assertEqual(0);
            // 反过来的形状要说得清：没有 protocol 但有 address 时 primaryEndpoint 已经判"读不出端点"，
            // 所以不会出现"只有一条 AddressFamily、没有 Protocol"的半份派生结果。
            const half = JSON.parse('{"outbounds":[{"settings":{"address":"a.example","port":443}}]}') as ConfigRoot;
            expect(derivedTagsOf(half).length).assertEqual(0);
        });

        it('every_declared_derived_type_is_produced_and_reported_as_derived', TestType.FUNCTION, (): void => {
            // 两份清单必须同集合：ConfigModel 的 DERIVED_TAG_SOURCES（怎么算）与 ConnectionTags 的
            // DERIVED_TAG_TYPES（是不是派生）。漂了有两种坏法——只进注册表：这条会被当 manual，用户
            // 一改就把派生值顶掉；只进词汇表：它永远算不出来，却从不允许用户编辑。两个方向都在这儿钉。
            const derived = derivedTagsOf(rootOf('vmess', '1.2.3.4', 443));
            for (const type of DERIVED_TAG_TYPES) {
                const produced = derived.filter((tag: IConnectionTag): boolean => tag.type === type);
                expect(produced.length).assertEqual(1);
            }
            for (const tag of derived) {
                expect(isDerivedTagType(tag.type)).assertTrue();
            }
            // manual 那一侧一条都不该有：派生值混进 manual，下一次刷新就留不住了。
            expect(manualTagsOf(derived).length).assertEqual(0);
        });

        // ------------------------------------------------------------ tag：归一化与合并

        it('normalizes_duplicates_and_drops_empty_values', TestType.FUNCTION, (): void => {
            // 派生类型每个 type 最多一条：留第一条（正文里只有一个主出站，多出来的一定是坏数据）。
            expect(tagText(normalizeTags([tagOf('AddressFamily', '4'), tagOf('AddressFamily', '6')])))
                .assertEqual('AddressFamily=4');
            expect(tagText(normalizeTags([tagOf('Protocol', 'vmess'), tagOf('Protocol', 'trojan')])))
                .assertEqual('Protocol=vmess');
            // Manual 是唯一允许多值的类型：按 (type,value) 去重，并保持用户写入的先后顺序
            // （那个顺序就是界面上胶囊的顺序）。
            expect(tagText(normalizeTags([tagOf('Manual', 'b'), tagOf('Manual', 'a'), tagOf('Manual', 'b')])))
                .assertEqual('Manual=b,Manual=a');
            // 空值 / 空 type：整条丢掉。它们落在索引里就是一条没有信息量的记录，落在界面上是一个空胶囊。
            expect(tagText(normalizeTags([tagOf('Manual', ''), tagOf('', 'x'), tagOf('Manual', 'keep')])))
                .assertEqual('Manual=keep');
            // 非字符串的值也只能在这里挡：类型上它是 string，运行时不一定是——磁盘是人也能改的文件。
            // 走 JSON.parse 而不是字面量：这里要的就是"静态类型之外的那份运行时形状"。
            const runtimeShapes = '[{"type":"Manual","value":7},{"type":8,"value":"x"},'
                + '{"type":"Manual","value":null},{"type":null,"value":null},{"type":"Manual","value":"ok"}]';
            const broken = JSON.parse(runtimeShapes) as IConnectionTag[];
            expect(tagText(normalizeTags(broken))).assertEqual('Manual=ok');
            // 同一份形状从 tagsSignature 里也看不见（不是只归一化一条路挡得住）。
            expect(tagsSignature(broken)).assertEqual(tagsSignature([tagOf('Manual', 'ok')]));
        });

        it('orders_known_types_first_and_keeps_unknown_types', TestType.FUNCTION, (): void => {
            // 顺序是数据驱动的（TAG_TYPE_ORDER），没有按具体 type 的 if。
            expect(tagText(normalizeTags([
                tagOf('Whatever', 'u2'), tagOf('Whatever', 'u1'), tagOf('Manual', 'm'),
                tagOf('Protocol', 'vmess'), tagOf('AddressFamily', '4')
            ]))).assertEqual('AddressFamily=4,Protocol=vmess,Manual=m,Whatever=u2');
            // 未知 type 原样保留、排在已知类型之后并保持它们的相对顺序（u2 在 u1 之前就是输入里的顺序）；
            // 它按可编辑对待（isDerivedTagType 为假），也不在 MULTI_VALUE_TAG_TYPES 里，所以每个 type 只留一条。
            expect(isDerivedTagType('Whatever')).assertFalse();
        });

        it('merge_replaces_only_the_derived_tags', TestType.FUNCTION, (): void => {
            // R1 的核心：换派生、留 manual。一条都不许少——用户手加的 tag 被自动改动是最难解释的坏法。
            const existing = [
                tagOf('AddressFamily', '4'), tagOf('Protocol', 'vmess'),
                tagOf('Manual', 'home'), tagOf('Manual', 'work'), tagOf('Whatever', 'keep')
            ];
            expect(tagText(mergeTags(existing, derivedTagsOf(rootOf('trojan', '2001:db8::1', 443)))))
                .assertEqual('AddressFamily=6,Protocol=trojan,Manual=home,Manual=work,Whatever=keep');
            // 传进来的是整份现有 tag（没先取 manual）也必须一样：派生类型在这一歩一定被新值顶掉，
            // 否则"磁盘上手改过的 AddressFamily"会永远压着正文里算出来的那个。
            expect(tagText(mergeTags(existing, derivedTagsOf(rootOf('trojan', '1.1.1.1', 443)))))
                .assertEqual('AddressFamily=4,Protocol=trojan,Manual=home,Manual=work,Whatever=keep');
            // 正文读不出时派生是空的：这一句要的是"派生算不出来就不留旧值"——旧值是上一条正文的，
            // 而 manual 还是全留。
            expect(tagText(mergeTags(existing, derivedTagsOf(undefined))))
                .assertEqual('Manual=home,Manual=work,Whatever=keep');
        });

        it('compares_tag_sets_regardless_of_order', TestType.FUNCTION, (): void => {
            const one = [tagOf('AddressFamily', '4'), tagOf('Manual', 'home'), tagOf('Protocol', 'vmess')];
            const shuffled = [tagOf('Protocol', 'vmess'), tagOf('AddressFamily', '4'), tagOf('Manual', 'home')];
            // 界面用它判"这一行显示的还是不是当前那份 tag"：换个排列不该让一行重建。
            expect(sameTagSet(one, shuffled)).assertTrue();
            expect(tagsSignature(one)).assertEqual(tagsSignature(shuffled));
            // 差一个值就是两组不同的 tag（这正是"改 address 之后那一行要重画"的判据）。
            expect(sameTagSet(one, [tagOf('AddressFamily', '6'), tagOf('Manual', 'home'),
                tagOf('Protocol', 'vmess')])).assertFalse();
            // 空值 / 重复项按归一化之后再比：那两份在磁盘上是同一组东西。
            expect(sameTagSet(one, one.concat([tagOf('AddressFamily', '6'), tagOf('Manual', '')]))).assertTrue();
            expect(tagsSignature([])).assertEqual('');
            // 分隔符不会把两组不同的 (type,value) 撞进同一个串：键带长度前缀。
            expect(tagsSignature([tagOf('A', 'B|C')]) === tagsSignature([tagOf('A|B', 'C')])).assertFalse();
        });

        // ------------------------------------------------------------ tag 落到索引上（读盘 / R1）

        it('carries_the_tags_through_the_connections_index_verbatim', TestType.FUNCTION, (): void => {
            const first = seededModel();
            expect(first.planAddConnection('default', 'node-a', rootOf('vmess', '1.2.3.4', 443)).ok).assertTrue();
            const groups = first.renderGroupsRecord().content;
            const indexText = first.renderConnectionsIndexRecord().content;
            // `tags` 与 id / name / metadata 并列在索引条目上（docs §2.2）：备份层按同一个字段名、
            // 同一个 {type,value} 形状原样搬运，所以这里连字段名都要钉住。
            expect(indexText.includes('"tags": [')).assertTrue();
            expect(indexText.includes('"type": "AddressFamily"')).assertTrue();
            expect(indexText.includes('"value": "4"')).assertTrue();
            expect(indexText.includes('"type": "Protocol"')).assertTrue();

            const second = new ConfigModel(makeIdSequence());
            second.ingestRecords(groups, undefined, indexText);
            expect(tagText(liveTags(second, 'c1'))).assertEqual('AddressFamily=4,Protocol=vmess');
            // 逐字往返：读回来再渲染必须还是那一段文本，否则还原会越写越变。
            expect(second.renderGroupsRecord().content).assertEqual(groups);
            expect(second.renderConnectionsIndexRecord().content).assertEqual(indexText);
        });

        it('normalizes_the_tags_of_either_index_source', TestType.FUNCTION, (): void => {
            // 两条读路（connections.json / groups.json 里那段 legacy）过的是**同一个**归一化：
            // 两个 Root 的 doFill 都是 new Connection() + Fill。写成两套，半迁移状态下同一个 id
            // 就有两个答案；还原之后就是"groups.json 引用着索引里没有的标记"。
            const payload = '[{"id":"one","name":"n-one","tags":['
                + '{"type":"Whatever","value":"keep"},{"type":"Manual","value":"b"},'
                + '{"type":"AddressFamily","value":"6"},{"type":"AddressFamily","value":"4"},'
                + '{"type":"Manual","value":"b"},{"type":"Manual","value":"a"},{"type":"Protocol","value":7}'
                + '],"metadata":{}}]';
            const fromIndex = new ConfigModel(makeIdSequence());
            fromIndex.ingestRecords(groupsTextOf('[{"id":"default","name":"Default","connections":["one"]}]'),
                undefined, connectionsIndexText(payload));
            const fromLegacy = new ConfigModel(makeIdSequence());
            fromLegacy.ingestRecords(legacyGroupsText(
                '[{"id":"default","name":"Default","connections":["one"]}]', payload), undefined, undefined);
            // 派生类型只留第一条（6，不是 4）；Manual 去重并保持写入序（b 在前）；非字符串的 Protocol
            // 整项丢掉；未知 type 原样保留并排在已知类型之后。
            const expected = 'AddressFamily=6,Manual=b,Manual=a,Whatever=keep';
            expect(tagText(liveTags(fromIndex, 'one'))).assertEqual(expected);
            expect(tagText(liveTags(fromLegacy, 'one'))).assertEqual(expected);
        });

        it('writes_an_empty_tags_array_instead_of_omitting_the_field', TestType.FUNCTION, (): void => {
            const model = seededModel();
            // 端点读不出来的正文：两条派生都算不出，索引上落的是空数组——
            // 缺键与空数组在磁盘上必须是同一个意思，读侧不必猜"没有这个键算什么"。
            model.planAddConnection('default', 'broken-node', JSON.parse('{"outbounds":[]}') as ConfigRoot);
            expect(liveTags(model, 'c1').length).assertEqual(0);
            expect(model.renderConnectionsIndexRecord().content.includes('"tags": []')).assertTrue();

            // 老配置里根本没有这个键：读回来同样是空数组，不是 undefined，也不抛。
            const legacy = new ConfigModel(makeIdSequence());
            legacy.ingestRecords(legacyGroupsText('[{"id":"default","name":"Default","connections":["one"]}]',
                '[{"id":"one","name":"n-one","metadata":{}}]'), undefined, undefined);
            expect(liveTags(legacy, 'one').length).assertEqual(0);
            expect(legacy.renderConnectionsIndexRecord().content.includes('"tags": []')).assertTrue();

            // tags 写成别的形状只影响那一条，不带崩整份索引（"坏一份不带崩另一份"那条规则的同族）。
            const odd = new ConfigModel(makeIdSequence());
            odd.ingestRecords(undefined, undefined, connectionsIndexText(
                '[{"id":"two","name":"n-two","tags":"nope","metadata":{}},'
                + '{"id":"three","name":"n-three","tags":null,"metadata":{}},'
                + '{"id":"four","name":"n-four","tags":[{"type":"Manual"}],"metadata":{}}]'));
            expect(liveTags(odd, 'two').length).assertEqual(0);
            expect(liveTags(odd, 'three').length).assertEqual(0);
            expect(liveTags(odd, 'four').length).assertEqual(0);
            // 索引里这三条还在：读 tags 读不出不影响 id / name 那一份（界面上的行还得建得出来）。
            expect(odd.allConnections.size).assertEqual(3);
        });

        it('derives_the_tags_of_a_new_connection_from_the_body_written', TestType.FUNCTION, (): void => {
            const model = seededModel();
            expect(model.planAddConnection('default', 'node-a', rootOf('vmess', 'a.example', 443)).ok).assertTrue();
            // 新建路径的 tag 是随正文一起算的，不靠"下一次读到这条再补"（那是 R2，在 ConfigManager）。
            expect(tagText(liveTags(model, 'c1'))).assertEqual('AddressFamily=domain,Protocol=vmess');
            const added = model.planAddConnection('default', 'node-b', rootOf('vmess', '::1', 443));
            expect(added.ok).assertTrue();
            expect(tagText(liveTags(model, 'c2'))).assertEqual('AddressFamily=6,Protocol=vmess');
            expect(writePaths(added.changes))
                .assertEqual(`${connectionConfigPath('c2')},${CONNECTIONS_INDEX_FILE},${GROUPS_FILE}`);
            const indexText = writeWith(added.changes, CONNECTIONS_INDEX_FILE);
            expect(indexText !== undefined && indexText.includes('"value": "domain"')).assertTrue();
            expect(indexText !== undefined && indexText.includes('"value": "6"')).assertTrue();
        });

        it('refreshes_the_tags_on_both_branches_of_an_import', TestType.FUNCTION, (): void => {
            const model = seededModel();
            // 新建分支。
            const created = model.planImport('subscription', [entryOf('node-a', 'vmess', '1.2.3.4', 443)],
                emptyContents(), FIXED_IMPORT_AT);
            expect(created.summary.created).assertEqual(1);
            expect(tagText(liveTags(model, 'c1'))).assertEqual('AddressFamily=4,Protocol=vmess');

            // 复用分支（这里按名字命中：端点换了，身份对不上）——换 IP 就是换一族，标记不跟着换
            // 就是磁盘上留着一个说过"IPv4"的条目。
            const contents = new Map<string, ConfigRoot>();
            contents.set('c1', rootOf('vmess', '1.2.3.4', 443));
            const reused = model.planImport('subscription', [entryOf('node-a', 'vmess', '2001:db8::1', 443)],
                contents, FIXED_IMPORT_AT);
            expect(reused.summary.updated).assertEqual(1);
            expect(reused.summary.created).assertEqual(0);
            expect(tagText(liveTags(model, 'c1'))).assertEqual('AddressFamily=6,Protocol=vmess');
            const indexText = writeWith(reused.changes, CONNECTIONS_INDEX_FILE);
            expect(indexText !== undefined && indexText.includes('"value": "6"')).assertTrue();
            expect(indexText !== undefined && indexText.includes('"value": "4"')).assertFalse();
            // 改正文换标记，不动名字与成员归属（那是 planRename / planMove 的事）。
            expect(model.getConnection('c1')?.name).assertEqual('node-a');
            expect(memberIds(model, 'subscription')).assertEqual('c1');
        });

        it('refreshes_derived_tags_on_a_content_update_and_writes_the_indexes_with_them', TestType.FUNCTION,
            (): void => {
                // R1（docs §3 不变量 2）：索引里的 tag 必须与算出它的那份正文同批落盘。
                // Phase 1 这里只写正文一个文件，是因为那时索引里没有任何从正文派生的东西；现在有了。
                const model = new ConfigModel(makeIdSequence());
                // 先按索引读进一条"用户手加的 Manual + 旧派生"，再看换正文之后还剩什么。
                model.ingestRecords(groupsTextOf('[{"id":"default","name":"Default","connections":["c1"]}]'),
                    undefined, connectionsIndexText(
                        '[{"id":"c1","name":"node-a","tags":[{"type":"Manual","value":"home"},'
                        + '{"type":"AddressFamily","value":"4"},{"type":"Protocol","value":"vmess"}],'
                        + '"metadata":{}}]'));
                expect(tagText(liveTags(model, 'c1'))).assertEqual('AddressFamily=4,Protocol=vmess,Manual=home');

                const plan = model.planUpdateContent('c1', rootOf('trojan', '2001:db8::1', 443));
                expect(plan.ok).assertTrue();
                // 派生两条都换到新正文那份，manual 一个字没动（不变量 3）。
                expect(tagText(liveTags(model, 'c1'))).assertEqual('AddressFamily=6,Protocol=trojan,Manual=home');
                // 写计划三份，顺序就是 renderIndexRecords 那一份：正文 → connections.json → groups.json。
                expect(writePaths(plan.changes))
                    .assertEqual(`${connectionConfigPath('c1')},${CONNECTIONS_INDEX_FILE},${GROUPS_FILE}`);
                const indexText = writeWith(plan.changes, CONNECTIONS_INDEX_FILE);
                expect(indexText !== undefined && indexText.includes('"value": "6"')).assertTrue();
                expect(indexText !== undefined && indexText.includes('"value": "home"')).assertTrue();
                expect(indexText !== undefined && indexText.includes('"value": "4"')).assertFalse();
                expect(indexText !== undefined && indexText.includes('"protocol"')).assertFalse();

                // 这份计划落到磁盘之后再读，拿到的就是新那份——不只是内存里对。
                const reloaded = new ConfigModel(makeIdSequence());
                reloaded.ingestRecords(writeWith(plan.changes, GROUPS_FILE), undefined, indexText);
                expect(tagText(liveTags(reloaded, 'c1'))).assertEqual('AddressFamily=6,Protocol=trojan,Manual=home');

                // 正文读不出端点的改动：派生清空，manual 留着（不是"保持旧派生值"）。
                model.planUpdateContent('c1', JSON.parse('{"outbounds":[]}') as ConfigRoot);
                expect(tagText(liveTags(model, 'c1'))).assertEqual('Manual=home');
            });

        it('keeps_same_named_nodes_with_different_addresses_apart', TestType.FUNCTION, (): void => {
            // 线上真实形状：机场把同一个名字发两条，一条 address 是 IPv4、一条是 IPv6。
            // 名字先命中就会让第二条覆盖第一条——用户看到的是"两条都变成了同一个地址"。
            const model = seededModel();
            const entries: IImportedConnection[] = [
                entryOf('node-a', 'vmess', '1.2.3.4', 443),
                entryOf('node-a', 'vmess', '2001:db8::1', 443)
            ];
            const plan = model.planImport('subscription', entries, emptyContents(), FIXED_IMPORT_AT);
            expect(plan.summary.created).assertEqual(2);
            expect(plan.summary.updated).assertEqual(0);
            expect(memberIds(model, 'subscription')).assertEqual('c1,c2');
            expect(connectionText(plan.changes, 'c1').includes('"address": "1.2.3.4"')).assertTrue();
            expect(connectionText(plan.changes, 'c2').includes('"address": "2001:db8::1"')).assertTrue();
        });

        it('does_not_churn_the_same_named_nodes_on_the_next_import', TestType.FUNCTION, (): void => {
            // 第二次更新：两条的正文都在 planned 里，各自按身份命中自己——不换 id、不再开新的。
            // 顺序颠倒也要一样，命中不能由 groups.json 里的排列决定。
            const model = seededModel();
            const entries: IImportedConnection[] = [
                entryOf('node-a', 'vmess', '1.2.3.4', 443),
                entryOf('node-a', 'vmess', '2001:db8::1', 443)
            ];
            expect(model.planImport('subscription', entries, emptyContents(), FIXED_IMPORT_AT).summary.created)
                .assertEqual(2);

            const contents = new Map<string, ConfigRoot>();
            contents.set('c1', rootOf('vmess', '1.2.3.4', 443));
            contents.set('c2', rootOf('vmess', '2001:db8::1', 443));

            const same = model.planImport('subscription', entries, contents, FIXED_IMPORT_AT);
            expect(same.summary.created).assertEqual(0);
            expect(same.summary.updated).assertEqual(2);
            const flipped = model.planImport('subscription', [entries[1], entries[0]], contents, FIXED_IMPORT_AT);
            expect(flipped.summary.created).assertEqual(0);
            expect(flipped.summary.updated).assertEqual(2);
            expect(model.allConnections.size).assertEqual(2);
            expect(memberIds(model, 'subscription')).assertEqual('c1,c2');
            expect(connectionText(flipped.changes, 'c1').includes('"address": "1.2.3.4"')).assertTrue();
            expect(connectionText(flipped.changes, 'c2').includes('"address": "2001:db8::1"')).assertTrue();
        });

        it('keeps_each_connection_on_its_own_node_whatever_the_entry_order_is', TestType.FUNCTION, (): void => {
            // 被这个 bug 压成一条的旧数据：组里只有 c1(IPv4)，这次订阅里有同名两条。
            // 身份匹配要先在整批上定下来，再来轮到名字——否则先到的 IPv6 会按名字把 c1 抢走，
            // IPv4 只能开新 id，历史挂错节点。
            const model = seededModel();
            model.planAddConnection('subscription', 'node-a', rootOf('vmess', '1.2.3.4', 443));
            const contents = new Map<string, ConfigRoot>();
            contents.set('c1', rootOf('vmess', '1.2.3.4', 443));

            const plan = model.planImport('subscription',
                [entryOf('node-a', 'vmess', '2001:db8::1', 443), entryOf('node-a', 'vmess', '1.2.3.4', 443)],
                contents, FIXED_IMPORT_AT);
            expect(plan.summary.created).assertEqual(1);
            expect(plan.summary.updated).assertEqual(1);
            expect(memberIds(model, 'subscription')).assertEqual('c1,c2');
            expect(connectionText(plan.changes, 'c1').includes('"address": "1.2.3.4"')).assertTrue();
            expect(connectionText(plan.changes, 'c2').includes('"address": "2001:db8::1"')).assertTrue();
        });

        it('tells_two_accounts_on_the_same_server_apart_by_uuid', TestType.FUNCTION, (): void => {
            // 端点相同、只有 uuid 不同：这是两个账号，不是同一条节点换了名字。
            const model = seededModel();
            const plan = model.planImport('subscription', [
                { name: 'node-a', content: rootWithUser('vmess', 's.example', 443, 'uuid-one') },
                { name: 'node-a', content: rootWithUser('vmess', 's.example', 443, 'uuid-two') }
            ], emptyContents(), FIXED_IMPORT_AT);
            expect(plan.summary.created).assertEqual(2);
            expect(connectionText(plan.changes, 'c1').includes('uuid-one')).assertTrue();
            expect(connectionText(plan.changes, 'c2').includes('uuid-two')).assertTrue();

            // 同一条链接出现两次仍然只算一条：名字与身份都一样时没有"两条"这回事。
            const contents = new Map<string, ConfigRoot>();
            contents.set('c1', rootWithUser('vmess', 's.example', 443, 'uuid-one'));
            const repeated = model.planImport('subscription', [
                { name: 'node-a', content: rootWithUser('vmess', 's.example', 443, 'uuid-one') },
                { name: 'node-a', content: rootWithUser('vmess', 's.example', 443, 'uuid-one') }
            ], contents, FIXED_IMPORT_AT);
            expect(repeated.summary.created).assertEqual(0);
            expect(repeated.summary.updated).assertEqual(2);
            expect(model.allConnections.size).assertEqual(2);
        });

        it('still_reuses_a_same_named_connection_when_only_its_address_changed', TestType.FUNCTION, (): void => {
            // 名字这一级不能丢：节点换 IP 时保留同一条连接的历史，这才是"更新订阅"而不是"重建列表"。
            const model = seededModel();
            model.planAddConnection('subscription', 'node-a', rootOf('vmess', 'old.example', 443));
            const contents = new Map<string, ConfigRoot>();
            contents.set('c1', rootOf('vmess', 'old.example', 443));

            const plan = model.planImport('subscription', [entryOf('node-a', 'vmess', 'new.example', 443)],
                contents, FIXED_IMPORT_AT);
            expect(plan.summary.created).assertEqual(0);
            expect(plan.summary.updated).assertEqual(1);
            expect(model.allConnections.size).assertEqual(1);
            expect(connectionText(plan.changes, 'c1').includes('"address": "new.example"')).assertTrue();
        });

        // ------------------------------------------------------------ 索引不变量

        it('removes_the_connection_from_every_group_that_lists_it', TestType.FUNCTION, (): void => {
            const model = new ConfigModel(makeIdSequence());
            // 一个连接被两个组引用（还原或坏数据都可能这样）：删除要把每个组里的引用都剔掉。
            // 这份夹具刻意还是老格式（索引内联在 groups.json 里）：删连接这条路上 legacy 也要走得通。
            model.ingestRecords(legacyGroupsText(
                '[{"id":"default","name":"Default","connections":["shared"]},'
                + '{"id":"other","name":"Other","connections":["shared"]}]',
                '[{"id":"shared","name":"s","metadata":{}}]'), undefined, undefined);
            expect(memberIds(model, 'default')).assertEqual('shared');
            expect(memberIds(model, 'other')).assertEqual('shared');

            const plan = model.planRemove('shared');
            expect(plan.ok).assertTrue();
            expect(memberIds(model, 'default')).assertEqual('');
            expect(memberIds(model, 'other')).assertEqual('');
            expect(model.getConnection('shared')).assertUndefined();
            expect(plan.changes.deletes.join(',')).assertEqual(`${connectionConfigPath('shared')}`);
            // 两份索引同批写（这条同时把 legacy 那份彻底搬到 connections.json）。
            expect(plan.changes.writes.length).assertEqual(2);
            expect(writePaths(plan.changes)).assertEqual(`${CONNECTIONS_INDEX_FILE},${GROUPS_FILE}`);
            expect(plan.changes.writes[0].content.includes('"id": "shared"')).assertFalse();

            expect(model.planRemove('missing').ok).assertFalse();
        });

        it('moves_a_connection_into_the_target_group_only_once', TestType.FUNCTION, (): void => {
            const model = new ConfigModel(makeIdSequence());
            // 新格式的两份正文：索引在 connections.json 里。
            model.ingestRecords(groupsTextOf(
                '[{"id":"default","name":"Default","connections":["c"]},'
                + '{"id":"other","name":"Other","connections":[]}]'), undefined,
            connectionsIndexText('[{"id":"c","name":"n","metadata":{}}]'));

            const plan = model.planMove('c', 'other');
            expect(plan.ok).assertTrue();
            expect(memberIds(model, 'other')).assertEqual('c');
            expect(memberIds(model, 'default')).assertEqual('');
            // 正文不动，只重写索引——两份都重写。
            expect(writePaths(plan.changes)).assertEqual(`${CONNECTIONS_INDEX_FILE},${GROUPS_FILE}`);

            expect(model.planMove('c', 'no-such-group').ok).assertFalse();
            expect(model.planMove('no-such-connection', 'default').ok).assertFalse();
        });

        it('rejects_an_empty_or_unknown_rename', TestType.FUNCTION, (): void => {
            const model = seededModel();
            model.planAddConnection('default', 'node-a', rootOf('vmess', 'a.example', 443));

            const empty = model.planRename('c1', '   ');
            expect(empty.ok).assertFalse();
            expect(empty.changes.writes.length).assertEqual(0);
            expect(model.getConnection('c1')?.name).assertEqual('node-a');

            const renamed = model.planRename('c1', '  node-b  ');
            expect(renamed.ok).assertTrue();
            expect(model.getConnection('c1')?.name).assertEqual('node-b');
            // 名字现在存在 connections.json 里：改名的写计划必须带上那一份（不带就是磁盘上还是旧名）。
            expect(writePaths(renamed.changes)).assertEqual(`${CONNECTIONS_INDEX_FILE},${GROUPS_FILE}`);
            expect(renamed.changes.writes[0].content.includes('"name": "node-b"')).assertTrue();

            expect(model.planRename('missing', 'x').ok).assertFalse();
        });

        it('refuses_a_content_update_or_an_add_for_things_that_do_not_exist', TestType.FUNCTION, (): void => {
            const model = seededModel();
            model.planAddConnection('default', 'node-a', rootOf('vmess', 'a.example', 443));
            // 改正文现在带索引（派生 tag 与正文同批落，见上一条 R1 用例
            // `refreshes_derived_tags_on_a_content_update_and_writes_the_indexes_with_them`），
            // 这里只钉"目标不存在就不许有任何写计划"：半份改动就是磁盘上多出一批没人引用的文件。
            const plan = model.planUpdateContent('missing', rootOf('vmess', 'h', 1));
            expect(plan.ok).assertFalse();
            expect(plan.changes.writes.length).assertEqual(0);
            expect(plan.changes.deletes.length).assertEqual(0);

            const unknownGroup = model.planAddConnection('no-such-group', 'x', rootOf('vmess', 'h', 1));
            expect(unknownGroup.ok).assertFalse();
            expect(unknownGroup.changes.writes.length).assertEqual(0);
        });

        it('clear_drops_everything_so_a_reload_cannot_merge_twice', TestType.FUNCTION, (): void => {
            const model = seededModel();
            model.planAddConnection('default', 'node-a', rootOf('vmess', 'a.example', 443));
            // 两份设置也一起复位：reloadConfigurations() 走的就是 clear()，漏一份就是
            // "上一轮的启动设置粘到下一轮"，而磁盘上没有那一段时读侧无从纠正。
            const wireGuard = new WireGuardSettings();
            wireGuard.privateKey = 'clear-me';
            const startup = new StartupSettings();
            startup.autoConnect = AutoConnectPolicy.Last;
            model.setWireGuard(wireGuard);
            model.setStartup(startup);

            model.clear();
            expect(model.allConnections.size).assertEqual(0);
            expect(model.allGroups.size).assertEqual(0);
            expect(model.wireGuard.privateKey).assertEqual('');
            expectStartupDefaults(model);
            model.ingestRecords(undefined, undefined, undefined);
            expect(JSON.stringify(Array.from(model.allGroups.keys()))).assertEqual('["default","subscription"]');
        });

        // ------------------------------------------------------------ 组：增删改查与订阅

        it('seeds_every_group_with_an_empty_subscription_slot', TestType.FUNCTION, (): void => {
            // 订阅槽是必填的：每个组都带一个 address 为空的槽，界面上"是不是订阅组"就只有
            // address 一个判据，groups.json 也一直自描述（对照 Qv2ray 的"等于默认值就不写"）。
            const model = seededModel();
            for (const group of Array.from(model.allGroups.values())) {
                expect(group.subscription.address).assertEqual('');
                expect(group.subscription.updatedAt).assertEqual(0);
            }
            const text = model.renderGroupsRecord().content;
            expect(text.includes('"subscription": {')).assertTrue();
            expect(text.includes('"address": ""')).assertTrue();
        });

        it('carries_the_subscription_through_groups_json', TestType.FUNCTION, (): void => {
            const first = seededModel();
            const created = first.planCreateGroup('Air Port');
            expect(created.id.length > 0).assertTrue();
            expect(first.planSetGroupSubscription(created.id, '  https://example.test/sub?token=1  ').ok).assertTrue();
            // 带一条连接：订阅槽与索引现在分在两份文件里，逐字往返必须两份各自成立。
            expect(first.planAddConnection(created.id, 'node-a', rootOf('vmess', 'a.example', 443)).ok).assertTrue();

            const text = first.renderGroupsRecord().content;
            const indexText = first.renderConnectionsIndexRecord().content;
            expect(text.includes('"address": "https://example.test/sub?token=1"')).assertTrue();
            expect(indexText.includes('"name": "node-a"')).assertTrue();

            const second = new ConfigModel(makeIdSequence());
            second.ingestRecords(text, undefined, indexText);
            const restored = second.getGroup(created.id);
            expect(restored !== undefined).assertTrue();
            if (restored === undefined) {
                return;
            }
            expect(restored.name).assertEqual('Air Port');
            expect(restored.subscription.address).assertEqual('https://example.test/sub?token=1');
            // 再渲染一次必须逐字一致：读—写这条路上不许有信息在中间被丢掉。
            expect(second.renderGroupsRecord().content).assertEqual(text);
            expect(second.renderConnectionsIndexRecord().content).assertEqual(indexText);
            // groups.json 里不再出现那段索引（双读单写：读回来也不会被写回去）。
            expect(text.includes('\n  "connections":')).assertFalse();
        });

        it('normalizes_a_half_written_subscription_to_none', TestType.FUNCTION, (): void => {
            // groups.json 是人也能改的文件。只有 updatedAt、或 address 是空白，都当"没有订阅"——
            // 留着的话"是不是订阅组"就有第二个判据，正是 Qv2ray 里 isSubscription 与 address 各自漂的坑。
            const model = new ConfigModel(makeIdSequence());
            model.ingestRecords(groupsTextOf('[{"id":"default","name":"Default","connections":[],'
                + '"subscription":{"updatedAt":12}}]'), undefined, undefined);
            const group = model.getGroup('default');
            expect(group !== undefined).assertTrue();
            if (group === undefined) {
                return;
            }
            expect(group.subscription.address).assertEqual('');
            expect(group.subscription.updatedAt).assertEqual(0);
        });

        it('survives_a_null_subscription_field', TestType.FUNCTION, (): void => {
            // `"subscription": null` 是写得出来的（人改过、或别的工具生成的）。typeof null === 'object'，
            // 少一道 null 守卫就会在读盘时抛——而这条路是 EntryAbility.onCreate 直接 await 的，
            // 抛出去就是后面不再保存配置、也不申请长时任务。
            const model = new ConfigModel(makeIdSequence());
            model.ingestRecords(groupsTextOf('[{"id":"default","name":"Default","connections":[],'
                + '"subscription":null}]'), undefined, undefined);
            const group = model.getGroup('default');
            expect(group !== undefined).assertTrue();
            if (group === undefined) {
                return;
            }
            expect(group.subscription.address).assertEqual('');
            expect(group.subscription.updatedAt).assertEqual(0);
        });

        it('trims_the_subscription_address_and_forgives_a_bad_timestamp', TestType.FUNCTION, (): void => {
            // address 是"是不是订阅组"的唯一判据，也是真要去抓取的地址：两侧的空格必须在读边界去掉，
            // 否则同一份订阅会被认成两组不同的地址。updatedAt 写成字符串（人改的）不能变成 NaN，
            // 只当"从没更新过"。这条判定与 BackupModel.parseSnapshotParts 用的是同一份
            // （ConfigRecords.readGroupSubscription），两处不许各写一遍。
            const model = new ConfigModel(makeIdSequence());
            model.ingestRecords(groupsTextOf('[{"id":"default","name":"Default","connections":[],'
                + '"subscription":{"address":"  https://example.test/sub?token=1  ","updatedAt":"1700000000000"}}]'),
            undefined, undefined);
            const group = model.getGroup(DEFAULT_GROUP_ID);
            expect(group !== undefined).assertTrue();
            if (group === undefined) {
                return;
            }
            expect(group.subscription.address).assertEqual('https://example.test/sub?token=1');
            expect(group.subscription.updatedAt).assertEqual(0);
            // 地址 trimmed 之后仍然算订阅组：判据只剩 address 一个，不能再要求"恰好没空格"。
            expect(model.renderGroupsRecord().content.includes('"address": "https://example.test/sub?token=1"'))
                .assertTrue();
        });

        it('stamps_the_subscription_time_only_for_a_subscription_group', TestType.FUNCTION, (): void => {
            const model = seededModel();
            // 普通组：导入不写时间，也不返回一个时间戳。
            const plainRun = model.planImport('default', [entryOf('n1', 'vmess', 'h1.example', 1)],
                emptyContents(), FIXED_IMPORT_AT);
            expect(plainRun.ok).assertTrue();
            expect(plainRun.subscriptionUpdatedAt).assertEqual(0);
            expect(model.getGroup('default')?.subscription.updatedAt).assertEqual(0);

            expect(model.planSetGroupSubscription('subscription', 'https://example.test/sub').ok).assertTrue();
            const subRun = model.planImport('subscription', [entryOf('n2', 'vmess', 'h2.example', 2)],
                emptyContents(), FIXED_IMPORT_AT);
            expect(subRun.subscriptionUpdatedAt).assertEqual(FIXED_IMPORT_AT);
            expect(model.getGroup('subscription')?.subscription.updatedAt).assertEqual(FIXED_IMPORT_AT);
            // 时间戳必须真的落到要写的那份正文里，否则界面下次读又是"从未更新"。
            const groupsText = writeWith(subRun.changes, GROUPS_FILE);
            expect(groupsText !== undefined && groupsText.includes(String(FIXED_IMPORT_AT))).assertTrue();
        });

        it('renames_a_group_without_touching_members_or_subscription', TestType.FUNCTION, (): void => {
            const model = seededModel();
            const created = model.planCreateGroup('Old Name');
            model.planSetGroupSubscription(created.id, 'https://example.test/sub');
            model.planAddConnection(created.id, 'node-a', rootOf('vmess', 'a.example', 443));
            const membersBefore = memberIds(model, created.id);

            const plan = model.planRenameGroup(created.id, '  New Name  ');
            expect(plan.ok).assertTrue();
            // 组名只在 groups.json 里，但写计划必须两份索引齐带——"只带一份"就是半迁移的现场。
            expect(writePaths(plan.changes)).assertEqual(`${CONNECTIONS_INDEX_FILE},${GROUPS_FILE}`);
            expect(plan.changes.writes[1].content.includes('"name": "New Name"')).assertTrue();
            expect(plan.changes.writes[0].content.includes('"name": "node-a"')).assertTrue();
            expect(model.planRenameGroup(created.id, '   ').ok).assertFalse();
            expect(model.planRenameGroup('no-such-group', 'x').ok).assertFalse();

            const group = model.getGroup(created.id);
            expect(group?.name).assertEqual('New Name');
            expect(group?.subscription.address).assertEqual('https://example.test/sub');
            expect(group?.subscription.updatedAt).assertEqual(0);
            // 成员必须一个都没变。先取下来再比，而不是写死某个 id：
            // 这一例里生成器先给组（c1），连接是第二个 id（c2），写死就是把 fixture 的顺序也钉住了。
            expect(memberIds(model, created.id)).assertEqual(membersBefore);
            expect(membersBefore).assertEqual('c2');
        });

        it('treats_an_empty_address_as_no_subscription_and_keeps_the_time_for_the_same_one', TestType.FUNCTION, (): void => {
            const model = seededModel();
            const created = model.planCreateGroup('Air');
            model.planSetGroupSubscription(created.id, 'https://example.test/a');
            model.planImport(created.id, [entryOf('n1', 'vmess', 'h1.example', 1)], emptyContents(), FIXED_IMPORT_AT);

            // 同一个地址重复保存：时间不能被抹掉，否则"上次更新"会变成"从未更新"。
            model.planSetGroupSubscription(created.id, '  https://example.test/a  ');
            expect(model.getGroup(created.id)?.subscription.updatedAt).assertEqual(FIXED_IMPORT_AT);

            // 换地址 = 另一份订阅，时间归零。
            model.planSetGroupSubscription(created.id, 'https://example.test/b');
            expect(model.getGroup(created.id)?.subscription.updatedAt).assertEqual(0);

            // 空地址 = 取消订阅，连时间一起清掉：不留"没有地址但有上次时间"的中间态。
            expect(model.planSetGroupSubscription(created.id, '   ').ok).assertTrue();
            expect(model.getGroup(created.id)?.subscription.address).assertEqual('');
            expect(model.getGroup(created.id)?.subscription.updatedAt).assertEqual(0);
            expect(model.planSetGroupSubscription('no-such-group', 'x').ok).assertFalse();
        });

        it('stores_the_subscription_type_and_writes_a_plan_when_only_the_type_changes', TestType.FUNCTION, (): void => {
            // type 是订阅槽里持久的一个字段：存进去必须真的出现在要写的那份正文里，
            // 否则界面下次读又是 Auto，用户选的解码方式静默丢掉。
            const model = seededModel();
            const created = model.planCreateGroup('Air');
            expect(model.planSetGroupSubscription(created.id, 'https://example.test/a',
                SubscriptionType.Base64).ok).assertTrue();
            expect(model.getGroup(created.id)?.subscription.type).assertEqual(SubscriptionType.Base64);

            // 先把"上次更新时间"弄成一个事实：订阅组的导入会推进它。
            model.planImport(created.id, [entryOf('n1', 'vmess', 'h1.example', 1)],
                emptyContents(), FIXED_IMPORT_AT);
            expect(model.getGroup(created.id)?.subscription.updatedAt).assertEqual(FIXED_IMPORT_AT);

            // 只改类型：地址没变，updatedAt 必须保留；但类型真的变了，写计划必须照常产生。
            const plan = model.planSetGroupSubscription(created.id, 'https://example.test/a',
                SubscriptionType.Plain);
            expect(plan.ok).assertTrue();
            expect(writePaths(plan.changes)).assertEqual(`${CONNECTIONS_INDEX_FILE},${GROUPS_FILE}`);
            const changed = model.getGroup(created.id);
            expect(changed?.subscription.type).assertEqual(SubscriptionType.Plain);
            expect(changed?.subscription.updatedAt).assertEqual(FIXED_IMPORT_AT);
            const groupsText = writeWith(plan.changes, GROUPS_FILE);
            expect(groupsText !== undefined && groupsText.includes('"type": "plain"')).assertTrue();

            // 空地址 = 取消订阅：整个槽清掉，type 也跟着归默认 Auto。
            expect(model.planSetGroupSubscription(created.id, '   ').ok).assertTrue();
            expect(model.getGroup(created.id)?.subscription.type).assertEqual(SubscriptionType.Auto);
        });

        it('reads_the_subscription_type_from_disk_and_falls_back_to_auto', TestType.FUNCTION, (): void => {
            // 与 settings.json 那支的枚举读法同一个 philosophy：认不出的枚举退回默认，
            // 而不是让整份订阅读不出来。三种形状各给一份：认得的、认不出的、缺键的。
            const model = new ConfigModel(makeIdSequence());
            model.ingestRecords(groupsTextOf('[{"id":"default","name":"Default","connections":[],'
                + '"subscription":{"address":"https://example.test/a","updatedAt":12,"type":"base64"}},'
                + '{"id":"weird","name":"Weird","connections":[],'
                + '"subscription":{"address":"https://example.test/b","updatedAt":12,"type":"quantum"}},'
                + '{"id":"legacy","name":"Legacy","connections":[],'
                + '"subscription":{"address":"https://example.test/c","updatedAt":12}}]'), undefined, undefined);

            const known = model.getGroup(DEFAULT_GROUP_ID);
            expect(known?.subscription.type).assertEqual(SubscriptionType.Base64);
            // 认不出的串（人手改的）与缺键（老配置没这个字段）都是 Auto
            expect(model.getGroup('weird')?.subscription.type).assertEqual(SubscriptionType.Auto);
            expect(model.getGroup('legacy')?.subscription.type).assertEqual(SubscriptionType.Auto);
            // 读回来的坏 type 不许被写回磁盘原样保留：归一化之后的渲染只写枚举认得的那三个值
            const rendered = model.renderGroupsRecord().content;
            expect(rendered.includes('"type": "quantum"')).assertFalse();
            expect(rendered.includes('"type": "base64"')).assertTrue();
        });

        it('removing_a_group_deletes_only_the_connections_it_last_owns', TestType.FUNCTION, (): void => {
            const model = new ConfigModel(makeIdSequence());
            // shared 被 default 和 doomed 同时引用；only-here 只在 doomed 里。
            // 夹具是老格式（索引内联）：删组这条路径要把读回来的 legacy 索引也一起带到 connections.json。
            model.ingestRecords(legacyGroupsText(
                '[{"id":"default","name":"Default","connections":["shared"]},'
                + '{"id":"doomed","name":"Doomed","connections":["shared","only-here"],"subscription":'
                + '{"address":"https://example.test/sub","updatedAt":12}},'
                + '{"id":"subscription","name":"Subscription","connections":[]}]',
                '[{"id":"shared","name":"s","metadata":{}},'
                + '{"id":"only-here","name":"o","metadata":{}}]'), undefined, undefined);
            expect(model.allConnections.size).assertEqual(2);

            const plan = model.planRemoveGroup('doomed');
            expect(plan.ok).assertTrue();
            // 引用数是当场从 groups 里推的，不存计数器（Qv2ray 的 refCount 会漂）。
            expect(plan.removedConnections.join(',')).assertEqual('only-here');
            expect(plan.changes.deletes.join(',')).assertEqual(connectionConfigPath('only-here'));
            expect(writePaths(plan.changes)).assertEqual(`${CONNECTIONS_INDEX_FILE},${GROUPS_FILE}`);
            // 删掉的那条从要写的索引里也没了：下次启动读不到它。
            expect(plan.changes.writes[0].content.includes('"id": "only-here"')).assertFalse();
            expect(plan.changes.writes[0].content.includes('"id": "shared"')).assertTrue();
            expect(model.allConnections.size).assertEqual(1);
            expect(model.getConnection('shared') !== undefined).assertTrue();
            expect(memberIds(model, 'default')).assertEqual('shared');
            expect(model.getGroup('doomed')).assertUndefined();
        });

        it('deletes_a_duplicated_member_only_once', TestType.FUNCTION, (): void => {
            // 同一个组里重复列同一个 id 是坏数据（planRemove 那条用例见过这种形状），
            // 但不能因此多算一条删除、或者对同一个文件 unlink 两次——计数和日志都会失真。
            const model = new ConfigModel(makeIdSequence());
            // 这一份用新格式：索引在 connections.json 里，groups.json 只有 groups。
            model.ingestRecords(groupsTextOf('[{"id":"default","name":"Default","connections":[]},'
                + '{"id":"twice","name":"Twice","connections":["x","x"]}]'), undefined,
            connectionsIndexText('[{"id":"x","name":"x","metadata":{}}]'));

            const plan = model.planRemoveGroup('twice');
            expect(plan.ok).assertTrue();
            expect(plan.removedConnections.join(',')).assertEqual('x');
            expect(plan.changes.deletes.join(',')).assertEqual(connectionConfigPath('x'));
            expect(model.allConnections.size).assertEqual(0);
        });

        it('refuses_to_remove_the_seeded_or_unknown_group', TestType.FUNCTION, (): void => {
            const model = seededModel();
            expect(model.planRemoveGroup(DEFAULT_GROUP_ID).ok).assertFalse();
            expect(model.planRemoveGroup(SUBSCRIPTION_GROUP_ID).ok).assertFalse();
            expect(model.planRemoveGroup('no-such-group').ok).assertFalse();
            expect(model.allGroups.size).assertEqual(2);
            // 拒绝的时候不能留下半份改动：既不删内存也不给写计划。
            const doomed = model.planRemoveGroup('no-such-group');
            expect(doomed.changes.writes.length).assertEqual(0);
            expect(doomed.changes.deletes.length).assertEqual(0);
        });
    });
}