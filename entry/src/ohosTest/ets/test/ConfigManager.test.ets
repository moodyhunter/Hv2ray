// SPDX-License-Identifier: GPL-3.0-or-later

/**
 * 配置落盘层（core/config/ConfigManager.ets）的真机（Instrument）用例。
 *
 * 这一层的契约只有碰文件才成立：先删后写、写失败只回布尔、删除失败不影响布尔、
 * loadConfigurations 不通知而 reloadConfigurations 通知、settings.json 只在写成功之后才推进内存、
 * 以及任何一次改动落到磁盘之后不留"索引指向不存在的正文"或"正文不被任何索引引用"。
 * 决策与记录格式的用例在 ConfigModel.test.ets，这里不重复；这里只补只有磁盘才有的部分。
 *
 * 这几步走的是进程内单例，所以每一步都先把目录指到用例自建的沙箱；afterAll 换回真实路径
 * 并且再 reload 一次——只换路径不 reload，内存里留的就是沙箱那一套数据。最后一条用例钉的
 * 就是"用户现有的配置目录一个字都没变"（BackupStore.test.ets 里另有一份同样的保证）。
 */

import { afterAll, beforeAll, beforeEach, describe, expect, it, TestType } from '@ohos/hypium';
import fs from '@ohos.file.fs';
import abilityDelegatorRegistry from '@ohos.app.ability.abilityDelegatorRegistry';
import { readFullFile, writeTextFile } from '../../../main/ets/core/config/ConfigCommon';
import { ConfigRoot, Outbound } from '../../../main/ets/core/config/Config';
import { ConfigChangeListener, ConfigManager } from '../../../main/ets/core/config/ConfigManager';
import { IGroup } from '../../../main/ets/core/config/ConfigRecords';
import { WireGuardSettings } from '../../../main/ets/core/config/WgSettings';
import {
    BackupIssueCode,
    connectionConfigPath,
    GROUPS_FILE,
    hasIssueCode,
    SETTINGS_FILE
} from '../../../main/ets/core/backup/BackupModel';
import { readConfigSnapshot } from '../../../main/ets/core/backup/BackupStore';

const GROUP_A = 'cm-it-a';
const GROUP_B = 'cm-it-b';
const NODE_NAME = 'cm-it-node';

let scratchDir = '';
let configDir = '';
let realConfigDir = '';
let realDirBefore = '';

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

function configPath(relative: string): string {
    return configDir + '/' + relative;
}

function fileExists(relative: string): boolean {
    return existsAt(configPath(relative));
}

function existsAt(absolute: string): boolean {
    try {
        return fs.accessSync(absolute);
    } catch (error) {
        return false;
    }
}

async function readConfigText(relative: string): Promise<string> {
    const text = await readFullFile(configPath(relative));
    return text === undefined ? '' : text;
}

function connectionRoot(host: string): ConfigRoot {
    return JSON.parse('{"inbounds":[],' +
        '"outbounds":[{"tag":"outbound","protocol":"vmess","settings":{"address":"' + host +
        '","port":443,"uuid":"u"}}],"router":{"rule":[]}}') as ConfigRoot;
}

function groupById(groupId: string): IGroup | undefined {
    return ConfigManager.allGroups.get(groupId);
}

function memberIds(groupId: string): string {
    const group = groupById(groupId);
    return group === undefined ? '' : group.connections.join(',');
}

/** 每次都要从空目录开始：残留的配置文件会让下面的"新建目录"那几步假绿。 */
async function resetConfigDir(): Promise<void> {
    try {
        await fs.rmdir(configDir);
    } catch (error) {
        // 还没有这个目录
    }
    ensureDir(configDir);
    pointBackToConfigDir();
    await ConfigManager.reloadConfigurations();
}

/**
 * 只是把单例指回沙箱目录，不擦目录里的东西：
 * "写失败要留着旧值"那一条要的就是上一次真的写成功的那份 settings.json。
 */
function pointBackToConfigDir(): void {
    ConfigManager.setConfigDirForTest(configDir);
}

/**
 * 让"写不进去"这件事发生：把配置目录指到一个**普通文件**下面，
 * 于是 mkdir、打开、写入全都失败，而内存里的改动照常生效。
 * 这就是 AGENTS.md 第 8 节那条"写失败只记日志、不上报"的现场。
 */
async function pointAtAnUnwritableDir(): Promise<void> {
    await writeTextFile('not a directory', scratchDir + '/blocked');
    ConfigManager.setConfigDirForTest(scratchDir + '/blocked/config');
}

async function snapshotDir(dir: string): Promise<string> {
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
    for (const name of [GROUPS_FILE, SETTINGS_FILE]) {
        const content = await readFullFile(dir + '/' + name);
        snapshot += name + ': ' + (content === undefined ? '<missing>' : content) + '\n';
    }
    return snapshot;
}

