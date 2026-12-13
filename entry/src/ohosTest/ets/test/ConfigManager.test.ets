// SPDX-License-Identifier: GPL-3.0-or-later

/**
 * 配置落盘层（core/config/ConfigManager.ets）的真机（Instrument）用例。
 *
 * 这一层的契约只有碰文件才成立：先删后写、写失败只回布尔、删除失败不影响布尔、
 * loadConfigurations 不通知而 reloadConfigurations 通知、settings.json（`wireguard` + `startup` 两段）
 * 只在写成功之后才推进内存、存一段不许抹掉另一段、以及任何一次改动落到磁盘之后不留
 * "索引指向不存在的正文"或"正文不被任何索引引用"。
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
import { DEFAULT_GROUP_ID, IGroup, IImportedConnection, SUBSCRIPTION_GROUP_ID,
    SubscriptionType } from '../../../main/ets/core/config/ConfigRecords';
import { StartupSettings } from '../../../main/ets/core/config/StartupSettings';
import { WireGuardSettings } from '../../../main/ets/core/config/WgSettings';
import { AutoConnectPolicy, LaunchMode, StartupModePreference } from '../../../main/ets/core/vpnlaunch/LaunchModel';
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

        it('migrates_a_flat_settings_json_on_cold_start', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                // settings.json 老形状（顶层直接是那七个字段、没有 wireguard 这个键）→ 新形状。
                // 与 groups.json 那段 legacy 索引同一条手法：没有独立的迁移器，
                // 冷启动的 load → save 这两步就是执行点（IIngestFlags.settingsShapeOutdated）。
                //
                // **夹具刻意让两份索引都不需要迁移**（都是新形状、没有 legacy 段、两个兜底组都在），
                // 所以这一次回写只可能由 settingsShapeOutdated 触发——两份索引上的标记还在，
                // 那正是"只改该改的那一份"的证据。少了这个隔离，下面任何一句都会被
                // "索引本来就要重写"糊过去。
                await writeTextFile('{"marker":"cm-it-flat","privateKey":"cm-it-wg",'
                    + '"peerPublicKey":"cm-it-pub","peerEndpoint":"wg.example:51820",'
                    + '"localIp":"192.168.160.3","mtu":1350,"keepaliveInterval":30,'
                    + '"routes":["100.64.0.0/10","192.168.160.0/24"]}', configPath(SETTINGS_FILE));
                await writeTextFile('{"marker":"cm-it-untouched","groups":[{"id":"default",'
                    + '"name":"Default","connections":[]},'
                    + '{"id":"subscription","name":"Subscription","connections":[]}]}', configPath(GROUPS_FILE));
                await writeTextFile('{"marker":"cm-it-untouched","connections":[]}',
                    configPath(CONNECTIONS_INDEX_FILE));
                await ConfigManager.reloadConfigurations();

                // 读侧：老形状照样读得出来（回退通道），七个字段一个不丢。
                expect(ConfigManager.wireGuard.privateKey).assertEqual('cm-it-wg');
                expect(ConfigManager.wireGuard.mtu).assertEqual(1350);
                expect(ConfigManager.wireGuard.keepaliveInterval).assertEqual(30);
                expect(ConfigManager.wireGuard.routes.join(',')).assertEqual('100.64.0.0/10,192.168.160.0/24');
                // 没有 startup 那一段就是内置默认值，不是错误。
                expect(ConfigManager.startup.autoConnect).assertEqual(AutoConnectPolicy.None);
                expect(ConfigManager.startup.lastConnectionId).assertEqual('');

                expect(await ConfigManager.saveConfigurations()).assertTrue();
                const text = await readConfigText(SETTINGS_FILE);
                // 写出去的是新形状：两段都在，而且**内容是从老文件搬过来的**，不是默认值。
                expect(text.includes('"marker"')).assertFalse();
                expect(text.includes('\n  "wireguard": {')).assertTrue();
                expect(text.includes('\n  "startup": {')).assertTrue();
                expect(text.includes('"privateKey": "cm-it-wg"')).assertTrue();
                expect(text.includes('"peerPublicKey": "cm-it-pub"')).assertTrue();
                expect(text.includes('"peerEndpoint": "wg.example:51820"')).assertTrue();
                expect(text.includes('"localIp": "192.168.160.3"')).assertTrue();
                expect(text.includes('"mtu": 1350')).assertTrue();
                expect(text.includes('"keepaliveInterval": 30')).assertTrue();
                expect(text.includes('"100.64.0.0/10"')).assertTrue();
                expect(text.includes('"192.168.160.0/24"')).assertTrue();
                // startup 那一段是新加的，写出来的是默认值——"没有上次"必须写成明确的空值。
                expect(text.includes('"lastConnectionId": ""')).assertTrue();
                expect(text.includes('"lastMode": ""')).assertTrue();
                // 只动了该动的那一份：两份索引没被拖进这一次写。
                expect((await readConfigText(GROUPS_FILE)).includes('"marker":"cm-it-untouched"')).assertTrue();
                expect((await readConfigText(CONNECTIONS_INDEX_FILE)).includes('"marker":"cm-it-untouched"'))
                    .assertTrue();

                // 换一次进程读回来还是同一份：迁移只改形状，不改语义。
                await ConfigManager.reloadConfigurations();
                expect(ConfigManager.wireGuard.privateKey).assertEqual('cm-it-wg');
                expect(ConfigManager.wireGuard.peerEndpoint).assertEqual('wg.example:51820');
                expect(ConfigManager.wireGuard.mtu).assertEqual(1350);
                expect(ConfigManager.wireGuard.routes.length).assertEqual(2);
                done();
            });

        it('leaves_a_new_shape_settings_json_untouched', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                // 守卫的另一半：三份文件都已经是新形状时，saveConfigurations 一个字节都不写。
                // 这一条与 migrates_a_flat_settings_json 合起来才成立——只钉前者挡不住
                // "settingsShapeOutdated 写反了，每次启动都重写"（那等于把截断窗口从
                // "迁移那一次"退回"每次启动"，正是这两条守卫本来要省掉的东西）。
                await writeTextFile('{"marker":"cm-it-untouched","wireguard":{"privateKey":"cm-it-wg",'
                    + '"mtu":1350,"routes":["100.64.0.0/10"]},'
                    + '"startup":{"autoConnect":"last","fixedConnectionId":"cm-it-fixed",'
                    + '"mode":"wgOnly","lastConnectionId":"cm-it-a","lastMode":"full"}}',
                    configPath(SETTINGS_FILE));
                await writeTextFile('{"marker":"cm-it-untouched","groups":[{"id":"default",'
                    + '"name":"Default","connections":["cm-it-keep"]},'
                    + '{"id":"subscription","name":"Subscription","connections":[]}]}', configPath(GROUPS_FILE));
                await writeTextFile('{"marker":"cm-it-untouched","connections":[{"id":"cm-it-keep",'
                    + '"name":"cm-it-kept","metadata":{}}]}', configPath(CONNECTIONS_INDEX_FILE));
                await ConfigManager.reloadConfigurations();
                expect(ConfigManager.wireGuard.mtu).assertEqual(1350);
                expect(ConfigManager.startup.lastConnectionId).assertEqual('cm-it-a');

                expect(await ConfigManager.saveConfigurations()).assertTrue();
                // 三份的标记都还在：谁都没被重写（渲染器写不出 "marker" 这个键）。
                expect((await readConfigText(SETTINGS_FILE)).includes('"marker":"cm-it-untouched"'))
                    .assertTrue();
                expect((await readConfigText(GROUPS_FILE)).includes('"marker":"cm-it-untouched"')).assertTrue();
                expect((await readConfigText(CONNECTIONS_INDEX_FILE)).includes('"marker":"cm-it-untouched"'))
                    .assertTrue();
                done();
            });

        it('when_loaded_waits_for_a_load_that_is_still_running', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                // whenLoaded() 钉的是"**它不是空操作**"这一件事，而它的失败模式是全静默的：
                // 那个方法在"没有正在跑的 load"时立刻返回，所以它一旦退化成永远立刻返回，
                // 调用方（pages/Home.ets 的 aboutToAppear）读到的就是 ConfigModel 构造出来的
                // 默认值——自动连接从此永不生效、列表空白，而不抛、不报错、日志里没有一行不同。
                // 唯一的症状要用户自己发现，所以这里必须有一条用例挡住它。
                //
                // **顺序是关键**：先让内存停在"没有这条组"的状态，再把那份组写到磁盘上。
                // 反过来写（先摆文件再 reload 一次）会让夹具在读的时候就被吃进内存，
                // 于是"whenLoaded 之后读得到它"变成永远为真，这条用例就白写了。
                pointBackToConfigDir();
                await ConfigManager.reloadConfigurations();
                expect(groupById('cm-it-wl')).assertUndefined();

                // 磁盘上多一份组，内存里还没有。
                await writeTextFile('{"groups":[{"id":"default","name":"Default","connections":[]},'
                    + '{"id":"cm-it-wl","name":"Waited For It","connections":[]}]}', configPath(GROUPS_FILE));

                // **不 await**：这一句是整条用例的支点，await 了就等于替 whenLoaded 把活干了
                // （那它无论实现对不对都会绿）。它同步设好 ConfigManager 里那个"正在跑"的
                // promise——这正是 EntryAbility 那一侧必须遵守的不变量，理由写在
                // entryability/EntryAbility.ets 的注释与 ConfigManager.loadConfigurations 里。
                void ConfigManager.loadConfigurations();
                await ConfigManager.whenLoaded();

                // whenLoaded 回来之后，那次 load 的结果必须已经在内存里了。
                expect(ConfigManager.allGroups.size > 0).assertTrue();
                expect(groupById('cm-it-wl')?.name).assertEqual('Waited For It');

                // 再等一次必须幂等（已经跑完了就立刻返回）：Home 那一路是"aboutToAppear 开头
                // 等一次、autoConnectOnStartup 里再等一次"，两句都得成立。
                await ConfigManager.whenLoaded();
                expect(groupById('cm-it-wl')?.name).assertEqual('Waited For It');
                done();
                // 收尾不在这里做：本条只把单例指到 beforeEach 已经指好的那个沙箱目录，
                // 下一条的 resetConfigDir 会连目录带内存一起清掉，afterAll 再指回真实目录
                // 并 reload 一次（leaves_the_users_real_config_dir_untouched 钉的就是它）。
            });

        it('writes_a_picker_uri_shape_path_with_the_direct_write_branch', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                // picker URI（DocumentViewPicker.save() 给的 file://docs/... 这一形状）上
                // rename 与中间文件都没有承诺，writeTextFile 对含 :// 的路径退回直写
                // （理由写在它的注释里）。这里用 'file://' + 沙箱绝对路径造一个真 URI：
                // 实测 fs 认这个形状，而且 **:// 出现在沙箱路径中间是不认的**（13900020），
                // 所以夹具不能写成 'cm-it-uri://probe.json' 那种。
                //
                // **判别器现在只能算半个**，说清楚免得后人误读：中间文件名带序号之后
                // （`<目标>.tmp.<序号>`，见 ConfigCommon 的 nextTmpPath），"在 `<目标>.tmp`
                // 上摆一个目录"这个老陷阱**再也挡不住原子分支**——原子分支要开的是
                // `<目标>.tmp.<序号>`，那是一个没人占过的新名字。所以这一条真正钉住的是
                // 后面那句内容断言（直写把正文落在了目标上）；"如果分支选错会怎样"这件事
                // 不再由文件系统夹具保证。
                ensureDir(configPath('cm-it-uri-probe.json.tmp'));
                expect(await writeTextFile('cm-it-uri-body', 'file://' + configPath('cm-it-uri-probe.json')))
                    .assertTrue();
                expect(await readConfigText('cm-it-uri-probe.json')).assertEqual('cm-it-uri-body');

                // 对照：同一个函数、不带 :// → 走原子分支。中间名带序号之后没法再用
                // "目录挡住中间文件"那一招（见上），换成**挡 rename 那一步**：把目标本身
                // 摆成一个非空目录，tmp 写得出来、fsync 也过得去，只有 rename 到它上面会失败
                // （一个文件换名到一个非空目录上）。这一招与中间名的具体形状无关，所以序号
                // 再怎么变都成立。
                // 它钉的是"原子分支失败时只回布尔、不抛"；**不是**分支选择本身——直写分支
                // 在这种目标上同样会失败（对目录 open WRITE_ONLY 抛）。
                ensureDir(configPath('cm-it-plain.json'));
                expect(await writeTextFile('cm-it-plain-blocker', configPath('cm-it-plain.json/blocker')))
                    .assertTrue();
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

        it('keeps_the_subscription_type_on_disk_and_reads_it_back', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                // type 是订阅槽里持久的一个字段："写进去的读回来还在"只有磁盘这一层钉得住。
                // 本文件里只传两个实参的既有调用（imports_once 那条）钉的是另一半：默认参数下仍编译。
                const groupA = await ConfigManager.createGroup(GROUP_A);
                expect(await ConfigManager.setGroupSubscription(groupA.id, 'https://example.test/sub',
                    SubscriptionType.Plain)).assertTrue();
                expect((await readConfigText(GROUPS_FILE)).includes('"type": "plain"')).assertTrue();

                // 冷启动那条路（reload 会重新读盘）读回来必须还是同一个值——不是靠内存，是靠磁盘。
                await ConfigManager.reloadConfigurations();
                const stamped = groupById(groupA.id);
                expect(stamped !== undefined).assertTrue();
                if (stamped !== undefined) {
                    expect(stamped.subscription.type).assertEqual(SubscriptionType.Plain);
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

        it('persists_startup_settings_and_reads_them_back', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                const startup = new StartupSettings();
                startup.autoConnect = AutoConnectPolicy.Fixed;
                startup.fixedConnectionId = 'cm-it-fixed';
                startup.mode = StartupModePreference.WgOnly;

                expect(await ConfigManager.saveStartupSettings(startup)).assertTrue();
                const text = await readConfigText(SETTINGS_FILE);
                // 两段的形状与枚举的小写词汇：这是备份原样搬运、下次冷启动读回来的东西。
                expect(text.includes('\n  "wireguard": {\n')).assertTrue();
                expect(text.includes('"autoConnect": "fixed"')).assertTrue();
                expect(text.includes('"fixedConnectionId": "cm-it-fixed"')).assertTrue();
                expect(text.includes('"mode": "wgOnly"')).assertTrue();

                // 换一次进程（reload）读回来的必须是同一份：自动连接与"启动行为"的输入就是它。
                await ConfigManager.reloadConfigurations();
                expect(ConfigManager.startup.autoConnect).assertEqual(AutoConnectPolicy.Fixed);
                expect(ConfigManager.startup.fixedConnectionId).assertEqual('cm-it-fixed');
                expect(ConfigManager.startup.mode).assertEqual(StartupModePreference.WgOnly);
                expect(ConfigManager.startup.lastConnectionId).assertEqual('');
                done();
            });

        it('keeps_the_previous_startup_values_when_the_write_fails', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                const kept = new StartupSettings();
                kept.autoConnect = AutoConnectPolicy.Last;
                expect(await ConfigManager.saveStartupSettings(kept)).assertTrue();

                await pointAtAnUnwritableDir();
                const lost = new StartupSettings();
                lost.autoConnect = AutoConnectPolicy.Fixed;
                lost.fixedConnectionId = 'lost-me';
                expect(await ConfigManager.saveStartupSettings(lost)).assertFalse();
                // 与 wireGuard 那一段同一时序：渲染用的是传进来的那一份，内存里留的是旧值。
                expect(ConfigManager.startup.autoConnect).assertEqual(AutoConnectPolicy.Last);
                expect(ConfigManager.startup.fixedConnectionId).assertEqual('');

                pointBackToConfigDir();
                await ConfigManager.reloadConfigurations();
                expect(ConfigManager.startup.autoConnect).assertEqual(AutoConnectPolicy.Last);
                done();
            });

        it('saving_one_settings_section_does_not_erase_the_other', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                // settings.json 是一整份 TRUNC 重写，所以两个保存入口写的都是**整份记录**：
                // 只渲染自己那一段，另一段就会被抹成默认值。这条用例两个方向都钉。
                const wireGuard = new WireGuardSettings();
                wireGuard.privateKey = 'cm-it-wg';
                expect(await ConfigManager.saveWireGuardSettings(wireGuard)).assertTrue();
                const startup = new StartupSettings();
                startup.autoConnect = AutoConnectPolicy.Last;
                expect(await ConfigManager.saveStartupSettings(startup)).assertTrue();

                // 再存一次 wireguard：startup 那一段必须还在。
                const next = new WireGuardSettings();
                next.privateKey = 'cm-it-wg-2';
                expect(await ConfigManager.saveWireGuardSettings(next)).assertTrue();
                let text = await readConfigText(SETTINGS_FILE);
                expect(text.includes('"privateKey": "cm-it-wg-2"')).assertTrue();
                expect(text.includes('"autoConnect": "last"')).assertTrue();

                // 反方向同样成立：再存一次 startup，wireguard 那一段必须还在。
                const nextStartup = new StartupSettings();
                nextStartup.autoConnect = AutoConnectPolicy.Fixed;
                nextStartup.fixedConnectionId = 'cm-it-fixed';
                expect(await ConfigManager.saveStartupSettings(nextStartup)).assertTrue();
                text = await readConfigText(SETTINGS_FILE);
                expect(text.includes('"fixedConnectionId": "cm-it-fixed"')).assertTrue();
                expect(text.includes('"privateKey": "cm-it-wg-2"')).assertTrue();

                await ConfigManager.reloadConfigurations();
                expect(ConfigManager.wireGuard.privateKey).assertEqual('cm-it-wg-2');
                expect(ConfigManager.startup.fixedConnectionId).assertEqual('cm-it-fixed');
                done();
            });

        it('remembers_a_successful_launch_and_writes_only_when_it_changes', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                // rememberLastLaunch 由 VpnLauncher 在**启动成功之后**调用（语义照 Qv2ray 的
                // lastConnectedId：失败不推进）。每次重启 VPN 都会走一次，所以"值没变不写盘"
                // 是它的一半契约——settings.json 是一整份 TRUNC 重写，每次都是一个截断窗口。
                // 判"写没写"用**渲染器写不出来的标记键**（与 skips_the_index_rewrite 那条同一手法）：
                // 文件被重写一遍标记就消失，比 mtime（秒级精度）稳。
                await writeTextFile('{"marker":"cm-it-untouched","wireguard":{"privateKey":"cm-it-wg"},'
                    + '"startup":{"autoConnect":"last","lastConnectionId":"cm-it-a","lastMode":"wgOnly"}}',
                    configPath(SETTINGS_FILE));
                await ConfigManager.reloadConfigurations();
                expect(ConfigManager.startup.lastConnectionId).assertEqual('cm-it-a');
                expect(ConfigManager.startup.lastMode).assertEqual(LaunchMode.WgOnly);

                // 同一条连接、同一个模式：这一次调用什么都不该发生（连盘都不该开）。
                await ConfigManager.rememberLastLaunch('cm-it-a', LaunchMode.WgOnly);
                expect((await readConfigText(SETTINGS_FILE)).includes('"marker"')).assertTrue();

                // 换了连接：真的写盘，标记消失，而且另外几段一个字没动。
                await ConfigManager.rememberLastLaunch('cm-it-b', LaunchMode.WgOnly);
                const text = await readConfigText(SETTINGS_FILE);
                expect(text.includes('"marker"')).assertFalse();
                expect(text.includes('"lastConnectionId": "cm-it-b"')).assertTrue();
                expect(text.includes('"privateKey": "cm-it-wg"')).assertTrue();
                expect(text.includes('"autoConnect": "last"')).assertTrue();
                expect(ConfigManager.startup.lastConnectionId).assertEqual('cm-it-b');

                // 换了模式同样要写（"上次"必须是事实：连模式一起变才是新的一次启动）。
                await ConfigManager.rememberLastLaunch('cm-it-b', LaunchMode.FullVpn);
                const updated = await readConfigText(SETTINGS_FILE);
                expect(updated.includes('"lastConnectionId": "cm-it-b"')).assertTrue();
                expect(updated.includes('"lastMode": "full"')).assertTrue();

                // 落盘的结果换一次进程读回来还是同一份。
                await ConfigManager.reloadConfigurations();
                expect(ConfigManager.startup.lastConnectionId).assertEqual('cm-it-b');
                expect(ConfigManager.startup.lastMode).assertEqual(LaunchMode.FullVpn);
                done();
            });

        it('keeps_the_previous_last_launch_when_that_write_fails', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                // 写失败只落日志、不抛：VpnLauncher 在启动成功之后 await 它，抛出去就等于
                // "内核起来了、但记一笔失败让整条启动路径报错"。内存里留旧值（下次还会再记一次）。
                await ConfigManager.rememberLastLaunch('cm-it-a', LaunchMode.WgOnly);
                expect(ConfigManager.startup.lastConnectionId).assertEqual('cm-it-a');

                await pointAtAnUnwritableDir();
                await ConfigManager.rememberLastLaunch('cm-it-b', LaunchMode.FullVpn);
                expect(ConfigManager.startup.lastConnectionId).assertEqual('cm-it-a');
                expect(ConfigManager.startup.lastMode).assertEqual(LaunchMode.WgOnly);

                pointBackToConfigDir();
                await ConfigManager.reloadConfigurations();
                expect(ConfigManager.startup.lastConnectionId).assertEqual('cm-it-a');
                expect(ConfigManager.startup.lastMode).assertEqual(LaunchMode.WgOnly);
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
