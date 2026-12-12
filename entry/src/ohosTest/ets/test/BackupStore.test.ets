// SPDX-License-Identifier: GPL-3.0-or-later

/**
 * 备份读写的真机（Instrument）用例：这里读写的是真实沙箱文件。
 * 备份格式、数据修复、还原决策这些不依赖设备状态的用例在 BackupModel.test.ets，
 * 这个文件只补上必须有文件系统的部分。
 */

import { afterAll, beforeAll, describe, expect, it, TestType } from '@ohos/hypium';
import fs from '@ohos.file.fs';
import abilityDelegatorRegistry from '@ohos.app.ability.abilityDelegatorRegistry';
import { readFullFile, writeTextFile } from '../../../main/ets/core/config/ConfigCommon';
import { ConfigRoot } from '../../../main/ets/core/config/Config';
import { ConfigManager } from '../../../main/ets/core/config/ConfigManager';
import {
    BackupIssueCode,
    BackupRestoreAction,
    CONSOLIDATED_BACKUP_FILE,
    CONNECTIONS_DIR,
    CONNECTIONS_INDEX_FILE,
    connectionConfigPath,
    decodeBackupEnvelope,
    fatalIssuesOf,
    GROUPS_FILE,
    hasIssueCode,
    IBackupAppVersion,
    SETTINGS_FILE
} from '../../../main/ets/core/backup/BackupModel';
import {
    exportBackupToUri,
    importBackupFromUri,
    listConfigFiles,
    readConfigSnapshot,
    restoreSystemBackup,
    writeConsolidatedBackup
} from '../../../main/ets/core/backup/BackupStore';

const OLD_APP: IBackupAppVersion = { code: 1, name: '0.0.1' };
const FUTURE_APP: IBackupAppVersion = { code: 99999999, name: '99.0.0' };
const TEST_NODE_NAME = 'it-backup-node';

let scratchDir = '';

function ensureDir(dir: string): void {
    try {
        fs.mkdirSync(dir, true);
    } catch (error) {
        // 13900015: already exists
        if (error.code !== 13900015) {
            throw error as Error;
        }
    }
}

function pathOf(relative: string): string {
    return scratchDir + '/' + relative;
}

function exists(relative: string): boolean {
    return fs.accessSync(pathOf(relative));
}

async function resetScratch(): Promise<void> {
    try {
        await fs.rmdir(scratchDir);
    } catch (error) {
        // 目录还不存在，直接建。
    }
    ensureDir(scratchDir);
}

async function writeFixture(relative: string, content: string): Promise<void> {
    const full = pathOf(relative);
    const slash = full.lastIndexOf('/');
    if (slash > scratchDir.length) {
        ensureDir(full.substring(0, slash));
    }
    await writeTextFile(content, full);
}

/** 旧格式：索引还内联在 groups.json 里（升级前的配置目录、以及老备份摊出来的文件就是这个形状）。 */
function groupsWithConnection(connectionId: string): string {
    return '{ "groups": [{ "id": "default", "name": "Default", "connections": ["' + connectionId + '"] }],' +
        ' "connections": [{ "id": "' + connectionId + '", "name": "node-a",' +
        ' "metadata": { "subscription": "https://example.test/sub" } }] }';
}

/** 新格式的 groups.json：只剩 groups，没有顶层 connections 段。 */
function groupsOnlyFixture(connectionId: string): string {
    return '{ "groups": [{ "id": "default", "name": "Default", "connections": ["' + connectionId + '"] }] }';
}

/**
 * 新格式的连接索引：单独一份 connections.json（与目录 connections/ 只差一个字符）。
 * 条目带 tags（{ type, value }，类型定义在 core/config/ConnectionTags.ts）：备份层不认识那个类型，
 * 但必须原样搬——fixture 里的这两条就是"落在磁盘上的用户数据"，任何一环丢了都算丢用户数据。
 */
function indexFixture(connectionId: string): string {
    return '{ "connections": [{ "id": "' + connectionId + '", "name": "node-a",'
        + ' "metadata": { "subscription": "https://example.test/sub" },'
        + ' "tags": [{ "type": "AddressFamily", "value": "4" }, { "type": "Manual", "value": "vip" }] }] }';
}