export default function configManagerTest() {
    describe('configManagerDiskTest', () => {
        beforeAll(async (): Promise<void> => {
            const context = abilityDelegatorRegistry.getAbilityDelegator()
                .getAppContext();
            scratchDir = context.filesDir + '/config-manager-it';
            configDir = scratchDir + '/config';
            ensureDir(scratchDir);
            realConfigDir = ConfigManager.configDirPath;
            realDirBefore = await snapshotDir(realConfigDir);
        });

        afterAll(async (): Promise<void> => {
            try {
                await fs.rmdir(scratchDir);
            } catch (error) {
                // 已经没了
            }
            ConfigManager.setConfigDirForTest(realConfigDir);
            await ConfigManager.reloadConfigurations();
        });

        beforeEach(async (): Promise<void> => {
            await resetConfigDir();
        });

        // -------------------------------------------------------- 新建目录与冷启动的两步

        it('seeds_the_builtin_groups_in_a_brand_new_directory', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                // loadConfigurations 只建目录、不写文件：把默认组落到磁盘是
                // EntryAbility.onCreate 里紧跟着那一步 saveConfigurations 的职责（两条时序别混）。
                expect(fileExists(GROUPS_FILE)).assertFalse();
                expect(Array.from(ConfigManager.allGroups.keys()).join(','))
                    .assertEqual('default,subscription');

                expect(await ConfigManager.saveConfigurations()).assertTrue();
                expect(fileExists(GROUPS_FILE)).assertTrue();
                const groupsText = await readConfigText(GROUPS_FILE);
                expect(groupsText.includes('"default"')).assertTrue();
                done();
            });

        // -------------------------------------------------------- 写盘：先删后写的结果

        it('writes_the_connection_body_before_the_index', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                await ConfigManager.addConnectionToGroup(NODE_NAME, 'default',
                    connectionRoot('a.example'));
                const connId = memberIds('default').split(',')[0];
                expect(connId.length > 0).assertTrue();

                // 索引写成功的时候它指向的正文必须已经在磁盘上（写计划里正文排在前面）。
                expect(fileExists(connectionConfigPath(connId))).assertTrue();
                const groupsText = await readConfigText(GROUPS_FILE);
                expect(groupsText.includes(`"${connId}"`)).assertTrue();
                // 归属只有一处判据：从连接能找回它所在的组。
                expect(ConfigManager.getGroupOfConnection(connId)?.id).assertEqual('default');

                // 备份侧按同一批路径词汇读：任何一条 issue 都是"两处不同源"的证据。
                const collected = await readConfigSnapshot(configDir);
                expect(hasIssueCode(collected.issues, BackupIssueCode.UnknownConnection)).assertFalse();
                expect(hasIssueCode(collected.issues, BackupIssueCode.MissingConnectionConfig)).assertFalse();
                expect(hasIssueCode(collected.issues, BackupIssueCode.OrphanConnectionConfig)).assertFalse();
                done();
            });

        it('a_failed_delete_does_not_turn_the_result_false', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                await ConfigManager.addConnectionToGroup(NODE_NAME, 'default',
                    connectionRoot('b.example'));
                const connId = memberIds('default').split(',')[0];
                // 先把正文手工删掉，让 applyChanges 里那次 unlink 失败：
                // 按 AGENTS.md 第 8 节，删除失败连返回的布尔都不影响，
                // 于是这次改动照样"成功"，而 groups.json 已经不再引用它。
                try {
                    await fs.unlink(configPath(connectionConfigPath(connId)));
                } catch (error) {
                    expect().assertFail();
                }
                expect(fileExists(connectionConfigPath(connId))).assertFalse();

                expect(await ConfigManager.removeConnection(connId)).assertTrue();
                expect(memberIds('default')).assertEqual('');
                expect((await readConfigText(GROUPS_FILE)).includes(`"${connId}"`)).assertFalse();
                expect(ConfigManager.getConnection(connId)).assertUndefined();
                done();
            });

        it('refuses_a_write_without_rolling_back_the_memory', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                await pointAtAnUnwritableDir();

                const createdId: string = await ConfigManager.createGroup(GROUP_A);
                // 布尔只表示"落盘成功吗"，不表示"内存改没改"——这两件事在这里就是分开的。
                expect(createdId.length > 0).assertTrue();
                expect(groupById(createdId) !== undefined).assertTrue();
                expect(existsAt(scratchDir + '/blocked/config/' + GROUPS_FILE)).assertFalse();

                await resetConfigDir();
                expect(groupById(createdId)).assertUndefined();
                done();
            });

        // -------------------------------------------------------- 通知：两条时序

        it('notifies_on_reload_and_on_mutations_but_never_on_a_bare_load', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                // 界面（Home / 详情页）的派生视图只靠 notifyChanged 重建：
                // @Trace 的 Map 不会把组与连接的增删传到界面。这条时序没人兜着的话，
                // 还原备份后左列表会停在旧数据上。
                let notified = 0;
                const listener: ConfigChangeListener = (): void => {
                    notified += 1;
                };
                ConfigManager.onChanged(listener);

                await ConfigManager.loadConfigurations();
                expect(notified).assertEqual(0);
                await ConfigManager.reloadConfigurations();
                expect(notified).assertEqual(1);

                await ConfigManager.createGroup(GROUP_A);
                expect(notified).assertEqual(2);

                ConfigManager.offChanged(listener);
                await ConfigManager.createGroup(GROUP_B);
                expect(notified).assertEqual(2);
                done();
            });

        // -------------------------------------------------------- settings.json 的两段

        it('persists_wireguard_settings_and_reads_them_back', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                const settings = new WireGuardSettings();
                settings.privateKey = 'cm-private';
                settings.peerPublicKey = 'cm-peer';
                settings.peerEndpoint = 'wg.example:51820';
                settings.localIp = '100.64.0.1';
                settings.routes = ['100.64.0.0/10'];

                expect(await ConfigManager.saveWireGuardSettings(settings)).assertTrue();
                expect((await readConfigText(SETTINGS_FILE)).includes('"privateKey": "cm-private"'))
                    .assertTrue();
                expect(ConfigManager.wireGuard.peerEndpoint).assertEqual('wg.example:51820');

                // 换一次进程（reload）读回来的必须是同一份：这就是 Settings 页与启动装配的输入。
                await ConfigManager.reloadConfigurations();
                expect(ConfigManager.wireGuard.privateKey).assertEqual('cm-private');
                expect(ConfigManager.wireGuard.routes.join(',')).assertEqual('100.64.0.0/10');
                done();
            });

        it('keeps_the_previous_wireguard_values_when_the_write_fails', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                const kept = new WireGuardSettings();
                kept.privateKey = 'keep-me';
                expect(await ConfigManager.saveWireGuardSettings(kept)).assertTrue();

                await pointAtAnUnwritableDir();
                const lost = new WireGuardSettings();
                lost.privateKey = 'lost-me';
                expect(await ConfigManager.saveWireGuardSettings(lost)).assertFalse();
                // 渲染用的是传进来的那一份，内存里留的是旧值：写失败不能把一次没存的改动带进启动装配。
                expect(ConfigManager.wireGuard.privateKey).assertEqual('keep-me');

                // 只换回目录、不擦：磁盘上那份 settings.json 就是这次要验证的东西。
                pointBackToConfigDir();
                await ConfigManager.reloadConfigurations();
                expect(ConfigManager.wireGuard.privateKey).assertEqual('keep-me');
                done();
            });

        // -------------------------------------------------------- 连接正文的读回

        it('reads_a_connection_file_back_and_refuses_a_broken_one', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                await ConfigManager.addConnectionToGroup(NODE_NAME, 'default',
                    connectionRoot('d.example'));
                const connId = memberIds('default').split(',')[0];

                // 这一条走的是 parseRecordText 的非 ISerializable 分支：正文是内核配置，
                // 原样摊平存盘，不套任何 ISerializable 形状。
                const loaded = await ConfigManager.loadConnectionFromFile(connId);
                expect(loaded !== undefined).assertTrue();
                if (loaded !== undefined) {
                    const outbound = (loaded.outbounds as Outbound[])[0];
                    expect(outbound.protocol).assertEqual('vmess');
                    const settings = outbound.settings as Record<string, Object>;
                    expect(settings['address']).assertEqual('d.example');
                }

                // 人改坏过的正文：不能把半份配置交给内核，只能报"读不出"。
                await writeTextFile('{ oops', configPath(connectionConfigPath(connId)));
                expect(await ConfigManager.loadConnectionFromFile(connId)).assertUndefined();
                expect(await ConfigManager.loadConnectionFromFile('no-such-connection'))
                    .assertUndefined();
                done();
            });

        it('refuses_to_point_the_configuration_at_an_empty_directory', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                const before = ConfigManager.configDirPath;
                ConfigManager.setConfigDirForTest('');
                expect(ConfigManager.configDirPath).assertEqual(before);
                done();
            });

        // 放在最后：上面每一步都经过单例读写沙箱目录，用户那边必须一个字都没变。
        it('leaves_the_users_real_config_dir_untouched', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                expect(realConfigDir.length > 0).assertTrue();
                expect(await snapshotDir(realConfigDir)).assertEqual(realDirBefore);
                done();
            });
    });
}
