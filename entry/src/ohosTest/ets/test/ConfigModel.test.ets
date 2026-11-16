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
 * 断言集中在最容易悄悄坏掉的东西上：磁盘格式（备份/还原按它读）、导入时"身份优先、名字其次"
 * 的匹配（同名但 IPv4/IPv6、uuid 不同就是两条节点），以及"改一个连接不许把索引写 N 遍"。
 * id 用确定序列，否则新建连接的 id 没法断言。
 */

import { describe, expect, it, TestType } from '@ohos/hypium';
import { connectionConfigPath, GROUPS_FILE, SETTINGS_FILE } from '../../../main/ets/core/backup/BackupModel';
import { ConfigRoot } from '../../../main/ets/core/config/Config';
import {
    ConfigIdGenerator,
    ConfigModel,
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
    SUBSCRIPTION_GROUP_ID
} from '../../../main/ets/core/config/ConfigRecords';
import { WireGuardSettings } from '../../../main/ets/core/config/WgSettings';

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

/** 建一个 fresh 模型：默认组 + 订阅组都在，连接索引为空。 */
function seededModel(): ConfigModel {
    const model = new ConfigModel(makeIdSequence());
    model.ingestRecords(undefined, undefined);
    return model;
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

function memberIds(model: ConfigModel, groupId: string): string {
    const group: IGroup | undefined = model.getGroup(groupId);
    return group === undefined ? '' : group.connections.join(',');
}

/** 某个连接在这次写计划里的正文；没有就返回空串，断言写成 includes 更好读。 */
function connectionText(changes: IConfigChanges, connId: string): string {
    const text = writeWith(changes, connectionConfigPath(connId));
    return text === undefined ? '' : text;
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
            expect(text.includes('"id": "c1"')).assertTrue();
            expect(text.includes('"name": "node-a"')).assertTrue();
            expect(text.includes('"metadata": {}')).assertTrue();
            // 连接正文走另一条：connections/<id>.json，与 BackupModel 同一个路径词汇。
            expect(writePaths(plan.changes)).assertEqual(`${connectionConfigPath('c1')},${GROUPS_FILE}`);
            const connectionText = writeWith(plan.changes, connectionConfigPath('c1'));
            expect(connectionText !== undefined && connectionText.includes('"address": "a.example"')).assertTrue();
        });

        it('reads_back_what_it_rendered', TestType.FUNCTION, (): void => {
            const first = seededModel();
            const added = first.planAddConnection('default', 'node-a', rootOf('vmess', 'a.example', 443));
            const groupsText = writeWith(added.changes, GROUPS_FILE);
            expect(groupsText !== undefined).assertTrue();
            if (groupsText === undefined) {
                return;
            }

            const second = new ConfigModel(makeIdSequence());
            second.ingestRecords(groupsText, undefined);
            expect(second.getConnection('c1')?.name).assertEqual('node-a');
            expect(memberIds(second, 'default')).assertEqual('c1');
            // 逐字往返：同一份数据再渲染一次必须还是那段文本，否则还原会越写越变。
            expect(second.renderGroupsRecord().content).assertEqual(groupsText);
        });

        it('keeps_builtin_wireguard_defaults_when_settings_are_unreadable', TestType.FUNCTION, (): void => {
            const model = seededModel();
            model.ingestRecords(undefined, 'not json');
            expect(model.wireGuard.mtu).assertEqual(1420);
            expect(model.wireGuard.privateKey).assertEqual('');

            // 渲染用的是传进去的那份，不是当前值：saveWireGuardSettings 只在写成功后才推进内存。
            const pending = new WireGuardSettings();
            pending.privateKey = 'pending';
            pending.mtu = 1280;
            const rendered = model.renderSettingsRecord(pending);
            expect(rendered.path).assertEqual(SETTINGS_FILE);
            expect(rendered.content.includes('"privateKey": "pending"')).assertTrue();
            expect(model.wireGuard.privateKey).assertEqual('');
            model.setWireGuard(pending);
            expect(model.wireGuard.mtu).assertEqual(1280);
        });

        it('reads_settings_json_into_the_wireguard_values', TestType.FUNCTION, (): void => {
            const model = new ConfigModel(makeIdSequence());
            model.ingestRecords(undefined, '{\n  "privateKey": "k",\n  "mtu": 1300,\n  "routes": ["100.64.0.0/10", ""]\n}');
            expect(model.wireGuard.privateKey).assertEqual('k');
            expect(model.wireGuard.mtu).assertEqual(1300);
            // 空串被 doFill 丢掉，这是既有行为，钉住它别在重构里漂走。
            expect(JSON.stringify(model.wireGuard.routes)).assertEqual('["100.64.0.0/10"]');
            const rendered = model.renderSettingsRecord(model.wireGuard);
            expect(rendered.path).assertEqual(SETTINGS_FILE);
            expect(rendered.content.startsWith('{\n  "privateKey": "k",')).assertTrue();
        });

        it('keeps_the_defaults_when_a_settings_value_has_the_wrong_type', TestType.FUNCTION, (): void => {
            // settings.json 是人也能改的文件。类型不对的字段保持原值而不是写成 undefined：
            // 那会顺着 IWgParams 流进 Generation，变成在 undefined 上取 .length 这种运行期错误。
            const model = new ConfigModel(makeIdSequence());
            model.ingestRecords(undefined, '{ "privateKey": 7, "peerPublicKey": null,'
                + ' "peerEndpoint": true, "localIp": [], "mtu": "1420", "keepaliveInterval": null }');
            expect(model.wireGuard.privateKey).assertEqual('');
            expect(model.wireGuard.peerPublicKey).assertEqual('');
            expect(model.wireGuard.peerEndpoint).assertEqual('');
            expect(model.wireGuard.localIp).assertEqual('');
            expect(model.wireGuard.mtu).assertEqual(1420);
            expect(model.wireGuard.keepaliveInterval).assertEqual(25);
        });

        it('drops_the_whole_settings_file_when_a_list_is_not_a_list', TestType.FUNCTION, (): void => {
            // routes 不是数组时，doFill 里那条 for..of 会抛；parseRecordText 把它当"这份正文读不出"，
            // 于是整份都不生效而不是留下半份（privateKey 也没进来）。这个语义要钉住：
            // 配置读盘只有"全有"和"全无"两种结果，没有中间态。
            const model = new ConfigModel(makeIdSequence());
            model.ingestRecords(undefined, '{ "privateKey": "k", "routes": 7 }');
            expect(model.wireGuard.privateKey).assertEqual('');
            expect(model.wireGuard.routes.length).assertEqual(0);
            expect(model.wireGuard.mtu).assertEqual(1420);
        });

        // ------------------------------------------------------------ 默认组与建组

        it('seeds_default_and_subscription_groups_only_once', TestType.FUNCTION, (): void => {
            const model = seededModel();
            model.ingestRecords(undefined, undefined);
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
            expect(plan.changes.writes.length).assertEqual(1);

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
            expect(writePaths(plan.changes)).assertEqual(`${connectionConfigPath('c1')},${GROUPS_FILE}`);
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
            // 顺序也要钉：连接正文在前，索引在后。
            expect(writePaths(plan.changes)).assertEqual(`${connectionConfigPath('c1')},${GROUPS_FILE}`);
        });

        it('writes_groups_json_once_per_import', TestType.FUNCTION, (): void => {
            const model = seededModel();
            const plan = model.planImport('subscription',
                [entryOf('n1', 'vmess', 'h1.example', 1), entryOf('n2', 'vmess', 'h2.example', 2),
                    entryOf('n3', 'vmess', 'h3.example', 3)], emptyContents(), FIXED_IMPORT_AT);
            expect(plan.summary.created).assertEqual(3);
            // 逐条调用做不到这件事：同一个 groups.json 只该写一次。
            const groupsWrites = plan.changes.writes.filter((write): boolean => write.path === GROUPS_FILE);
            expect(groupsWrites.length).assertEqual(1);
            expect(plan.changes.writes.length).assertEqual(4);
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

        // ------------------------------------------------------------ 族属标记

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
            // 所以这里缺什么都是同一个答案：空串（与 endpointKeyOf 那一条钉的是同一批形状）。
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
            model.ingestRecords('{"groups":[{"id":"default","name":"Default","connections":["shared"]},'
                + '{"id":"other","name":"Other","connections":["shared"]}],'
                + '"connections":[{"id":"shared","name":"s","metadata":{}}]}', undefined);
            expect(memberIds(model, 'default')).assertEqual('shared');
            expect(memberIds(model, 'other')).assertEqual('shared');

            const plan = model.planRemove('shared');
            expect(plan.ok).assertTrue();
            expect(memberIds(model, 'default')).assertEqual('');
            expect(memberIds(model, 'other')).assertEqual('');
            expect(model.getConnection('shared')).assertUndefined();
            expect(plan.changes.deletes.join(',')).assertEqual(`${connectionConfigPath('shared')}`);
            expect(plan.changes.writes.length).assertEqual(1);

            expect(model.planRemove('missing').ok).assertFalse();
        });

        it('moves_a_connection_into_the_target_group_only_once', TestType.FUNCTION, (): void => {
            const model = new ConfigModel(makeIdSequence());
            model.ingestRecords('{"groups":[{"id":"default","name":"Default","connections":["c"]},'
                + '{"id":"other","name":"Other","connections":[]}],'
                + '"connections":[{"id":"c","name":"n","metadata":{}}]}', undefined);

            const plan = model.planMove('c', 'other');
            expect(plan.ok).assertTrue();
            expect(memberIds(model, 'other')).assertEqual('c');
            expect(memberIds(model, 'default')).assertEqual('');
            // 正文不动，只重写索引。
            expect(writePaths(plan.changes)).assertEqual(`${GROUPS_FILE}`);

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
            expect(writePaths(renamed.changes)).assertEqual(`${GROUPS_FILE}`);

            expect(model.planRename('missing', 'x').ok).assertFalse();
        });

        it('plans_only_the_connection_file_for_a_content_update', TestType.FUNCTION, (): void => {
            const model = seededModel();
            model.planAddConnection('default', 'node-a', rootOf('vmess', 'a.example', 443));
            const plan = model.planUpdateContent('c1', rootOf('vless', 'b.example', 8443));
            expect(plan.ok).assertTrue();
            expect(writePaths(plan.changes)).assertEqual(`${connectionConfigPath('c1')}`);
            expect(model.planUpdateContent('missing', rootOf('vmess', 'h', 1)).ok).assertFalse();

            const unknownGroup = model.planAddConnection('no-such-group', 'x', rootOf('vmess', 'h', 1));
            expect(unknownGroup.ok).assertFalse();
            expect(unknownGroup.changes.writes.length).assertEqual(0);
        });

        it('clear_drops_everything_so_a_reload_cannot_merge_twice', TestType.FUNCTION, (): void => {
            const model = seededModel();
            model.planAddConnection('default', 'node-a', rootOf('vmess', 'a.example', 443));
            model.clear();
            expect(model.allConnections.size).assertEqual(0);
            expect(model.allGroups.size).assertEqual(0);
            model.ingestRecords(undefined, undefined);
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

            const text = first.renderGroupsRecord().content;
            expect(text.includes('"address": "https://example.test/sub?token=1"')).assertTrue();

            const second = new ConfigModel(makeIdSequence());
            second.ingestRecords(text, undefined);
            const restored = second.getGroup(created.id);
            expect(restored !== undefined).assertTrue();
            if (restored === undefined) {
                return;
            }
            expect(restored.name).assertEqual('Air Port');
            expect(restored.subscription.address).assertEqual('https://example.test/sub?token=1');
            // 再渲染一次必须逐字一致：读—写这条路上不许有信息在中间被丢掉。
            expect(second.renderGroupsRecord().content).assertEqual(text);
        });

        it('normalizes_a_half_written_subscription_to_none', TestType.FUNCTION, (): void => {
            // groups.json 是人也能改的文件。只有 updatedAt、或 address 是空白，都当"没有订阅"——
            // 留着的话"是不是订阅组"就有第二个判据，正是 Qv2ray 里 isSubscription 与 address 各自漂的坑。
            const model = new ConfigModel(makeIdSequence());
            model.ingestRecords('{"groups":[{"id":"default","name":"Default","connections":[],'
                + '"subscription":{"updatedAt":12}}],'
                + '"connections":[]}', undefined);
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
            model.ingestRecords('{"groups":[{"id":"default","name":"Default","connections":[],'
                + '"subscription":null}],"connections":[]}', undefined);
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
            model.ingestRecords('{"groups":[{"id":"default","name":"Default","connections":[],'
                + '"subscription":{"address":"  https://example.test/sub?token=1  ","updatedAt":"1700000000000"}}],'
                + '"connections":[]}', undefined);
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
            // 只重写索引；名字以外的东西一样不动。
            expect(writePaths(plan.changes)).assertEqual(`${GROUPS_FILE}`);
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

        it('removing_a_group_deletes_only_the_connections_it_last_owns', TestType.FUNCTION, (): void => {
            const model = new ConfigModel(makeIdSequence());
            // shared 被 default 和 doomed 同时引用；only-here 只在 doomed 里。
            model.ingestRecords('{"groups":[{"id":"default","name":"Default","connections":["shared"]},'
                + '{"id":"doomed","name":"Doomed","connections":["shared","only-here"],"subscription":'
                + '{"address":"https://example.test/sub","updatedAt":12}},'
                + '{"id":"subscription","name":"Subscription","connections":[]}],'
                + '"connections":[{"id":"shared","name":"s","metadata":{}},'
                + '{"id":"only-here","name":"o","metadata":{}}]}', undefined);
            expect(model.allConnections.size).assertEqual(2);

            const plan = model.planRemoveGroup('doomed');
            expect(plan.ok).assertTrue();
            // 引用数是当场从 groups 里推的，不存计数器（Qv2ray 的 refCount 会漂）。
            expect(plan.removedConnections.join(',')).assertEqual('only-here');
            expect(plan.changes.deletes.join(',')).assertEqual(connectionConfigPath('only-here'));
            expect(writePaths(plan.changes)).assertEqual(`${GROUPS_FILE}`);
            expect(model.allConnections.size).assertEqual(1);
            expect(model.getConnection('shared') !== undefined).assertTrue();
            expect(memberIds(model, 'default')).assertEqual('shared');
            expect(model.getGroup('doomed')).assertUndefined();
        });

        it('deletes_a_duplicated_member_only_once', TestType.FUNCTION, (): void => {
            // 同一个组里重复列同一个 id 是坏数据（planRemove 那条用例见过这种形状），
            // 但不能因此多算一条删除、或者对同一个文件 unlink 两次——计数和日志都会失真。
            const model = new ConfigModel(makeIdSequence());
            model.ingestRecords('{"groups":[{"id":"default","name":"Default","connections":[]},'
                + '{"id":"twice","name":"Twice","connections":["x","x"]}],'
                + '"connections":[{"id":"x","name":"x","metadata":{}}]}', undefined);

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