/** 这一版 ConfigModel 落盘的形状，也是备份必须原样收走的形状。 */
async function seedConfigDir(): Promise<void> {
    await writeFixture(GROUPS_FILE, groupsOnlyFixture('c1'));
    await writeFixture(CONNECTIONS_INDEX_FILE, indexFixture('c1'));
    await writeFixture(SETTINGS_FILE, '{ "mtu": 1420 }');
    await writeFixture(connectionConfigPath('c1'), '{ "remarks": "node-a", "server": "example.test" }');
}

/** 升级前的形状：只有 groups.json 里那一段索引，没有 connections.json。 */
async function seedLegacyConfigDir(): Promise<void> {
    await writeFixture(GROUPS_FILE, groupsWithConnection('c1'));
    await writeFixture(SETTINGS_FILE, '{ "mtu": 1420 }');
    await writeFixture(connectionConfigPath('c1'), '{ "remarks": "node-a", "server": "example.test" }');
}

/**
 * 用户真实配置目录"现在的样子"：目录里的名字列表 + 两个入口文件的内容。
 * 两次取到的串相等就等于没盖掉数据。只读，不产生任何写。
 */
async function snapshotRealConfigDir(dir: string): Promise<string> {
    let names: string[] = [];
    try {
        if (dir.length === 0 || !fs.accessSync(dir)) {
            return '<no configuration directory>';
        }
        names = await fs.listFile(dir);
    } catch (error) {
        return `<cannot list ${dir}>`;
    }
    let snapshot = 'files: ' + names.join(',') + '\n';
    // 三份顶层文件都算：只比 groups.json 的话，"索引被写到别处去了"这种盖掉用户数据的方式看不出来。
    for (const name of [GROUPS_FILE, CONNECTIONS_INDEX_FILE, SETTINGS_FILE]) {
        const content = await readFullFile(dir + '/' + name);
        snapshot += name + ': ' + (content === undefined ? '<missing>' : content) + '\n';
    }
    return snapshot;
}

