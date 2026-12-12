// SPDX-License-Identifier: GPL-3.0-or-later

/**
 * 配置落盘层（core/config/ConfigManager.ets）的真机（Instrument）用例。
 *
 * 这一层的契约只有碰文件才成立：先删后写、写失败只回布尔、删除失败不影响布尔、
 * loadConfigurations 不通知而 reloadConfigurations 通知、settings.json 只在写成功之后才推进内存、
 * 以及任何一次改动落到磁盘之后不留"索引指向不存在的正文"或"正文不被任何索引引用"。
 * 连接索引拆成独立的 connections.json 之后，只有磁盘才测得出的部分多了三件：**老格式（索引内联在
 * groups.json 里）经 load → save 这两步迁到两份文件且索引一条不丢**（迁移没有独立的执行点，
 * 读侧的回退通道就是它）、两份都在时以 connections.json 为准、坏一份不带崩另一份。
 * 另外还有一件只有真机才测得了的事：连接族属那份**只在进程内**的缓存（它不落盘，所以磁盘上没有
 * 第二处真相）——首轮回填并只读一次正文、写正文时跟着更新、删正文时清条目、重载时整片清空。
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
import {
    ConfigChangeListener,
    ConfigManager,
    IGroupCreateResult
} from '../../../main/ets/core/config/ConfigManager';
import { DEFAULT_GROUP_ID, IGroup, IImportedConnection, SUBSCRIPTION_GROUP_ID } from '../../../main/ets/core/config/ConfigRecords';
import { WireGuardSettings } from '../../../main/ets/core/config/WgSettings';
import {
    BackupIssueCode,
    CONNECTIONS_DIR,
    CONNECTIONS_INDEX_FILE,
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
    // 三份顶层文件都要进快照：连接索引拆出来之后漏掉 connections.json，
    // "用户的配置目录一个字都没变"那条保证就少看了一个文件。
    for (const name of [GROUPS_FILE, CONNECTIONS_INDEX_FILE, SETTINGS_FILE]) {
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
                // 拆出 connections.json 之后这句对两份都成立——load 一份都不写。
                expect(fileExists(GROUPS_FILE)).assertFalse();
                expect(fileExists(CONNECTIONS_INDEX_FILE)).assertFalse();
                expect(Array.from(ConfigManager.allGroups.keys()).join(','))
                    .assertEqual(`${DEFAULT_GROUP_ID},${SUBSCRIPTION_GROUP_ID}`);

                expect(await ConfigManager.saveConfigurations()).assertTrue();
                // saveConfigurations 现在写两份索引（connections.json 在前、groups.json 在后）：
                // 空索引也要落一份文件，否则"首启两份都没有"和"两份都有但索引是空的"这两种磁盘
                // 形状在读侧就没有区别，迁移矩阵里那一格就没人钉。
                expect(fileExists(GROUPS_FILE)).assertTrue();
                expect(fileExists(CONNECTIONS_INDEX_FILE)).assertTrue();
                const groupsText = await readConfigText(GROUPS_FILE);
                expect(groupsText.includes(`"${DEFAULT_GROUP_ID}"`)).assertTrue();
                // 每个组都带一个 address 为空串的订阅槽：groups.json 因此始终自描述。
                expect(groupsText.includes('"subscription": {')).assertTrue();
                // groups.json 里不再内联连接索引（顶层那个键；组里的成员数组同名，按缩进区分）。
                expect(groupsText.includes('\n  "connections":')).assertFalse();
                const indexText = await readConfigText(CONNECTIONS_INDEX_FILE);
                expect(indexText.includes('"connections": []')).assertTrue();
                done();
            });

        it('migrates_a_legacy_groups_json_into_the_two_index_files', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                // 迁移矩阵里最要紧的一格：真机上现存的只有老格式（索引内联在 groups.json 里）。
                // 冷启动的 load → save 这两步就是执行点，没有独立的迁移器——读侧的回退通道本身就是迁移通道。
                await writeTextFile('{"groups":[{"id":"default","name":"Default","connections":["legacy-a",'
                    + '"legacy-b"]},{"id":"legacy-it","name":"Legacy It","connections":[]}],'
                    + '"connections":[{"id":"legacy-a","name":"legacy node a","metadata":{}},'
                    + '{"id":"legacy-b","name":"legacy node b","metadata":{}}]}', configPath(GROUPS_FILE));
                await ConfigManager.reloadConfigurations();

                // 第一步：老格式读进来，索引完整（这一句挡的就是 P1-0 那个 .length 抛）。
                expect(memberIds(DEFAULT_GROUP_ID)).assertEqual('legacy-a,legacy-b');
                expect(ConfigManager.getConnection('legacy-a')?.name).assertEqual('legacy node a');
                expect(ConfigManager.getConnection('legacy-b')?.name).assertEqual('legacy node b');
                expect(ConfigManager.allGroups.get('legacy-it')?.name).assertEqual('Legacy It');
                expect(fileExists(CONNECTIONS_INDEX_FILE)).assertFalse();

                // 第二步：落盘写成两份。此后 groups.json 只剩 groups，索引在 connections.json。
                expect(await ConfigManager.saveConfigurations()).assertTrue();
                const groupsText = await readConfigText(GROUPS_FILE);
                const indexText = await readConfigText(CONNECTIONS_INDEX_FILE);
                expect(groupsText.includes('\n  "connections":')).assertFalse();
                expect(indexText.includes('"id": "legacy-a"')).assertTrue();
                expect(indexText.includes('"name": "legacy node b"')).assertTrue();

                // 第三步：再读一遍，索引一条没丢、名字也没漂——这才是"搬家不改语义"。
                // （ConfigManager 不交 allConnections 这个 Map，"一条没丢"只能按 id 逐条点名 +
                // 按组的成员列表对：这两句合起来就是索引完整。）
                await ConfigManager.reloadConfigurations();
                expect(memberIds(DEFAULT_GROUP_ID)).assertEqual('legacy-a,legacy-b');
                expect(ConfigManager.getConnection('legacy-a')?.name).assertEqual('legacy node a');
                expect(ConfigManager.getConnection('legacy-b')?.name).assertEqual('legacy node b');
                expect(ConfigManager.allGroups.get('legacy-it')?.name).assertEqual('Legacy It');
                expect(groupById('legacy-it')?.connections.length).assertEqual(0);
                done();
            });

        it('prefers_the_connections_index_over_a_stale_legacy_section', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                // 半迁移状态（两份都有、内容已经漂了）：以 connections.json 为准，
                // legacy 只补它没有的 id。磁盘上真能出现这种形状——上次写一半失败过。
                await writeTextFile('{"groups":[{"id":"default","name":"Default","connections":["both",'
                    + '"only-legacy"]}],"connections":[{"id":"both","name":"from groups","metadata":{}},'
                    + '{"id":"only-legacy","name":"only legacy","metadata":{}}]}', configPath(GROUPS_FILE));
                await writeTextFile('{"connections":[{"id":"both","name":"from index","metadata":{}}]}',
                    configPath(CONNECTIONS_INDEX_FILE));
                await ConfigManager.reloadConfigurations();
                expect(ConfigManager.getConnection('both')?.name).assertEqual('from index');
                expect(ConfigManager.getConnection('only-legacy')?.name).assertEqual('only legacy');
                // 下次落盘把合并后的那份整体写到新文件里，legacy 那段就此消失。
                expect(await ConfigManager.saveConfigurations()).assertTrue();
                const indexText = await readConfigText(CONNECTIONS_INDEX_FILE);
                expect(indexText.includes('"name": "from index"')).assertTrue();
                expect(indexText.includes('"name": "only legacy"')).assertTrue();
                expect((await readConfigText(GROUPS_FILE)).includes('\n  "connections":')).assertFalse();
                done();
            });

        it('survives_a_broken_connections_index_without_losing_the_groups', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                // 磁盘上的 connections.json 被改坏 / 写坏：只影响它自己。
                // groups.json 照常可用，索引回落到 groups.json 里那段 legacy（老配置本来就只有那一处）。
                await writeTextFile('{"groups":[{"id":"default","name":"Default","connections":["one"]},'
                    + '{"id":"broken-it","name":"Broken It","connections":[]}],'
                    + '"connections":[{"id":"one","name":"only legacy node","metadata":{}}]}', configPath(GROUPS_FILE));
                await writeTextFile('{ oops', configPath(CONNECTIONS_INDEX_FILE));
                await ConfigManager.reloadConfigurations();
                expect(ConfigManager.allGroups.get('broken-it')?.name).assertEqual('Broken It');
                expect(ConfigManager.getConnection('one')?.name).assertEqual('only legacy node');
                expect(memberIds(DEFAULT_GROUP_ID)).assertEqual('one');

                // 反过来：connections.json 坏 + groups.json 里没有 legacy 段，也只是没有索引，
                // 不能把分组一起带崩（两份解析彼此独立）。
                await writeTextFile('{"groups":[{"id":"default","name":"Default","connections":[]},'
                    + '{"id":"broken-it","name":"Broken It","connections":[]}]}', configPath(GROUPS_FILE));
                await ConfigManager.reloadConfigurations();
                expect(ConfigManager.allGroups.get('broken-it')?.name).assertEqual('Broken It');
                // 没有索引来源就是没有：上一半里读到的那条 id 这次取不到（ConfigManager 不交
                // allConnections 这个 Map，所以只能按 id 点名）。
                expect(ConfigManager.getConnection('one')).assertUndefined();
                done();
            });

        // -------------------------------------------------------- 冷启动回写的两条守卫（IIngestFlags）

        it('skips_the_index_rewrite_when_there_is_nothing_to_migrate', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                // 正常使用中的冷启动：两份索引都在、都是新格式、legacy 段没有可补的 id。
                // 这时 saveConfigurations 不该重写——每重写一次就多开一次 TRUNC 截断窗口，
                // 进程在窗口期被杀就留下一份坏文件（"偶尔启动配置列表为空"的来源）。
                // 判"没重写"用**渲染器写不出来的标记键**：两份记录的 doSerialize 都只写自己
                // 认识的键，文件被重写一遍标记就消失，比 mtime（秒级精度）稳。
                await writeTextFile('{"marker":"cm-it-untouched","groups":[{"id":"default",'
                    + '"name":"Default","connections":["cm-it-keep"]},'
                    + '{"id":"subscription","name":"Subscription","connections":[]}]}', configPath(GROUPS_FILE));
                await writeTextFile('{"marker":"cm-it-untouched","connections":[{"id":"cm-it-keep",'
                    + '"name":"cm-it-kept","metadata":{}}]}', configPath(CONNECTIONS_INDEX_FILE));
                await ConfigManager.reloadConfigurations();
                expect(ConfigManager.getConnection('cm-it-keep')?.name).assertEqual('cm-it-kept');

                expect(await ConfigManager.saveConfigurations()).assertTrue();
                // 标记按夹具里的紧凑写法判（渲染器写出来的是 2 空格缩进的 '"marker": ...'，
                // 两者不可能同时出现——这一句钉的正是"文件没被重写"）。
                expect((await readConfigText(GROUPS_FILE)).includes('"marker":"cm-it-untouched"'))
                    .assertTrue();
                expect((await readConfigText(CONNECTIONS_INDEX_FILE)).includes('"marker":"cm-it-untouched"'))
                    .assertTrue();
                // 跳过的是写盘，不是数据：内存里这一轮读到的东西照常都在。
                expect(memberIds(DEFAULT_GROUP_ID)).assertEqual('cm-it-keep');
                done();
            });

        it('keeps_an_unreadable_groups_json_instead_of_overwriting_it_with_an_empty_config',
            TestType.FUNCTION, async (done: Function): Promise<void> => {
                // "整份被吞成空"的现场：groups.json 有正文但解不开、connections.json 没有，
                // 内存里只剩补种的兜底组。这时回写等于用空配置盖掉磁盘上那份坏文件
                // （它可能只是坏了一小段），所以守卫要跳过并 Error 落日志。
                await writeTextFile('{ oops', configPath(GROUPS_FILE));
                await ConfigManager.reloadConfigurations();
                // 内存里只剩补种的兜底组（ConfigManager 不交 allConnections 这个 Map，
                // "没有连接"按组为空 + 没有任何索引来源来表达，与上面那条用例同一手法）。
                expect(Array.from(ConfigManager.allGroups.keys()).join(','))
                    .assertEqual(`${DEFAULT_GROUP_ID},${SUBSCRIPTION_GROUP_ID}`);

                expect(await ConfigManager.saveConfigurations()).assertTrue();
                // 两份都没被动过：坏文件留在原地（留给人救），也没有凭空多出一份空索引。
                expect(await readConfigText(GROUPS_FILE)).assertEqual('{ oops');
                expect(fileExists(CONNECTIONS_INDEX_FILE)).assertFalse();
                done();
            });

        it('still_rewrites_when_the_memory_is_not_empty_despite_an_unreadable_index',
            TestType.FUNCTION, async (done: Function): Promise<void> => {
                // 守卫的另一半：索引坏了一份但另一份把数据撑住了（内存里有连接）——
                // 这不是"拿空盖好"，照常回写，坏的那份被内存里的完整内容修复。
                await writeTextFile('{ oops', configPath(GROUPS_FILE));
                await writeTextFile('{"marker":"cm-it-repaired","connections":[{"id":"cm-it-kept",'
                    + '"name":"cm-it-kept","metadata":{}}]}', configPath(CONNECTIONS_INDEX_FILE));
                await ConfigManager.reloadConfigurations();
                expect(ConfigManager.getConnection('cm-it-kept') !== undefined).assertTrue();

                expect(await ConfigManager.saveConfigurations()).assertTrue();
                // groups.json 被重写成渲染形状：标记消失、groups 段在（兜底组 + 原样的组）。
                const groupsText = await readConfigText(GROUPS_FILE);
                expect(groupsText.includes('"marker"')).assertFalse();
                expect(groupsText.includes(`"${DEFAULT_GROUP_ID}"`)).assertTrue();
                expect(groupsText.includes(`"${SUBSCRIPTION_GROUP_ID}"`)).assertTrue();
                // connections.json 也一起重写（两份索引必须同批写）。
                expect((await readConfigText(CONNECTIONS_INDEX_FILE)).includes('"cm-it-kept"')).assertTrue();
                done();
            });

        it('writes_a_picker_uri_shape_path_with_the_direct_write_branch', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                // picker URI（DocumentViewPicker.save() 给的 file://docs/... 这一形状）上
                // rename 与 .tmp 兄弟文件都没有承诺，writeTextFile 对含 :// 的路径退回直写
                // （理由写在它的注释里）。这里用 'file://' + 沙箱绝对路径造一个真 URI：
                // 实测 fs 认这个形状，而且 **:// 出现在沙箱路径中间是不认的**（13900020），
                // 所以夹具不能写成 'cm-it-uri://probe.json' 那种。
                // 判别器：把 **目录** 摆在 .tmp 该在的位置上（URI + '.tmp' 指到同一个兄弟文件）
                // ——原子分支打开它必失败（对目录 open WRITE_ONLY 抛），所以"写成功"只能是
                // 走了直写分支；旁边一条同形状、不带 :// 的对照证明判别器本身有效。
                ensureDir(configPath('cm-it-uri-probe.json.tmp'));
                expect(await writeTextFile('cm-it-uri-body', 'file://' + configPath('cm-it-uri-probe.json')))
                    .assertTrue();
                expect(await readConfigText('cm-it-uri-probe.json')).assertEqual('cm-it-uri-body');

                // 对照：同样的"目录挡住 .tmp"，不带 :// → 原子分支 → 失败只回布尔。
                ensureDir(configPath('cm-it-plain.json.tmp'));
                expect(await writeTextFile('cm-it-plain-body', configPath('cm-it-plain.json')))
                    .assertFalse();
                done();
            });

        // -------------------------------------------------------- 写盘：先删后写的结果

        it('writes_the_connection_body_before_the_index', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                await ConfigManager.addConnectionToGroup(NODE_NAME, DEFAULT_GROUP_ID,
                    connectionRoot('a.example'));
                const connId = memberIds(DEFAULT_GROUP_ID).split(',')[0];
                expect(connId.length > 0).assertTrue();

                // 索引写成功的时候它指向的正文必须已经在磁盘上（写计划里正文排在前面）。
                // 拆出 connections.json 之后这条写序变成三段：正文 → connections.json → groups.json，
                // 两份索引里 groups.json 是引用方（它按成员 id 指着索引），所以它永远最后写。
                expect(fileExists(connectionConfigPath(connId))).assertTrue();
                expect(fileExists(CONNECTIONS_INDEX_FILE)).assertTrue();
                const groupsText = await readConfigText(GROUPS_FILE);
                expect(groupsText.includes(`"${connId}"`)).assertTrue();
                const indexText = await readConfigText(CONNECTIONS_INDEX_FILE);
                expect(indexText.includes(`"id": "${connId}"`)).assertTrue();
                expect(indexText.includes(`"${NODE_NAME}"`)).assertTrue();
                // 归属只有一处判据：从连接能找回它所在的组。
                expect(ConfigManager.getGroupOfConnection(connId)?.id).assertEqual(DEFAULT_GROUP_ID);

                // 备份侧按同一批路径词汇读：任何一条 issue 都是"两处不同源"的证据。
                // 从这一版起 groups.json 里没有索引了，所以这三条只有在"备份把 connections.json 收走并
                // 当作索引的第一来源"时才成立：漏收就是 unknown_connection（组引用了一条索引里没有的 id）
                // 加 orphan_connection_config（正文没人引用），下面那条正向断言也会是空的。
                const collected = await readConfigSnapshot(configDir);
                let indexReachedBackup = false;
                for (const connection of collected.snapshot.connections) {
                    if (connection.id === connId) {
                        indexReachedBackup = true;
                    }
                }
                expect(indexReachedBackup).assertTrue();
                expect(hasIssueCode(collected.issues, BackupIssueCode.UnknownConnection)).assertFalse();
                expect(hasIssueCode(collected.issues, BackupIssueCode.MissingConnectionConfig)).assertFalse();
                expect(hasIssueCode(collected.issues, BackupIssueCode.OrphanConnectionConfig)).assertFalse();
                done();
            });

        it('a_failed_delete_does_not_turn_the_result_false', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                await ConfigManager.addConnectionToGroup(NODE_NAME, DEFAULT_GROUP_ID,
                    connectionRoot('b.example'));
                const connId = memberIds(DEFAULT_GROUP_ID).split(',')[0];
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
                expect(memberIds(DEFAULT_GROUP_ID)).assertEqual('');
                expect((await readConfigText(GROUPS_FILE)).includes(`"${connId}"`)).assertFalse();
                // 索引那份也一样：删掉的连接不能只从 groups.json 里消失。
                expect((await readConfigText(CONNECTIONS_INDEX_FILE)).includes(`"id": "${connId}"`)).assertFalse();
                expect(ConfigManager.getConnection(connId)).assertUndefined();
                done();
            });

        it('refuses_a_write_without_rolling_back_the_memory', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                await pointAtAnUnwritableDir();

                const created: IGroupCreateResult = await ConfigManager.createGroup(GROUP_A);
                // 布尔只表示"落盘成功吗"，不表示"内存改没改"——这两件事在这里就是分开的。
                expect(created.id.length > 0).assertTrue();
                expect(created.persisted).assertFalse();
                expect(groupById(created.id) !== undefined).assertTrue();
                expect(existsAt(scratchDir + '/blocked/config/' + GROUPS_FILE)).assertFalse();

                await resetConfigDir();
                expect(groupById(created.id)).assertUndefined();
                done();
            });

        it('removes_only_the_files_that_have_no_other_reference', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                const groupA = await ConfigManager.createGroup(GROUP_A);
                const groupB = await ConfigManager.createGroup(GROUP_B);
                await ConfigManager.addConnectionToGroup(NODE_NAME, groupA.id, connectionRoot('c.example'));
                const connId = memberIds(groupA.id).split(',')[0];
                expect(fileExists(connectionConfigPath(connId))).assertTrue();

                // 移过去之后 GROUP_A 就不再是它的最后一个引用。
                expect(await ConfigManager.moveConnection(connId, groupB.id)).assertTrue();
                const removedFirst = await ConfigManager.removeGroup(groupA.id);
                expect(removedFirst.ok).assertTrue();
                expect(removedFirst.removedConnections.length).assertEqual(0);
                expect(fileExists(connectionConfigPath(connId))).assertTrue();

                const removedSecond = await ConfigManager.removeGroup(groupB.id);
                expect(removedSecond.removedConnections.join(',')).assertEqual(connId);
                expect(fileExists(connectionConfigPath(connId))).assertFalse();
                // 索引里的这条也一起没了：删组不是只删文件。
                expect(memberIds(groupB.id)).assertEqual('');
                expect(ConfigManager.getConnection(connId)).assertUndefined();
                done();
            });

        // -------------------------------------------------------- 通知：两条时序

        it('notifies_on_reload_and_on_mutations_but_never_on_a_bare_load', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                // 界面（Home / 分组页 / 详情页）的派生视图只靠 notifyChanged 重建：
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

        it('imports_once_and_keeps_the_connection_ids_stable', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                const groupA = await ConfigManager.createGroup(GROUP_A);
                expect(await ConfigManager.setGroupSubscription(groupA.id, 'https://example.test/sub'))
                    .assertTrue();

                const entries: IImportedConnection[] = [
                    { name: 'cm-it-x', content: connectionRoot('x.example') },
                    { name: 'cm-it-y', content: connectionRoot('y.example') }
                ];
                const first = await ConfigManager.importConnections(entries, groupA.id);
                expect(first.created).assertEqual(2);
                expect(first.updated).assertEqual(0);
                expect(first.skipped).assertEqual(0);

                const ids = memberIds(groupA.id).split(',');
                for (const id of ids) {
                    expect(fileExists(connectionConfigPath(id))).assertTrue();
                }

                // 第二次覆盖写：同一身份（端点 + uuid）命中的是原来那条，不新开。
                // 这里刻意连名字一起换：订阅源改名是常态，落盘侧要看到的是"还是那两个 id、
                // connections/ 里没有多出第三份正文"。正文按序 await 落盘，
                // 所以不用 reload 就能验磁盘结果（§8 那条竞态）。
                const renamed: IImportedConnection[] = [
                    { name: 'cm-it-x-renamed', content: connectionRoot('x.example') },
                    { name: 'cm-it-y-renamed', content: connectionRoot('y.example') }
                ];
                const second = await ConfigManager.importConnections(renamed, groupA.id);
                expect(second.created).assertEqual(0);
                expect(second.updated).assertEqual(2);
                expect(memberIds(groupA.id)).assertEqual(ids.join(','));
                expect((await fs.listFile(configDir + '/' + CONNECTIONS_DIR)).length).assertEqual(2);
                expect(fileExists(connectionConfigPath(ids[0]))).assertTrue();
                expect(ConfigManager.getConnection(ids[0])?.name).assertEqual('cm-it-x-renamed');

                // 时间戳归 ConfigManager 取（model 不碰时钟）：它必须真的落到 groups.json 里。
                const stamped = groupById(groupA.id);
                expect(stamped !== undefined).assertTrue();
                if (stamped !== undefined) {
                    expect(stamped.subscription.updatedAt > 0).assertTrue();
                    expect((await readConfigText(GROUPS_FILE)).includes('"updatedAt": ')).assertTrue();
                }
                done();
            });

        // -------------------------------------------------------- 族属缓存：只在进程内，不落盘

        it('labels_the_family_from_the_body_it_just_wrote', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                // 三条写入路径都把正文顺手算进缓存，不删条目——正文就在手上，删了就等于下一次白读一遍盘。
                // 所以这一段一次 ensureFamilies 都不需要，界面按配置变更刷新完就能直接取值。
                const groupA = await ConfigManager.createGroup(GROUP_A);
                await ConfigManager.addConnectionToGroup(NODE_NAME, groupA.id, connectionRoot('1.2.3.4'));
                await ConfigManager.addConnectionToGroup(NODE_NAME, groupA.id, connectionRoot('2001:db8::1'));
                const ids = memberIds(groupA.id).split(',');
                expect(ids.length).assertEqual(2);
                expect(ConfigManager.familyOf(ids[0])).assertEqual('IPv4');
                expect(ConfigManager.familyOf(ids[1])).assertEqual('IPv6');

                // 改正文之后拿到的就是新值：这正是"不重读也能对"的证据。
                expect(await ConfigManager.updateConnectionContent(ids[0], connectionRoot('2001:db8::1')))
                    .assertTrue();
                expect(ConfigManager.familyOf(ids[0])).assertEqual('IPv6');

                // 批量导入是逐条按写计划里的正文算的（id 从路径反推，不去猜哪条 entry 落到哪个 id）。
                const entries: IImportedConnection[] = [{ name: 'cm-it-imported', content: connectionRoot('9.9.9.9') }];
                const summary = await ConfigManager.importConnections(entries, groupA.id);
                expect(summary.created).assertEqual(1);
                const imported = memberIds(groupA.id).split(',')[2];
                expect(ConfigManager.familyOf(imported)).assertEqual('IPv4');
                done();
            });

        it('reads_each_body_once_and_then_answers_from_the_cache', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                // 冷缓存靠 reloadConfigurations 造成：磁盘重新成为准，缓存整片清空。
                // 这里刻意不靠"新写的连接"来测回填，否则分不清是写入路径填的还是读盘填的。
                const groupA = await ConfigManager.createGroup(GROUP_A);
                await ConfigManager.addConnectionToGroup(NODE_NAME, groupA.id, connectionRoot('1.2.3.4'));
                await ConfigManager.addConnectionToGroup('cm-it-domain', groupA.id, connectionRoot('solo.example'));
                const ids = memberIds(groupA.id).split(',');
                await ConfigManager.reloadConfigurations();
                // 清空的可观测面就是这一句：原本标得出族属的那条现在没有值了。
                // （列表上看到的仍然是旧标记，因为行实例上那份还没被丢掉——那是界面自己的事，
                // 也是"取完值再整片换新"这一句的全部含义；这里只钉缓存。）
                expect(ConfigManager.familyOf(ids[0]).length).assertEqual(0);

                // ensureFamilies 只负责把取值备好，不回报变化——"哪一行要重画"由界面拿它显示的旧值
                // 与 familyOf() 比出来。所以这里的断言全是取值结果，不是返回的列表。
                await ConfigManager.ensureFamilies(ids);
                expect(ConfigManager.familyOf(ids[0])).assertEqual('IPv4');
                // 域名节点标不出族属，但同样要被缓存成空串：不缓存就是每次配置变更都重读它的正文。
                expect(ConfigManager.familyOf(ids[1])).assertEqual('');

                // "不重读"的证据：把已经缓存过的那条的正文改到磁盘上，值不跟着变——缓存不会为同一条
                // 连接开第二次口（再调一次 ensureFamilies 也一样）。要读到新值只有重载这一条路。
                await writeTextFile(JSON.stringify(connectionRoot('2001:db8::1')),
                    configPath(connectionConfigPath(ids[1])));
                await ConfigManager.ensureFamilies(ids);
                expect(ConfigManager.familyOf(ids[1])).assertEqual('');

                // 重载之后每一条都按磁盘上的正文重算一遍。
                await ConfigManager.reloadConfigurations();
                expect(ConfigManager.familyOf(ids[1]).length).assertEqual(0);
                await ConfigManager.ensureFamilies(ids);
                expect(ConfigManager.familyOf(ids[0])).assertEqual('IPv4');
                expect(ConfigManager.familyOf(ids[1])).assertEqual('IPv6');
                done();
            });

        it('caches_an_unreadable_body_as_an_empty_value_and_never_reads_it_again', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                // 真机上会出现的形状：groups.json 引用了一个不存在、或被人改坏读不出的正文
                // （第 8 节：写失败只记日志，所以索引完全可能指向一个没有的文件）。这种条目也缓存空串，
                // 否则它每次配置变更都要重读一遍——而重读出来的还是"读不出"。
                const groupA = await ConfigManager.createGroup(GROUP_A);
                await ConfigManager.addConnectionToGroup(NODE_NAME, groupA.id, connectionRoot('1.2.3.4'));
                const connId = memberIds(groupA.id).split(',')[0];
                expect(ConfigManager.familyOf(connId)).assertEqual('IPv4');

                try {
                    await fs.unlink(configPath(connectionConfigPath(connId)));
                } catch (error) {
                    expect().assertFail();
                }
                await ConfigManager.reloadConfigurations();
                await ConfigManager.ensureFamilies([connId]);
                expect(ConfigManager.familyOf(connId).length).assertEqual(0);

                // 把正文放回磁盘（换一个族属）但不重载：值不变，钉的就是"不再为同一条开第二次口"。
                await writeTextFile(JSON.stringify(connectionRoot('2001:db8::1')),
                    configPath(connectionConfigPath(connId)));
                await ConfigManager.ensureFamilies([connId]);
                expect(ConfigManager.familyOf(connId)).assertEqual('');

                // 同时它只是缓存，不是"这条永远标不出"：重载之后按磁盘上的正文算出 IPv6。
                await ConfigManager.reloadConfigurations();
                await ConfigManager.ensureFamilies([connId]);
                expect(ConfigManager.familyOf(connId)).assertEqual('IPv6');
                done();
            });

        it('follows_the_new_body_when_an_import_reuses_an_existing_connection', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                // 这条就是那个缺陷在 core 侧的可观测面：订阅更新复用既有 id、把 address 从 IPv4 换成
                // IPv6，缓存必须跟着新正文走——界面上那一行显示的还是旧的那一族，只能靠取到的新值改它。
                // 换了 address 时身份那一级必然不中（address 就是身份键的一段），命中走的是名字这一级：
                // 两条都算"复用同一条连接、正文换了"，缓存要处理的是后者这件事本身。
                const groupA = await ConfigManager.createGroup(GROUP_A);
                expect(await ConfigManager.setGroupSubscription(groupA.id, 'https://example.test/sub'))
                    .assertTrue();
                await ConfigManager.addConnectionToGroup(NODE_NAME, groupA.id, connectionRoot('1.2.3.4'));
                const connId = memberIds(groupA.id).split(',')[0];
                expect(ConfigManager.familyOf(connId)).assertEqual('IPv4');

                const entries: IImportedConnection[] = [{ name: NODE_NAME, content: connectionRoot('2001:db8::1') }];
                const summary = await ConfigManager.importConnections(entries, groupA.id);
                expect(summary.updated).assertEqual(1);
                expect(summary.created).assertEqual(0);
                // 还是那一个 id（没新开一条），值就是新正文的那一族，一次 ensureFamilies 都不需要。
                expect(memberIds(groupA.id)).assertEqual(connId);
                expect(ConfigManager.familyOf(connId)).assertEqual('IPv6');
                done();
            });

        it('drops_the_family_entry_with_the_connection_body', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                // 正文没了，条目也必须没：留着会把一条已经不存在的连接标在界面上。
                await ConfigManager.addConnectionToGroup(NODE_NAME, DEFAULT_GROUP_ID, connectionRoot('1.2.3.4'));
                const dropped = memberIds(DEFAULT_GROUP_ID).split(',')[0];
                expect(ConfigManager.familyOf(dropped)).assertEqual('IPv4');
                expect(await ConfigManager.removeConnection(dropped)).assertTrue();
                expect(ConfigManager.familyOf(dropped)).assertEqual('');

                // 删组只清"这个组是它最后一个引用"的那几条。被别的组还引用的连接正文还在盘上，
                // 缓存留着既正确也省一次读盘——形状与 removes_only_the_files_that_have_no_other_reference 一致。
                const groupA = await ConfigManager.createGroup(GROUP_A);
                const groupB = await ConfigManager.createGroup(GROUP_B);
                await ConfigManager.addConnectionToGroup(NODE_NAME, groupA.id, connectionRoot('5.6.7.8'));
                await ConfigManager.addConnectionToGroup('cm-it-own', groupA.id, connectionRoot('9.9.9.9'));
                const moved = memberIds(groupA.id).split(',')[0];
                const onlyHere = memberIds(groupA.id).split(',')[1];
                expect(await ConfigManager.moveConnection(moved, groupB.id)).assertTrue();

                const removed = await ConfigManager.removeGroup(groupA.id);
                expect(removed.removedConnections.join(',')).assertEqual(onlyHere);
                expect(ConfigManager.familyOf(onlyHere)).assertEqual('');
                expect(ConfigManager.familyOf(moved)).assertEqual('IPv4');
                done();
            });

        // -------------------------------------------------------- 改名与改正文的落盘

        it('writes_a_rename_and_a_content_update_back_to_the_same_files', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                const groupA = await ConfigManager.createGroup(GROUP_A);
                await ConfigManager.addConnectionToGroup(NODE_NAME, groupA.id, connectionRoot('f.example'));
                const connId = memberIds(groupA.id).split(',')[0];

                expect(await ConfigManager.renameConnection(connId, 'cm-it-node-renamed')).assertTrue();
                expect(await ConfigManager.renameGroup(groupA.id, 'cm-it-a-renamed')).assertTrue();
                // 拆文件之后"名字存在哪一份"是分开的：连接名在 connections.json，组名在 groups.json。
                // 这两句各自钉住自己那一份——改连接名不该去动 groups.json，反之也一样。
                const groupsText = await readConfigText(GROUPS_FILE);
                const indexText = await readConfigText(CONNECTIONS_INDEX_FILE);
                expect(indexText.includes('"name": "cm-it-node-renamed"')).assertTrue();
                expect(indexText.includes(`"id": "${connId}"`)).assertTrue();
                expect(groupsText.includes('"cm-it-a-renamed"')).assertTrue();
                expect(groupsText.includes('"cm-it-node-renamed"')).assertFalse();
                expect(groupsText.includes(`"id": "${connId}"`)).assertFalse();
                expect(ConfigManager.getConnection(connId)?.name).assertEqual('cm-it-node-renamed');

                // 改正文只重写那一个文件：id 与两份索引都不该动（订阅更新靠的就是这条不变量）。
                const groupsBefore = await readConfigText(GROUPS_FILE);
                const indexBefore = await readConfigText(CONNECTIONS_INDEX_FILE);
                expect(await ConfigManager.updateConnectionContent(connId, connectionRoot('g.example')))
                    .assertTrue();
                expect(await readConfigText(GROUPS_FILE)).assertEqual(groupsBefore);
                expect(await readConfigText(CONNECTIONS_INDEX_FILE)).assertEqual(indexBefore);
                const loaded = await ConfigManager.loadConnectionFromFile(connId);
                expect(loaded !== undefined).assertTrue();
                if (loaded !== undefined) {
                    const settings = (loaded.outbounds as Outbound[])[0].settings as Record<string, Object>;
                    expect(settings['address']).assertEqual('g.example');
                }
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
                await ConfigManager.addConnectionToGroup(NODE_NAME, DEFAULT_GROUP_ID,
                    connectionRoot('d.example'));
                const connId = memberIds(DEFAULT_GROUP_ID).split(',')[0];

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
