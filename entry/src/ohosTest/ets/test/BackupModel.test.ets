// SPDX-License-Identifier: GPL-3.0-or-later

/**
 * 备份格式、数据修复和还原决策的用例。
 *
 * BackupModel 不碰任何系统 API，所以这些用例不依赖任何设备状态——文件在这里只是
 * 为了和其它用例一起被 `aa test` 跑起来。真实读写配置目录的部分在 BackupStore.test.ets。
 */

import { describe, expect, it, TestType } from '@ohos/hypium';
import {
    BACKUP_FORMAT,
    BackupIssueCode,
    BackupRestoreAction,
    collectBackupSnapshot,
    CONSOLIDATED_BACKUP_FILE,
    CONNECTIONS_INDEX_FILE,
    connectionConfigPath,
    connectionIdOfConfigPath,
    createBackupEnvelope,
    decodeBackupEnvelope,
    emptyBackupSnapshot,
    encodeBackupEnvelope,
    GROUPS_FILE,
    hasIssueCode,
    IBackupAppVersion,
    IBackupEnvelope,
    IBackupFileEntry,
    IBackupIssue,
    IBackupRestoreInput,
    IBackupSnapshot,
    parseSnapshotParts,
    planBackupRestore,
    renderBackupConfigFiles,
    SETTINGS_FILE,
    suggestBackupFileName
} from '../../../main/ets/core/backup/BackupModel';
import { SubscriptionType } from '../../../main/ets/core/config/ConfigRecords';

/**
 * settings.json 的正文，用**新形状**：`{ wireguard: {...}, startup: {...} }` 两段。
 * 备份层把 settings.json 当不透明 object 原样搬运（IBackupSnapshot.settings 的注释就是这件事），
 * 所以这里刻意写成嵌套的：备份侧任何"按顶层字段名取值"的写法都会在往返之后露出来。
 *
 * **用例钉住的是新形状这一份**（envelope 往返 + renderBackupConfigFiles 都只跑它）。
 * 老形状（顶层直接是 wireguard 那几个字段）据理也原样进出——备份侧对它不做任何判定，
 * 而"settings.json 的形状"这件事的判定全在配置层（ConfigModel 的 SettingsRecordRoot）。
 * 但那一句是**读代码得出的结论、没有用例钉着**，别把它当成已验证的事实；要钉就得再备一份夹具。
 */
function sampleSettings(): object {
    const wireGuard: object = new Object();
    wireGuard['mtu'] = 1420;
    const startup: object = new Object();
    startup['autoConnect'] = 'none';
    startup['mode'] = 'followLast';
    const settings: object = new Object();
    settings['wireguard'] = wireGuard;
    settings['startup'] = startup;
    return settings;
}

function sampleMetadata(): object {
    const metadata: object = new Object();
    metadata['subscription'] = 'https://example.test/sub';
    return metadata;
}

function sampleConfig(): object {
    const config: object = new Object();
    config['remarks'] = 'node-a';
    return config;
}

/**
 * 一条 tag：`{ type, value }` 都是字符串。备份层把它当不透明结构（不 import 配置层类型），
 * 契约写在 IBackupConnection.tags 的注释里：字段名 `tags`、元素字段 `type` / `value`，
 * 类型定义在 core/config/ConnectionTags.ts，配置层必须与这里一致。
 */
function tagOf(type: string, value: string): object {
    const tag: object = new Object();
    tag['type'] = type;
    tag['value'] = value;
    return tag;
}

function sampleTags(): object[] {
    return [tagOf('AddressFamily', '4'), tagOf('Manual', 'vip')];
}

function sampleAppVersion(): IBackupAppVersion {
    return { code: 1000000, name: '1.0.0' };
}

function sampleSnapshot(): IBackupSnapshot {
    return {
        groups: [
            { id: 'default', name: 'Default', connections: ['c1'] },
            { id: 'subscription', name: 'Subscription', connections: [] }
        ],
        connections: [{ id: 'c1', name: 'node-a', metadata: sampleMetadata(), tags: sampleTags(),
            config: sampleConfig() }],
        settings: sampleSettings()
    };
}

function envelopeOf(snapshot: IBackupSnapshot): IBackupEnvelope {
    return createBackupEnvelope(snapshot, 1700000000000, sampleAppVersion());
}

function encodedSample(): string {
    return encodeBackupEnvelope(envelopeOf(sampleSnapshot()));
}

function groupsFileContent(groups: string, connections: string): string {
    return `{ "groups": ${groups}, "connections": ${connections} }`;
}

/**
 * 新格式的 groups.json：只剩 groups。索引拆到 connections.json 之后，配置目录里长期就是这个形状，
 * 所以"没有 legacy 段"必须处处读得通（isGroupsFileUsable 那侧的用例在 BackupStore.test.ets）。
 */
function groupsOnlyContent(groups: string): string {
    return `{ "groups": ${groups} }`;
}

/** connections.json 的内容：拆出来之后的连接索引。 */
function indexFileContent(connections: string): string {
    return `{ "connections": ${connections} }`;
}

function parseOf(text: string): object {
    return JSON.parse(text) as object;
}

function fileEntry(path: string, content: string): IBackupFileEntry {
    return { path: path, content: content };
}

function planInput(envelope: IBackupEnvelope | undefined, issues: IBackupIssue[], sourceCode: number,
    groupsUsable: boolean): IBackupRestoreInput {
    return {
        sourceVersion: { code: sourceCode, name: 'source-version' },
        currentVersion: sampleAppVersion(),
        envelope: envelope,
        issues: issues,
        groupsUsable: groupsUsable
    };
}