export default function backupStoreTest() {
    describe('backupStoreFileTest', () => {
        beforeAll((): void => {
            const context = abilityDelegatorRegistry.getAbilityDelegator()
                .getAppContext();
            scratchDir = context.filesDir + '/backup-it';
            ensureDir(scratchDir);
        });

        afterAll(async (): Promise<void> => {
            try {
                await fs.rmdir(scratchDir);
            } catch (error) {
                // 已经没了
            }
        });

        it('collects_the_real_config_files_and_ignores_the_snapshot', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                await resetScratch();
                await seedConfigDir();
                await writeFixture(CONSOLIDATED_BACKUP_FILE, '{"not a config": true}');

                const files = await listConfigFiles(scratchDir);
                // 顶层白名单里必须有 connections.json：漏了它，备份信封里就没有索引，
                // 还原后 connections/ 下面全是没人引用的正文。
                expect(files.length).assertEqual(4);
                let sawSnapshot = false;
                let sawIndex = false;
                for (const file of files) {
                    if (file.path === CONSOLIDATED_BACKUP_FILE) {
                        sawSnapshot = true;
                    }
                    if (file.path === CONNECTIONS_INDEX_FILE) {
                        sawIndex = true;
                    }
                }
                expect(sawSnapshot).assertFalse();
                expect(sawIndex).assertTrue();

                const collected = await readConfigSnapshot(scratchDir);
                expect(fatalIssuesOf(collected.issues).length).assertEqual(0);
                expect(collected.issues.length).assertEqual(0);
                expect(collected.snapshot.groups[0].id).assertEqual('default');
                expect(collected.snapshot.connections.length).assertEqual(1);
                expect(collected.snapshot.connections[0].name).assertEqual('node-a');
                const config = collected.snapshot.connections[0].config;
                expect(config !== undefined).assertTrue();
                if (config !== undefined) {
                    expect((config as Record<string, string>)['server']).assertEqual('example.test');
                }
                // tags 是索引条目的一部分：配置目录 → 快照这个方向必须原样收走（备份层不认识它的类型）。
                const tags = collected.snapshot.connections[0].tags;
                expect(tags.length).assertEqual(2);
                expect((tags[0] as Record<string, string>)['type']).assertEqual('AddressFamily');
                expect((tags[0] as Record<string, string>)['value']).assertEqual('4');
                expect((tags[1] as Record<string, string>)['type']).assertEqual('Manual');
                expect((tags[1] as Record<string, string>)['value']).assertEqual('vip');
                done();
            });

        it('collects_a_legacy_config_dir_without_a_connections_index', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                // 升级前的目录：没有 connections.json 不是错误，索引从 groups.json 里那段读出来。
                await resetScratch();
                await seedLegacyConfigDir();

                const files = await listConfigFiles(scratchDir);
                expect(files.length).assertEqual(3);
                let sawIndex = false;
                for (const file of files) {
                    if (file.path === CONNECTIONS_INDEX_FILE) {
                        sawIndex = true;
                    }
                }
                expect(sawIndex).assertFalse();

                const collected = await readConfigSnapshot(scratchDir);
                expect(collected.issues.length).assertEqual(0);
                expect(collected.snapshot.connections.length).assertEqual(1);
                expect(collected.snapshot.connections[0].name).assertEqual('node-a');
                const metadata = collected.snapshot.connections[0].metadata as Record<string, string>;
                expect(metadata['subscription']).assertEqual('https://example.test/sub');
                done();
            });

        it('writes_a_snapshot_that_the_same_build_can_read_back', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                await resetScratch();
                await seedConfigDir();

                const written = await writeConsolidatedBackup(scratchDir);
                expect(fatalIssuesOf(written.issues).length).assertEqual(0);
                expect(exists(CONSOLIDATED_BACKUP_FILE)).assertTrue();

                const text = await readFullFile(pathOf(CONSOLIDATED_BACKUP_FILE));
                expect(text !== undefined).assertTrue();
                if (text === undefined) {
                    done();
                    return;
                }
                const envelope = decodeBackupEnvelope(text).envelope;
                expect(envelope !== undefined).assertTrue();
                if (envelope === undefined) {
                    done();
                    return;
                }
                // 信封里的 snapshot 形状没变（索引照旧内联在这一层），所以 BACKUP_FORMAT_VERSION 不用升。
                expect(envelope.snapshot.groups.length).assertEqual(1);
                expect(envelope.snapshot.groups[0].connections[0]).assertEqual('c1');
                expect(envelope.snapshot.connections.length).assertEqual(1);
                expect(envelope.snapshot.connections[0].name).assertEqual('node-a');
                expect(envelope.snapshot.connections[0].config !== undefined).assertTrue();
                done();
            });

        it('rebuilds_the_config_dir_from_the_snapshot_after_a_lost_groups_file', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                await resetScratch();
                await seedConfigDir();
                await writeConsolidatedBackup(scratchDir);
                await fs.unlink(pathOf(GROUPS_FILE));
                await fs.unlink(pathOf(CONNECTIONS_INDEX_FILE));
                expect(exists(GROUPS_FILE)).assertFalse();

                const outcome = await restoreSystemBackup(scratchDir, OLD_APP);
                expect(outcome.plan.action).assertEqual(BackupRestoreAction.Repair);
                expect(outcome.applied).assertTrue();
                expect(exists(GROUPS_FILE)).assertTrue();
                // 修复要两份索引都落回去：只写 groups.json 的话，下一次启动没有索引可用（正文全成孤儿）。
                expect(exists(CONNECTIONS_INDEX_FILE)).assertTrue();

                const restored = await readConfigSnapshot(scratchDir);
                expect(restored.issues.length).assertEqual(0);
                expect(restored.snapshot.groups[0].connections[0]).assertEqual('c1');
                expect(restored.snapshot.connections[0].config !== undefined).assertTrue();
                done();
            });

        it('keeps_connection_tags_through_the_real_snapshot_and_repair', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                // tags 走一遍真实磁盘：connections.json（带 tags）→ 收进 backup.json（collect 那半）→
                // repair 用 renderBackupConfigFiles 摊回来（写回那半）。两头任何一头不显式搬运，
                // 用户的 tag 就在这条链上静默消失（docs §3 不变量 5 点名的坑）。
                await resetScratch();
                await seedConfigDir();
                await writeConsolidatedBackup(scratchDir);
                await fs.unlink(pathOf(GROUPS_FILE));
                await fs.unlink(pathOf(CONNECTIONS_INDEX_FILE));

                const outcome = await restoreSystemBackup(scratchDir, OLD_APP);
                expect(outcome.plan.action).assertEqual(BackupRestoreAction.Repair);
                expect(outcome.applied).assertTrue();
                expect(exists(CONNECTIONS_INDEX_FILE)).assertTrue();

                const indexText = await readFullFile(pathOf(CONNECTIONS_INDEX_FILE));
                expect(indexText !== undefined).assertTrue();
                if (indexText === undefined) {
                    done();
                    return;
                }
                const entries = (JSON.parse(indexText) as Record<string, Object>)['connections'] as object[];
                const tags = entries[0]['tags'] as object[];
                expect(tags.length).assertEqual(2);
                expect((tags[0] as Record<string, string>)['type']).assertEqual('AddressFamily');
                expect((tags[0] as Record<string, string>)['value']).assertEqual('4');
                expect((tags[1] as Record<string, string>)['type']).assertEqual('Manual');
                expect((tags[1] as Record<string, string>)['value']).assertEqual('vip');
                done();
            });

        it('does_not_touch_files_when_the_data_came_from_a_newer_app', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                await resetScratch();
                await seedConfigDir();
                await writeConsolidatedBackup(scratchDir);
                await fs.unlink(pathOf(GROUPS_FILE));

                const outcome = await restoreSystemBackup(scratchDir, FUTURE_APP);
                expect(outcome.plan.action).assertEqual(BackupRestoreAction.Keep);
                expect(outcome.applied).assertFalse();
                // 没重建，也没把快照当成配置留下。
                expect(exists(GROUPS_FILE)).assertFalse();
                done();
            });

        it('resets_a_config_dir_whose_restored_data_is_unusable', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                await resetScratch();
                await writeFixture(GROUPS_FILE, 'this is not JSON');
                await writeFixture(CONNECTIONS_INDEX_FILE, indexFixture('c1'));
                expect(exists(CONNECTIONS_INDEX_FILE)).assertTrue();

                const outcome = await restoreSystemBackup(scratchDir, OLD_APP);
                expect(outcome.plan.action).assertEqual(BackupRestoreAction.Reset);
                expect(outcome.applied).assertTrue();
                // 推倒重来要连连接索引一起删：留着它，下次启动读回来的还是旧的那一份，
                // 而新的 groups.json 是空索引——"彻底"就没了。正文不删（没人引用它们，只是孤儿）。
                expect(exists(GROUPS_FILE)).assertFalse();
                expect(exists(CONNECTIONS_INDEX_FILE)).assertFalse();
                expect(exists(CONSOLIDATED_BACKUP_FILE)).assertFalse();
                done();
            });

        it('keeps_a_restored_new_format_groups_file_without_an_index_section', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                // isGroupsFileUsable 的判定语义没变：能解析出至少一个分组就算可用。
                // 新格式的 groups.json 里**没有** connections 段，也必须判可用（否则一次正常还原会被推倒重来）。
                await resetScratch();
                await writeFixture(GROUPS_FILE, groupsOnlyFixture('c1'));
                await writeFixture(CONNECTIONS_INDEX_FILE, indexFixture('c1'));
                await writeFixture(connectionConfigPath('c1'), '{ "remarks": "node-a" }');

                const outcome = await restoreSystemBackup(scratchDir, OLD_APP);
                expect(outcome.plan.action).assertEqual(BackupRestoreAction.Keep);
                expect(outcome.applied).assertFalse();
                expect(exists(GROUPS_FILE)).assertTrue();
                expect(exists(CONNECTIONS_INDEX_FILE)).assertTrue();
                done();
            });

        it('a_broken_index_file_does_not_make_the_groups_file_unusable', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                // 同一处判定的另一面：连接索引坏不坏、在不在，都不构成"groups.json 不可用"的理由——
                // isGroupsFileUsable 只问那份文件。
                await resetScratch();
                await writeFixture(GROUPS_FILE, groupsOnlyFixture('c1'));
                await writeFixture(CONNECTIONS_INDEX_FILE, '{ oops');

                const outcome = await restoreSystemBackup(scratchDir, OLD_APP);
                expect(outcome.plan.action).assertEqual(BackupRestoreAction.Keep);
                expect(outcome.applied).assertFalse();
                expect(exists(GROUPS_FILE)).assertTrue();
                done();
            });

        it('prefers_connections_json_when_the_real_directory_has_both', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                // 半迁移状态（升级后还没跑过 saveConfigurations、或人手改过）：两份索引都在，
                // 以 connections.json 为准，groups.json 里那段只补它没有的 id。这条与
                // ConfigManager.test.ets 里读盘的那条是同一个规则，只是走备份这条路——两边不同源就会
                // 出现"界面上有这条连接、导出里没有"。
                await resetScratch();
                await writeFixture(GROUPS_FILE,
                    '{ "groups": [{ "id": "default", "name": "Default", "connections": ["c1", "c2"] }],'
                    + ' "connections": [{ "id": "c1", "name": "stale-in-groups" },'
                    + ' { "id": "c2", "name": "legacy-only" }] }');
                await writeFixture(CONNECTIONS_INDEX_FILE,
                    '{ "connections": [{ "id": "c1", "name": "from-connections-json" }] }');
                await writeFixture(connectionConfigPath('c1'), '{ "remarks": "node-a" }');
                await writeFixture(connectionConfigPath('c2'), '{ "remarks": "node-b" }');

                const collected = await readConfigSnapshot(scratchDir);
                expect(fatalIssuesOf(collected.issues).length).assertEqual(0);
                expect(collected.snapshot.connections.length).assertEqual(2);
                expect(collected.snapshot.connections[0].id).assertEqual('c1');
                expect(collected.snapshot.connections[0].name).assertEqual('from-connections-json');
                expect(collected.snapshot.connections[1].id).assertEqual('c2');
                expect(collected.snapshot.connections[1].name).assertEqual('legacy-only');
                // 两条引用都在索引里，所以不会被裁成 unknown_connection。
                expect(collected.snapshot.groups[0].connections.length).assertEqual(2);
                expect(hasIssueCode(collected.issues, BackupIssueCode.UnknownConnection)).assertFalse();
                expect(hasIssueCode(collected.issues, BackupIssueCode.DuplicatedConnection)).assertFalse();
                done();
            });

        it('reports_missing_and_orphan_connection_files_of_a_real_directory', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                await resetScratch();
                await writeFixture(GROUPS_FILE,
                    '{ "groups": [{ "id": "default", "name": "Default", "connections": ["not-here"] }],' +
                    ' "connections": [{ "id": "gone", "name": "deleted-node" }] }');
                await writeFixture(connectionConfigPath('stray'), '{}');

                const collected = await readConfigSnapshot(scratchDir);
                expect(hasIssueCode(collected.issues, BackupIssueCode.UnknownConnection)).assertTrue();
                expect(hasIssueCode(collected.issues, BackupIssueCode.MissingConnectionConfig)).assertTrue();
                expect(hasIssueCode(collected.issues, BackupIssueCode.OrphanConnectionConfig)).assertTrue();
                expect(fatalIssuesOf(collected.issues).length).assertEqual(0);
                // 快照文件不算配置，这里只剩 groups.json 和那份没人引用的配置。
                expect((await listConfigFiles(scratchDir)).length).assertEqual(2);
                done();
            });

        it('leaves_the_previous_files_when_the_repair_cannot_be_written', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                await resetScratch();
                await seedConfigDir();
                await writeConsolidatedBackup(scratchDir);

                // 把 connections/ 换成同名的普通文件：连接配置放不下。
                await fs.rmdir(pathOf(CONNECTIONS_DIR));
                await writeFixture(CONNECTIONS_DIR, 'not a directory');
                // 先确认前提真的成立，否则下面的断言会因为别的原因通过。
                expect(fs.statSync(pathOf(CONNECTIONS_DIR)).isFile()).assertTrue();
                const groupsBefore = await readFullFile(pathOf(GROUPS_FILE));
                expect(groupsBefore !== undefined).assertTrue();

                const outcome = await restoreSystemBackup(scratchDir, OLD_APP);
                expect(outcome.plan.action).assertEqual(BackupRestoreAction.Repair);
                expect(outcome.applied).assertFalse();
                // 放不下就不写：一份配置也不该被换掉。
                const groupsAfter = await readFullFile(pathOf(GROUPS_FILE));
                if (groupsBefore === undefined || groupsAfter === undefined) {
                    done();
                    return;
                }
                expect(groupsAfter).assertEqual(groupsBefore);
                expect(fs.statSync(pathOf(CONNECTIONS_DIR)).isFile()).assertTrue();
                done();
            });

        it('writes_nothing_when_the_config_dir_cannot_be_read', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                await resetScratch();

                const collected = await writeConsolidatedBackup(scratchDir);
                expect(hasIssueCode(collected.issues, BackupIssueCode.NoGroupsFile)).assertTrue();
                expect(exists(CONSOLIDATED_BACKUP_FILE)).assertFalse();
                done();
            });
    });

    describe('configManagerRestoreTest', () => {
        let backupFilePath = '';
        // 这几步会经过单例真的读写配置目录，所以先把单例指到用例自己的沙箱临时目录：
        // 指到 ConfigManager 默认路径的话，在真机上跑一次就把用户现有的连接盖掉了。
        let realConfigDir = '';
        let realDirBefore = '';

        beforeAll(async (): Promise<void> => {
            const context = abilityDelegatorRegistry.getAbilityDelegator()
                .getAppContext();
            scratchDir = context.filesDir + '/backup-it';
            // 从空的临时目录开始：上一轮没清干净的话，残留的配置会让下面的断言假绿。
            await resetScratch();
            realConfigDir = ConfigManager.configDirPath;
            realDirBefore = await snapshotRealConfigDir(realConfigDir);
            ConfigManager.setConfigDirForTest(scratchDir + '/config');
            await ConfigManager.reloadConfigurations();
            await ConfigManager.saveConfigurations();
            backupFilePath = scratchDir + '/roundtrip.json';
        });

        afterAll(async (): Promise<void> => {
            try {
                await fs.rmdir(scratchDir);
            } catch (error) {
                // 已经没了
            }
            // 单例不能停在一个刚被删掉的目录上；换回真实路径后再 reload，
            // 否则内存里留的还是临时目录那一套。这里不写配置文件，
            // 只在真实目录不存在时把它 mkdir 出来。
            ConfigManager.setConfigDirForTest(realConfigDir);
            await ConfigManager.reloadConfigurations();
        });

        it('restores_a_removed_connection_through_a_backup_file', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                await ConfigManager.addConnectionToGroup(TEST_NODE_NAME, 'default', new ConfigRoot());

                const exported = await exportBackupToUri(backupFilePath);
                expect(exported.ok).assertTrue();
                // 导出的条数来自**索引**：这一版起索引在 connections.json 里，收集时漏了它这里就是 0
                // （正文文件被报成孤儿），下面那条"从备份里找回被删掉的连接"也就没有可找回的东西。
                expect(exported.connectionCount >= 1).assertTrue();
                expect(exported.groupCount >= 1).assertTrue();

                const text = await readFullFile(backupFilePath);
                expect(text !== undefined).assertTrue();
                if (text === undefined) {
                    done();
                    return;
                }
                const envelope = decodeBackupEnvelope(text).envelope;
                expect(envelope !== undefined).assertTrue();
                if (envelope === undefined) {
                    done();
                    return;
                }
                let connectionId = '';
                for (const connection of envelope.snapshot.connections) {
                    if (connection.name === TEST_NODE_NAME) {
                        connectionId = connection.id;
                    }
                }
                expect(connectionId.length > 0).assertTrue();

                // 先真的删掉，再靠备份找回来。
                expect(await ConfigManager.removeConnection(connectionId)).assertTrue();
                expect(ConfigManager.getConnection(connectionId) === undefined).assertTrue();

                const imported = await importBackupFromUri(backupFilePath);
                expect(imported.ok).assertTrue();
                expect(imported.connectionCount >= 1).assertTrue();

                const restored = ConfigManager.getConnection(connectionId);
                expect(restored !== undefined).assertTrue();
                if (restored !== undefined) {
                    expect(restored.name).assertEqual(TEST_NODE_NAME);
                }
                done();
            });

        // 这条放在最后：前面那条是真的经过单例读写配置目录，跑完用户那边的数据必须一个字都没变。
        // 保证本身没有别的东西守着——以后谁新增一条直接用 ConfigManager 又忘了换目录的用例，这里才会红。
        it('leaves_the_users_real_config_dir_untouched', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                expect(realConfigDir.length > 0).assertTrue();
                expect(await snapshotRealConfigDir(realConfigDir)).assertEqual(realDirBefore);
                done();
            });
    });
}