export default function backupModelTest() {
    describe('backupFormatTest', () => {
        it('keeps_everything_across_an_envelope_round_trip', TestType.FUNCTION, (): void => {
            const decoded = decodeBackupEnvelope(encodedSample());

            expect(decoded.issues.length).assertEqual(0);
            const envelope = decoded.envelope;
            expect(envelope !== undefined).assertTrue();
            if (envelope === undefined) {
                return;
            }
            expect(envelope.format).assertEqual(BACKUP_FORMAT);
            expect(envelope.createdAt).assertEqual(1700000000000);
            expect(envelope.appVersion.code).assertEqual(1000000);
            expect(envelope.snapshot.groups.length).assertEqual(2);
            expect(envelope.snapshot.groups[0].connections[0]).assertEqual('c1');
            expect(envelope.snapshot.connections[0].name).assertEqual('node-a');
            // 不认识的字段也要原样带回来：备份不该丢用户数据。
            const metadata = envelope.snapshot.connections[0].metadata as Record<string, string>;
            expect(metadata['subscription']).assertEqual('https://example.test/sub');
            // tags 与 metadata 一样属于索引条目：信封解码后必须还在（parseSnapshotParts 是重建对象）。
            const tags = envelope.snapshot.connections[0].tags;
            expect(tags.length).assertEqual(2);
            expect((tags[0] as Record<string, string>)['type']).assertEqual('AddressFamily');
            expect((tags[0] as Record<string, string>)['value']).assertEqual('4');
            expect((tags[1] as Record<string, string>)['type']).assertEqual('Manual');
            expect((tags[1] as Record<string, string>)['value']).assertEqual('vip');
            // settings.json 的新形状（wireguard + startup 两段）原样进出备份：备份层把它当不透明
            // object 搬运，所以嵌套结构一个字节都不该被拍平或丢掉。
            const settings = envelope.snapshot.settings as Record<string, Object>;
            const wireGuard = settings['wireguard'] as Record<string, number>;
            expect(wireGuard['mtu']).assertEqual(1420);
            const startup = settings['startup'] as Record<string, string>;
            expect(startup['autoConnect']).assertEqual('none');
            expect(startup['mode']).assertEqual('followLast');
            // 连接配置内联在 connections[] 里，解码后必须还在，
            // 否则还原时 renderBackupConfigFiles 会一份连接配置都不写。
            const config = envelope.snapshot.connections[0].config;
            expect(config !== undefined).assertTrue();
            if (config !== undefined) {
                expect((config as Record<string, string>)['remarks']).assertEqual('node-a');
            }
        });

        it('writes_the_connection_files_back_from_a_decoded_backup', TestType.FUNCTION, (): void => {
            const decoded = decodeBackupEnvelope(encodedSample());
            if (decoded.envelope === undefined) {
                return;
            }
            const files = renderBackupConfigFiles(decoded.envelope.snapshot);

            let rendered = '';
            for (const file of files) {
                if (file.path === connectionConfigPath('c1')) {
                    rendered = file.content;
                }
            }
            expect(rendered.length > 0).assertTrue();
            expect((JSON.parse(rendered) as Record<string, string>)['remarks']).assertEqual('node-a');
        });

        it('rejects_empty_and_broken_json', TestType.FUNCTION, (): void => {
            for (const text of ['', '   ', 'null', '{oops']) {
                const decoded = decodeBackupEnvelope(text);
                expect(decoded.envelope === undefined).assertTrue();
                expect(decoded.issues.length).assertEqual(1);
                expect(decoded.issues[0].code).assertEqual(BackupIssueCode.NotJson);
                expect(decoded.issues[0].fatal).assertTrue();
            }
        });

        it('rejects_a_json_file_that_is_not_a_backup', TestType.FUNCTION, (): void => {
            const decoded = decodeBackupEnvelope('{ "groups": [] }');
            expect(decoded.envelope === undefined).assertTrue();
            expect(decoded.issues[0].code).assertEqual(BackupIssueCode.NotABackup);
        });

        it('rejects_a_backup_without_a_version', TestType.FUNCTION, (): void => {
            const decoded = decodeBackupEnvelope(`{ "format": "${BACKUP_FORMAT}" }`);
            expect(decoded.envelope === undefined).assertTrue();
            expect(decoded.issues[0].code).assertEqual(BackupIssueCode.NotABackup);
        });

        it('rejects_formats_this_build_cannot_read', TestType.FUNCTION, (): void => {
            const tooNew = decodeBackupEnvelope(
                `{ "format": "${BACKUP_FORMAT}", "version": 99, "snapshot": {} }`);
            expect(tooNew.envelope === undefined).assertTrue();
            expect(tooNew.issues[0].code).assertEqual(BackupIssueCode.FormatTooNew);

            const tooOld = decodeBackupEnvelope(
                `{ "format": "${BACKUP_FORMAT}", "version": 0, "snapshot": {} }`);
            expect(tooOld.envelope === undefined).assertTrue();
            expect(tooOld.issues[0].code).assertEqual(BackupIssueCode.FormatTooOld);
        });

        it('rejects_a_backup_without_a_payload', TestType.FUNCTION, (): void => {
            const decoded = decodeBackupEnvelope(`{ "format": "${BACKUP_FORMAT}", "version": 1 }`);
            expect(decoded.envelope === undefined).assertTrue();
            expect(decoded.issues[0].code).assertEqual(BackupIssueCode.NoGroupsFile);
        });

        it('tolerates_a_payload_whose_parts_are_not_lists', TestType.FUNCTION, (): void => {
            // groups / connections 缺失或类型不对：只算提醒，不能抛异常。
            const missing = decodeBackupEnvelope(
                `{ "format": "${BACKUP_FORMAT}", "version": 1, "snapshot": { "nope": 1 } }`);
            expect(missing.envelope !== undefined).assertTrue();
            expect(missing.issues.length).assertEqual(0);
            if (missing.envelope !== undefined) {
                expect(missing.envelope.snapshot.groups.length).assertEqual(0);
            }

            const arrayPayload = decodeBackupEnvelope(
                `{ "format": "${BACKUP_FORMAT}", "version": 1, "snapshot": [1, 2, 3] }`);
            expect(arrayPayload.envelope !== undefined).assertTrue();
            if (arrayPayload.envelope !== undefined) {
                expect(arrayPayload.envelope.snapshot.connections.length).assertEqual(0);
            }
        });
    });

    describe('snapshotRepairTest', () => {
        it('drops_group_references_to_unknown_connections', TestType.FUNCTION, (): void => {
            const raw = JSON.parse(groupsFileContent(
                '[{ "id": "default", "name": "Default", "connections": ["ghost", "ghost"] }]', '[]')) as object;
            const issues: IBackupIssue[] = [];
            const snapshot = parseSnapshotParts(raw, undefined, issues);

            expect(snapshot.groups.length).assertEqual(1);
            expect(snapshot.groups[0].connections.length).assertEqual(0);
            expect(hasIssueCode(issues, BackupIssueCode.UnknownConnection)).assertTrue();
            expect(issues[0].fatal).assertFalse();
        });

        it('keeps_only_the_first_of_a_duplicated_entry', TestType.FUNCTION, (): void => {
            const raw = JSON.parse(groupsFileContent(
                '[{ "id": "a", "name": "first", "connections": [] },' +
                '  { "id": "a", "name": "second", "connections": [] },' +
                '  { "name": "no id", "connections": [] }]',
                '[{ "id": "c1", "name": "one" }, { "id": "c1", "name": "two" }]')) as object;
            const issues: IBackupIssue[] = [];
            const snapshot = parseSnapshotParts(raw, undefined, issues);

            expect(snapshot.groups.length).assertEqual(1);
            expect(snapshot.groups[0].name).assertEqual('first');
            expect(snapshot.connections.length).assertEqual(1);
            expect(snapshot.connections[0].name).assertEqual('one');
            expect(hasIssueCode(issues, BackupIssueCode.DuplicatedGroup)).assertTrue();
            expect(hasIssueCode(issues, BackupIssueCode.DuplicatedConnection)).assertTrue();
            expect(hasIssueCode(issues, BackupIssueCode.InvalidGroup)).assertTrue();
            for (const issue of issues) {
                expect(issue.fatal).assertFalse();
            }
        });

        it('tolerates_missing_lists_and_bad_field_types', TestType.FUNCTION, (): void => {
            const issues: IBackupIssue[] = [];
            const snapshot = parseSnapshotParts(JSON.parse('{ "groups": 1, "connections": "x" }') as object,
                undefined, issues);

            expect(snapshot.groups.length).assertEqual(0);
            expect(snapshot.connections.length).assertEqual(0);
            expect(issues.length).assertEqual(0);
            // settings.json 这一句钉的是"**没有就不编一个**"：groups.json 里没有 settings 那一段时
            // 快照的 settings 必须是空的，还原才不至于凭空写出一份默认配置盖掉用户的真值。
            // 它证明的**不是**"备份层与形状无关"——那件事由 envelope 往返那条用例钉
            // （sampleSettings 的新形状原样进出）。这里只数键的个数，所以任何"顺手填几个默认值"
            // 的改动都会让它红；写成 `settings['wireguard'] === undefined` 就永远为真
            // （那条路径上 snapshot.settings 是 new Object()，取任何键都是 undefined）。
            const settings = snapshot.settings as Record<string, Object>;
            expect(Object.keys(settings).length).assertEqual(0);
        });

        it('drops_bad_members_inside_a_group', TestType.FUNCTION, (): void => {
            const raw = JSON.parse(groupsFileContent(
                '[{ "id": "a", "name": "A", "connections": ["c1", "", 7, "c1"] }]',
                '[{ "id": "c1", "name": "node-a" }]')) as object;
            const snapshot = parseSnapshotParts(raw, undefined, []);

            expect(snapshot.groups[0].connections.length).assertEqual(1);
            expect(snapshot.groups[0].connections[0]).assertEqual('c1');
        });

        it('starts_from_an_empty_snapshot', TestType.FUNCTION, (): void => {
            const snapshot = emptyBackupSnapshot();
            expect(snapshot.groups.length).assertEqual(0);
            expect(snapshot.connections.length).assertEqual(0);
        });
    });

    /**
     * 连接索引的两个来源。这条规则与 ConfigModel.ingestRecords 是同一条（connections.json 为准，
     * groups.json 里那段 legacy 只补缺失的 id）：两边写得不一样，就是备份里读不到用户已有的索引，
     * 或反过来——还原后 groups.json 引用着一份索引里没有的连接。
     */
    describe('connectionIndexSourceTest', () => {
        it('reads_an_old_format_index_inlined_in_the_groups_file', TestType.FUNCTION, (): void => {
            // 老配置 / 老备份摊出来的文件：没有 connections.json，索引就在 groups.json 里。
            const groups = parseOf(groupsFileContent(
                '[{ "id": "default", "name": "Default", "connections": ["c1", "c2"] }]',
                '[{ "id": "c1", "name": "node-1", "metadata": { "protocol": "vmess" } },'
                + ' { "id": "c2", "name": "node-2" }]'));
            const issues: IBackupIssue[] = [];
            const snapshot = parseSnapshotParts(groups, undefined, issues);

            expect(issues.length).assertEqual(0);
            expect(snapshot.groups[0].connections.length).assertEqual(2);
            expect(snapshot.connections.length).assertEqual(2);
            expect(snapshot.connections[0].name).assertEqual('node-1');
            const metadata = snapshot.connections[0].metadata as Record<string, string>;
            expect(metadata['protocol']).assertEqual('vmess');
        });

        it('reads_a_new_format_index_from_the_second_argument', TestType.FUNCTION, (): void => {
            // 新格式的 groups.json 里没有顶层 connections 段：这不影响它可用（P1-0 那个坑在备份侧的版本）。
            const groups = parseOf(groupsOnlyContent(
                '[{ "id": "default", "name": "Default", "connections": ["c1"] }]'));
            const index = parseOf(indexFileContent('[{ "id": "c1", "name": "node-1", "metadata": {} }]'));
            const issues: IBackupIssue[] = [];
            const snapshot = parseSnapshotParts(groups, index, issues);

            expect(issues.length).assertEqual(0);
            expect(snapshot.groups.length).assertEqual(1);
            // 索引读到了，组里的引用才不会被当成"未知连接"裁掉。
            expect(snapshot.groups[0].connections[0]).assertEqual('c1');
            expect(snapshot.connections.length).assertEqual(1);
            expect(snapshot.connections[0].name).assertEqual('node-1');
        });

        it('prefers_the_index_file_and_only_fills_missing_ids_from_the_legacy_section', TestType.FUNCTION, (): void => {
            // 两份都有（半迁移 / 人手改过）：同一条 id 以 connections.json 为准，legacy 只补它没有的。
            const groups = parseOf(groupsFileContent(
                '[{ "id": "default", "name": "Default", "connections": ["c1", "c2"] }]',
                '[{ "id": "c1", "name": "stale-in-groups" }, { "id": "c2", "name": "legacy-only" }]'));
            const index = parseOf(indexFileContent('[{ "id": "c1", "name": "from-connections-json" }]'));
            const issues: IBackupIssue[] = [];
            const snapshot = parseSnapshotParts(groups, index, issues);

            expect(snapshot.connections.length).assertEqual(2);
            expect(snapshot.connections[0].id).assertEqual('c1');
            expect(snapshot.connections[0].name).assertEqual('from-connections-json');
            // 顺序是"索引文件的顺序 + 只存在于 legacy 的那几条"：与读盘那条一致，往返不会把索引打乱。
            expect(snapshot.connections[1].id).assertEqual('c2');
            expect(snapshot.connections[1].name).assertEqual('legacy-only');
            // 同一个 id 出现在两份文件里是半迁移状态的正常形状，不报 duplicated_connection，也不裁引用。
            expect(hasIssueCode(issues, BackupIssueCode.DuplicatedConnection)).assertFalse();
            expect(snapshot.groups[0].connections.length).assertEqual(2);
        });

        it('falls_back_to_the_legacy_section_when_the_index_has_no_list', TestType.FUNCTION, (): void => {
            // 第二份读不出（字段缺失、不是数组）只影响它自己，groups.json 那一半照常可用。
            const groups = parseOf(groupsFileContent(
                '[{ "id": "default", "name": "Default", "connections": ["c1"] }]',
                '[{ "id": "c1", "name": "node-1" }]'));
            const issues: IBackupIssue[] = [];
            const snapshot = parseSnapshotParts(groups, parseOf('{ "connections": "not a list" }'), issues);

            expect(snapshot.groups.length).assertEqual(1);
            expect(snapshot.connections.length).assertEqual(1);
            expect(snapshot.connections[0].name).assertEqual('node-1');
            expect(issues.length).assertEqual(0);
        });

        it('gives_an_empty_index_when_neither_source_has_one', TestType.FUNCTION, (): void => {
            // 首次启动：两份都是空的。空索引不是错误，groups 仍要可用。
            const groups = parseOf(groupsOnlyContent('[{ "id": "default", "name": "Default", "connections": [] }]'));
            const issues: IBackupIssue[] = [];
            const snapshot = parseSnapshotParts(groups, parseOf('{}'), issues);

            expect(snapshot.groups.length).assertEqual(1);
            expect(snapshot.connections.length).assertEqual(0);
            expect(issues.length).assertEqual(0);
        });
    });

    describe('configFileMappingTest', () => {
        it('writes_the_index_to_connections_json_and_groups_json_groups_only', TestType.FUNCTION, (): void => {
            const files = renderBackupConfigFiles(sampleSnapshot());

            // 写序与被引用关系一致（docs §3 第 4 条）：正文 → connections.json → groups.json；
            // settings.json 谁也不引用，排最前。中途被杀掉只会留下没人引用的正文，不会留下指向空文件的索引。
            expect(files.length).assertEqual(4);
            expect(files[0].path).assertEqual(SETTINGS_FILE);
            // settings.json 也是原样搬运：新形状的两段照抄进去（配置层写出来的就是这个形状）。
            expect(files[0].content.includes('"wireguard"')).assertTrue();
            expect(files[0].content.includes('"startup"')).assertTrue();
            expect(files[1].path).assertEqual('connections/c1.json');
            expect(files[1].path).assertEqual(connectionConfigPath('c1'));
            expect(files[2].path).assertEqual(CONNECTIONS_INDEX_FILE);
            expect(files[3].path).assertEqual(GROUPS_FILE);

            // groups.json 里不再写顶层 connections 段：那是旧格式的索引，写回去就是两份会漂的数据。
            const groupsRoot = JSON.parse(files[3].content) as Record<string, Object | undefined>;
            expect(Array.isArray(groupsRoot['groups'])).assertTrue();
            expect(groupsRoot['connections'] === undefined).assertTrue();

            // 索引在 connections.json 里，形状就是 { connections: [...] }（ConfigModel 读的是同一份）。
            const indexRoot = JSON.parse(files[2].content) as Record<string, Object>;
            const entries = indexRoot['connections'] as object[];
            expect(entries.length).assertEqual(1);
            expect((entries[0] as Record<string, string>)['id']).assertEqual('c1');
            expect((entries[0] as Record<string, string>)['name']).assertEqual('node-a');
        });

        it('does_not_write_a_config_file_for_a_connection_without_one', TestType.FUNCTION, (): void => {
            const snapshot = emptyBackupSnapshot();
            snapshot.groups.push({ id: 'default', name: 'Default', connections: ['c1'] });
            snapshot.connections.push({ id: 'c1', name: 'node-a', metadata: new Object(), tags: [] });

            // 没有正文文件也照样写索引：索引是"这条连接存在"的唯一依据，缺了它那条连接就没了。
            expect(renderBackupConfigFiles(snapshot).length).assertEqual(3);
        });

        it('reads_back_what_it_rendered', TestType.FUNCTION, (): void => {
            const collected = collectBackupSnapshot(renderBackupConfigFiles(sampleSnapshot()));

            expect(collected.issues.length).assertEqual(0);
            expect(collected.snapshot.groups.length).assertEqual(2);
            expect(collected.snapshot.connections.length).assertEqual(1);
            const config = collected.snapshot.connections[0].config;
            expect(config !== undefined).assertTrue();
            if (config !== undefined) {
                expect((config as Record<string, string>)['remarks']).assertEqual('node-a');
            }
            const metadata = collected.snapshot.connections[0].metadata as Record<string, string>;
            expect(metadata['subscription']).assertEqual('https://example.test/sub');
        });

        it('keeps_a_group_subscription_through_snapshot_and_render', TestType.FUNCTION, (): void => {
            // 订阅信息只内联在 groups.json 的组记录里，没有独立文件。而 parseSnapshotParts 是
            // 重建对象、不是搬运：这里不显式把 subscription 读出来，还原一次备份就把用户的订阅地址丢了。
            const snapshot = parseSnapshotParts(JSON.parse(groupsFileContent(
                '[{"id":"sub","name":"Sub","connections":[],"subscription":'
                + '{"address":"https://example.test/sub","updatedAt":1700000000000}}]', '[]')) as object,
                undefined, []);

            const subscription = snapshot.groups[0].subscription;
            expect(subscription !== undefined).assertTrue();
            expect(subscription?.address).assertEqual('https://example.test/sub');
            expect(subscription?.updatedAt).assertEqual(1700000000000);

            // 再摊回配置文件，字段还在：备份的两侧走的是同一条路。
            const files = renderBackupConfigFiles(snapshot);
            const groupsFile = files.find((file): boolean => file.path === GROUPS_FILE);
            expect(groupsFile?.content.includes('"address": "https://example.test/sub"')).assertTrue();
        });

        it('keeps_a_non_default_subscription_type_through_snapshot_and_render', TestType.FUNCTION, (): void => {
            // type 随共享的 readGroupSubscription 一起搬运——这条钉的是"备份侧不需要为它单开一条路"：
            // 快照解析、信封编解码、再摊回配置文件，三个环节都必须原样带着它。
            // 加字段不升 BACKUP_FORMAT_VERSION（README §3.1），所以这条往返必须不依赖任何版本判定。
            const snapshot = parseSnapshotParts(JSON.parse(groupsFileContent(
                '[{"id":"sub","name":"Sub","connections":[],"subscription":'
                + '{"address":"https://example.test/sub","updatedAt":1700000000000,"type":"plain"}}]', '[]')) as object,
                undefined, []);
            const subscription = snapshot.groups[0].subscription;
            expect(subscription !== undefined).assertTrue();
            expect(subscription?.type).assertEqual(SubscriptionType.Plain);

            // 信封编解码也要原样带着：备份文件是从信封解出来的，不是从 parseSnapshotParts 的返回值。
            const decoded = decodeBackupEnvelope(encodeBackupEnvelope(envelopeOf(snapshot)));
            expect(decoded.issues.length).assertEqual(0);
            expect(decoded.envelope?.snapshot.groups[0].subscription?.type)
                .assertEqual(SubscriptionType.Plain);

            // 再摊回配置文件，字段还在：备份的两侧走的是同一条路。
            const files = renderBackupConfigFiles(snapshot);
            const groupsFile = files.find((file): boolean => file.path === GROUPS_FILE);
            expect(groupsFile?.content.includes('"type": "plain"')).assertTrue();
        });

        it('drops_a_half_written_group_subscription', TestType.FUNCTION, (): void => {
            // 只有 updatedAt、没有 address 的订阅槽当没有——与 ConfigModel 读盘同一套规则
            // （两边共用 ConfigRecords.readGroupSubscription，所以不可能一处认一处不认）。
            const snapshot = parseSnapshotParts(JSON.parse(groupsFileContent(
                '[{"id":"g","name":"G","connections":[],"subscription":{"updatedAt":12}}]', '[]')) as object,
                undefined, []);
            expect(snapshot.groups[0].subscription).assertUndefined();
        });

        it('reports_a_missing_groups_file_as_fatal', TestType.FUNCTION, (): void => {
            const collected = collectBackupSnapshot([]);

            expect(hasIssueCode(collected.issues, BackupIssueCode.NoGroupsFile)).assertTrue();
            expect(collected.issues[0].fatal).assertTrue();
            expect(collected.snapshot.groups.length).assertEqual(0);
        });

        it('survives_unparsable_groups_or_settings', TestType.FUNCTION, (): void => {
            const brokenGroups = collectBackupSnapshot([
                { path: GROUPS_FILE, content: 'not json at all' },
                { path: SETTINGS_FILE, content: 'also not json' }
            ]);
            expect(hasIssueCode(brokenGroups.issues, BackupIssueCode.NoGroupsFile)).assertTrue();
            expect(brokenGroups.snapshot.groups.length).assertEqual(0);

            const goodGroups = collectBackupSnapshot([
                {
                    path: GROUPS_FILE,
                    content: groupsFileContent('[{ "id": "a", "name": "A", "connections": [] }]', '[]')
                },
                { path: SETTINGS_FILE, content: '{ broken' }
            ]);
            expect(hasIssueCode(goodGroups.issues, BackupIssueCode.NotJson)).assertTrue();
            expect(goodGroups.snapshot.groups.length).assertEqual(1);
            for (const issue of goodGroups.issues) {
                expect(issue.fatal).assertFalse();
            }
        });

        it('flags_missing_and_orphan_connection_config_files', TestType.FUNCTION, (): void => {
            const collected = collectBackupSnapshot([
                {
                    path: GROUPS_FILE,
                    content: groupsFileContent('[{ "id": "a", "name": "A", "connections": ["c1"] }]',
                        '[{ "id": "c1", "name": "node-a" }]')
                },
                { path: 'connections/zombie.json', content: '{}' }
            ]);

            expect(hasIssueCode(collected.issues, BackupIssueCode.MissingConnectionConfig)).assertTrue();
            expect(hasIssueCode(collected.issues, BackupIssueCode.OrphanConnectionConfig)).assertTrue();
            expect(collected.snapshot.connections[0].config === undefined).assertTrue();
            for (const issue of collected.issues) {
                expect(issue.fatal).assertFalse();
            }
        });

        it('reports_an_unparsable_connection_config', TestType.FUNCTION, (): void => {
            const collected = collectBackupSnapshot([
                {
                    path: GROUPS_FILE,
                    content: groupsFileContent('[{ "id": "a", "name": "A", "connections": ["c1"] }]',
                        '[{ "id": "c1", "name": "node-a" }]')
                },
                { path: connectionConfigPath('c1'), content: 'garbage' }
            ]);

            expect(hasIssueCode(collected.issues, BackupIssueCode.MissingConnectionConfig)).assertTrue();
            expect(collected.snapshot.connections[0].config === undefined).assertTrue();
        });

        it('ignores_an_inline_config_left_in_the_groups_file', TestType.FUNCTION, (): void => {
            // 上一次还原会在 groups.json 里内联一份 config；独立文件不在就不能拿它当真。
            const collected = collectBackupSnapshot([
                {
                    path: GROUPS_FILE,
                    content: '{ "groups": [{ "id": "a", "name": "A", "connections": ["c1"] }],' +
                        ' "connections": [{ "id": "c1", "name": "node-a", "metadata": {},' +
                        '   "config": { "remarks": "left over from a restore" } }] }'
                }
            ]);

            expect(hasIssueCode(collected.issues, BackupIssueCode.MissingConnectionConfig)).assertTrue();
            expect(collected.snapshot.connections[0].config === undefined).assertTrue();
        });

        it('collects_a_new_format_config_dir_from_both_index_files', TestType.FUNCTION, (): void => {
            // 现在磁盘上的真实形状：groups.json 只有 groups，索引在 connections.json。
            // 这条同时钉住"collectBackupSnapshot 会把索引交上去"——漏了它，导出就是零条连接。
            const collected = collectBackupSnapshot([
                fileEntry(GROUPS_FILE, groupsOnlyContent(
                    '[{ "id": "default", "name": "Default", "connections": ["c1"] }]')),
                fileEntry(CONNECTIONS_INDEX_FILE, indexFileContent(
                    '[{ "id": "c1", "name": "node-a", "metadata": { "protocol": "vmess" } }]')),
                fileEntry(connectionConfigPath('c1'), '{ "remarks": "node-a" }')
            ]);

            expect(collected.issues.length).assertEqual(0);
            expect(collected.snapshot.groups[0].connections[0]).assertEqual('c1');
            expect(collected.snapshot.connections.length).assertEqual(1);
            expect(collected.snapshot.connections[0].name).assertEqual('node-a');
            const config = collected.snapshot.connections[0].config;
            expect(config !== undefined).assertTrue();
            if (config !== undefined) {
                expect((config as Record<string, string>)['remarks']).assertEqual('node-a');
            }
        });

        it('a_broken_index_file_does_not_take_the_groups_file_down_with_it', TestType.FUNCTION, (): void => {
            // connections.json 被改坏：只提醒一句，回落去读 legacy 那一段；groups.json 照常可用，
            // 而且没有 fatal——导出不会被它拒掉（P1-5 迁移矩阵的最后一行）。
            const collected = collectBackupSnapshot([
                fileEntry(GROUPS_FILE, groupsFileContent(
                    '[{ "id": "default", "name": "Default", "connections": ["c1"] }]',
                    '[{ "id": "c1", "name": "node-a" }]')),
                fileEntry(CONNECTIONS_INDEX_FILE, '{ oops'),
                fileEntry(connectionConfigPath('c1'), '{ "remarks": "node-a" }')
            ]);

            expect(hasIssueCode(collected.issues, BackupIssueCode.NotJson)).assertTrue();
            for (const issue of collected.issues) {
                expect(issue.fatal).assertFalse();
            }
            expect(collected.snapshot.groups.length).assertEqual(1);
            expect(collected.snapshot.connections.length).assertEqual(1);
            expect(collected.snapshot.connections[0].name).assertEqual('node-a');
            expect(collected.snapshot.connections[0].config !== undefined).assertTrue();
        });

        it('a_missing_index_file_is_not_an_issue_at_all', TestType.FUNCTION, (): void => {
            // 老配置本来就没有 connections.json：读不到它是正常路径，不许新增问题码。
            const collected = collectBackupSnapshot([
                fileEntry(GROUPS_FILE, groupsFileContent(
                    '[{ "id": "default", "name": "Default", "connections": ["c1"] }]',
                    '[{ "id": "c1", "name": "node-a" }]')),
                fileEntry(connectionConfigPath('c1'), '{ "remarks": "node-a" }')
            ]);

            expect(collected.issues.length).assertEqual(0);
            expect(collected.snapshot.connections.length).assertEqual(1);
        });

        it('ignores_an_inline_config_left_in_the_index_file', TestType.FUNCTION, (): void => {
            // 上一次还原会在 connections.json 的条目里内联一份 config；正文文件不在就不能拿它当真。
            const collected = collectBackupSnapshot([
                fileEntry(GROUPS_FILE, groupsOnlyContent(
                    '[{ "id": "a", "name": "A", "connections": ["c1"] }]')),
                fileEntry(CONNECTIONS_INDEX_FILE, indexFileContent(
                    '[{ "id": "c1", "name": "node-a", "metadata": {},'
                    + ' "config": { "remarks": "left over from a restore" } }]'))
            ]);

            expect(hasIssueCode(collected.issues, BackupIssueCode.MissingConnectionConfig)).assertTrue();
            expect(collected.snapshot.connections[0].config === undefined).assertTrue();
        });

        it('maps_only_real_connection_config_paths', TestType.FUNCTION, (): void => {
            expect(connectionIdOfConfigPath(GROUPS_FILE) === undefined).assertTrue();
            expect(connectionIdOfConfigPath(CONSOLIDATED_BACKUP_FILE) === undefined).assertTrue();
            expect(connectionIdOfConfigPath('connections/x.txt') === undefined).assertTrue();
            expect(connectionIdOfConfigPath('connections/') === undefined).assertTrue();
            expect(connectionIdOfConfigPath('connections/deep/nested.json') === undefined).assertTrue();
            expect(connectionIdOfConfigPath('connections/c1.json')).assertEqual('c1');
            // 顶层那份连接索引与正文目录只差一个字符：前缀判定带斜杠，所以它不会被当成某条连接的正文。
            // 两处名字改任一处都要记得另一个的判定还成立（BackupModel 里那两个常量是挨着定义的）。
            expect(connectionIdOfConfigPath(CONNECTIONS_INDEX_FILE) === undefined).assertTrue();
        });
    });

    /**
     * 连接索引条目上的 tags 在备份链上的搬运（docs/plan-connection-index-and-tags.md §7 P2-3）。
     * 备份层不 import 配置层的 IConnectionTag，也不做归一化（去重/排序/空值丢弃归 normalizeTags）；
     * 这里钉的是"两个方向都不丢、坏数据不抛"：配置目录或信封 → 快照 → 摊回配置文件。
     */
    describe('connectionTagsCarryTest', () => {
        it('carries_tags_when_rebuilding_index_entries', TestType.FUNCTION, (): void => {
            // 新格式：tags 在 connections.json 的条目里。不显式读出来，还原后用户的 tag 就静默没了
            // （AGENTS.md §0.3 / docs §3 不变量 5——与组的 subscription 槽是同一条坑）。
            const groups = parseOf(groupsOnlyContent(
                '[{ "id": "default", "name": "Default", "connections": ["c1"] }]'));
            const index = parseOf(indexFileContent(
                '[{ "id": "c1", "name": "node-a", "metadata": {},'
                + ' "tags": [{ "type": "AddressFamily", "value": "4" }, { "type": "Manual", "value": "vip" }] }]'));
            const issues: IBackupIssue[] = [];
            const snapshot = parseSnapshotParts(groups, index, issues);

            expect(issues.length).assertEqual(0);
            const tags = snapshot.connections[0].tags;
            expect(tags.length).assertEqual(2);
            expect((tags[0] as Record<string, string>)['type']).assertEqual('AddressFamily');
            expect((tags[0] as Record<string, string>)['value']).assertEqual('4');
            expect((tags[1] as Record<string, string>)['type']).assertEqual('Manual');
            expect((tags[1] as Record<string, string>)['value']).assertEqual('vip');

            // 老格式（索引内联在 groups.json 里）同样带着 tags 时也要读出来——两条来源走的是同一个循环。
            const legacy = parseOf(groupsFileContent(
                '[{ "id": "default", "name": "Default", "connections": ["c1"] }]',
                '[{ "id": "c1", "name": "node-a", "metadata": {},'
                + ' "tags": [{ "type": "Protocol", "value": "vmess" }] }]'));
            const fromLegacy = parseSnapshotParts(legacy, undefined, []);
            expect(fromLegacy.connections[0].tags.length).assertEqual(1);
            expect((fromLegacy.connections[0].tags[0] as Record<string, string>)['type']).assertEqual('Protocol');
        });

        it('writes_tags_back_into_the_index_file_verbatim', TestType.FUNCTION, (): void => {
            const files = renderBackupConfigFiles(sampleSnapshot());
            let indexContent = '';
            for (const file of files) {
                if (file.path === CONNECTIONS_INDEX_FILE) {
                    indexContent = file.content;
                }
            }
            const entries = (JSON.parse(indexContent) as Record<string, Object>)['connections'] as object[];
            const tags = entries[0]['tags'] as object[];
            // 一字不少：同样的项、同样的顺序、同样的字段值——备份不把自己的"理解"写回磁盘。
            expect(JSON.stringify(tags)).assertEqual(JSON.stringify(sampleTags()));
        });

        it('keeps_tags_through_collect_and_render', TestType.FUNCTION, (): void => {
            // 端到端：配置目录摊出来的文件 → collectBackupSnapshot → renderBackupConfigFiles → 再落盘。
            // 两个方向都得带上 tags，缺一半就是"还原后标记没了"。
            const sourceTags = '[{ "type": "AddressFamily", "value": "6" }, { "type": "Protocol", "value": "vless" }]';
            const collected = collectBackupSnapshot([
                fileEntry(GROUPS_FILE, groupsOnlyContent(
                    '[{ "id": "default", "name": "Default", "connections": ["c1"] }]')),
                fileEntry(CONNECTIONS_INDEX_FILE, indexFileContent(
                    '[{ "id": "c1", "name": "node-a", "metadata": {}, "tags": ' + sourceTags + ' }]')),
                fileEntry(connectionConfigPath('c1'), '{ "remarks": "node-a" }')
            ]);
            expect(collected.issues.length).assertEqual(0);
            expect(JSON.stringify(collected.snapshot.connections[0].tags))
                .assertEqual(JSON.stringify(JSON.parse(sourceTags)));

            const indexFile = renderBackupConfigFiles(collected.snapshot)
                .find((file): boolean => file.path === CONNECTIONS_INDEX_FILE);
            expect(indexFile !== undefined).assertTrue();
            if (indexFile === undefined) {
                return;
            }
            const entries = (JSON.parse(indexFile.content) as Record<string, Object>)['connections'] as object[];
            expect(JSON.stringify(entries[0]['tags'])).assertEqual(JSON.stringify(JSON.parse(sourceTags)));
        });

        it('tolerates_bad_or_missing_tags_without_throwing', TestType.FUNCTION, (): void => {
            // tags 坏只坏它自己：条目照常保留、不新增 issue；非法项逐条丢弃（docs §3 不变量 5 的边界，
            // 归一化与报错都不归备份层管）。
            const groups = parseOf(groupsOnlyContent(
                '[{ "id": "default", "name": "Default", "connections": ["c1", "c2", "c3", "c4"] }]'));
            const index = parseOf(indexFileContent(
                '[{ "id": "c1", "name": "node-1", "metadata": {}, "tags": "not a list" },'
                + ' { "id": "c2", "name": "node-2", "metadata": {},'
                + '   "tags": [7, { "type": 7, "value": "4" }, { "type": "Manual", "value": null },'
                + '   { "type": "Protocol", "value": "vmess" }] },'
                + ' { "id": "c3", "name": "node-3", "metadata": {} },'
                + ' { "id": "c4", "name": "node-4", "metadata": {}, "tags": [null] }]'));
            const issues: IBackupIssue[] = [];
            const snapshot = parseSnapshotParts(groups, index, issues);

            expect(issues.length).assertEqual(0);
            expect(snapshot.connections.length).assertEqual(4);
            // 不是数组 → 空数组。
            expect(snapshot.connections[0].tags.length).assertEqual(0);
            // 非对象的项、type 不是字符串、value 是 null 的项丢掉；合法的项原样保留。
            expect(snapshot.connections[1].tags.length).assertEqual(1);
            const kept = snapshot.connections[1].tags[0] as Record<string, string>;
            expect(kept['type']).assertEqual('Protocol');
            expect(kept['value']).assertEqual('vmess');
            // 没有 tags 字段（老备份、老配置就是这个形状）→ 空数组，不是错误。
            expect(snapshot.connections[2].tags.length).assertEqual(0);
            // 项是 null → 丢弃，不抛。
            expect(snapshot.connections[3].tags.length).assertEqual(0);
        });
    });

    describe('systemRestorePlanTest', () => {
        it('repairs_from_a_usable_snapshot', TestType.FUNCTION, (): void => {
            const decoded = decodeBackupEnvelope(encodedSample());
            if (decoded.envelope === undefined) {
                return;
            }
            const plan = planBackupRestore(planInput(decoded.envelope, decoded.issues, 1000000, true));
            expect(plan.action).assertEqual(BackupRestoreAction.Repair);
        });

        it('leaves_data_from_a_newer_app_alone', TestType.FUNCTION, (): void => {
            const decoded = decodeBackupEnvelope(encodedSample());
            if (decoded.envelope === undefined) {
                return;
            }
            // 数据来自更新的版本：别拿旧版本的序列化器去重写它。
            const plan = planBackupRestore(planInput(decoded.envelope, decoded.issues, 9999999, true));
            expect(plan.action).assertEqual(BackupRestoreAction.Keep);
        });

        it('keeps_restored_files_when_the_snapshot_is_unusable', TestType.FUNCTION, (): void => {
            const decoded = decodeBackupEnvelope(`{ "format": "${BACKUP_FORMAT}", "version": 99 }`);
            const plan = planBackupRestore(planInput(decoded.envelope, decoded.issues, 1000000, true));
            expect(plan.action).assertEqual(BackupRestoreAction.Keep);
        });

        it('resets_only_when_nothing_restored_is_usable', TestType.FUNCTION, (): void => {
            const withoutSnapshot = planBackupRestore(planInput(undefined, [], 1000000, false));
            expect(withoutSnapshot.action).assertEqual(BackupRestoreAction.Reset);

            const broken = decodeBackupEnvelope('{ "not": "a backup" }');
            const withBrokenSnapshot = planBackupRestore(planInput(broken.envelope, broken.issues, 1000000, false));
            expect(withBrokenSnapshot.action).assertEqual(BackupRestoreAction.Reset);
            expect(withBrokenSnapshot.reason).assertEqual(broken.issues[0].detail);
        });
    });

    describe('backupFileNameTest', () => {
        it('suggests_a_name_that_sorts_by_export_time', TestType.FUNCTION, (): void => {
            // hv2ray-backup-YYYYMMDD-HHMM.json
            const name = suggestBackupFileName(1700000000000);
            expect(name.startsWith('hv2ray-backup-')).assertTrue();
            expect(name.endsWith('.json')).assertTrue();
            expect(name.length).assertEqual(32);
            expect(name.charAt(22)).assertEqual('-');
        });
    });
}
