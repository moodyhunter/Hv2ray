// SPDX-License-Identifier: GPL-3.0-or-later

/**
 * 预置 geo 数据的决策层用例（core/geo/GeoAssets.ets）：纯逻辑，不建 context、不碰文件系统。
 *
 * 这一层能这么跑起来的前提是 GeoAssets 只 import ConfigTags 那两条常量，不 import
 * fs / application / hilog / libnative.so。落盘与读包只在 core/geo/GeoStore.ets，
 * 那边只有磁盘才测得出的部分在 GeoStore.test.ets，这里不重复。
 *
 * 钉的是四件容易悄悄坏掉的事：
 * 1. `shouldCopyGeoAsset` 这张表——它是"冷启动缺失才拷 / 设置页强制替换"这条语义**唯一的定义处**，
 *    GeoStore 两条入口共用它，所以这张表错了两条入口一起错，而真机上看不到区别（都是"文件在"）。
 *    其中"预置读不出来就不拷"那一格尤其要紧：写出一份 0 字节的 .dat 比不写更糟，
 *    内核会把它当"没有任何域名/IP 可直连"，而设置页看上去是成功的。
 * 2. `geoMtimeToEpochMs` 的单位换算。fs.Stat 的 mtime 是**秒**，界面那个 formatEpochMs 收毫秒；
 *    换算写错的表现是设置页显示 1970 年，肉眼一眼能看出来，但用例比肉眼靠得住（plan 的"风险与未解"）。
 * 3. `GEO_ASSETS` 这份清单本身。targetPath 必须与 ConfigTags 的 GEOSITE_PATH / GEOIP_PATH 同源：
 *    清单一处改、常量另一处改，表现就是"拷到 A、内核读 B"的静默路由错误。
 *    另外 GeoStore 的测试目录覆盖是 `dir + '/' + name` 重建落点的，所以 name 必须等于 targetPath
 *    的末段，否则用例（以及将来任何换目录的做法）写的就不是内核读的那个文件。
 * 4. `GEO_PRESET_DIR` 与 `GEO_ASSETS` 每一项 rawPath 的同源关系。GeoStore 判断"包里有没有"是**列
 *    `GEO_PRESET_DIR` 这个目录**（不整份读进来），而写入读的是 rawPath：目录名与 rawPath 里那一段
 *    对不上的话，列的地方和读的地方就不是同一处，设置页会显示"没有"而拷贝照样成功。
 */

import { describe, expect, it, TestType } from '@ohos/hypium';
import { GEOSITE_PATH, GEOIP_PATH } from '../../../main/ets/core/config/ConfigTags';
import {
    GEO_ASSETS,
    GEO_ASSET_TMP_SUFFIX,
    GEO_PRESET_DIR,
    GEO_PRESET_INFO_RAW_PATH,
    geoMtimeToEpochMs,
    IGeoAssetPreset,
    parsePresetInfo,
    shouldCopyGeoAsset
} from '../../../main/ets/core/geo/GeoAssets';

// ---------------------------------------------------------------- 测试输入

/**
 * 随包那份 sidecar（entry/src/main/resources/rawfile/geo/source.json）的形状与真值。
 * 刻意写成正文字面量而不是在用例里读文件：这个文件的解析是纯判定，读一次设备上的 rawfile
 * 就把纯用例变成了沙箱用例，而它的正文本来就该在仓库里能读到。
 * 键名与取值都照那份文件抄。**当前还没被消费的键是 source_asset / target_file /
 * sha256_verified / notes**——它们必须被安静地忽略，而不是让整份解析失败。
 * （source_repo 与 license_source 曾经也在这一列里，署名上界面之后它们变成了消费掉的键，
 * 所以这份字面量里它们的取值要跟着断言，别再拿它们当"白名单外的键"。）
 */
const SIDECAR_TEXT = '{"generated_at": "2026-12-12",'
    + '"geosite": {'
    + '"source_repo": "v2fly/domain-list-community",'
    + '"release_tag": "20261210040053",'
    + '"release_published_at": "2026-12-10T04:01:02Z",'
    + '"source_asset": "dlc.dat",'
    + '"target_file": "geosite.dat",'
    + '"sha256": "acd4b662cda2127a2053473461a81cdc5c0ab0e3e1bfdb131707b2b08fb458fd",'
    + '"size_bytes": 2433644,'
    + '"license": "MIT",'
    + '"license_source": "https://github.com/v2fly/domain-list-community/blob/master/LICENSE",'
    + '"sha256_verified": true'
    + '},'
    + '"geoip": {'
    + '"source_repo": "v2fly/geoip",'
    + '"release_tag": "202612050636",'
    + '"release_published_at": "2026-12-05T06:36:27Z",'
    + '"source_asset": "cn.dat",'
    + '"target_file": "geoip.dat",'
    + '"sha256": "37d5b4f464305e0b3fa4efd99a1b8c7de51acd26daee483ce2e56b809a3ef96b",'
    + '"size_bytes": 238553,'
    + '"license": "CC-BY-SA-4.0",'
    + '"license_source": "https://github.com/v2fly/geoip#license",'
    + '"underlying_data_license": "CC-BY-4.0",'
    + '"underlying_data_source": "IP Geolocation data by DB-IP, per v2fly/geoip README",'
    + '"sha256_verified": true'
    + '},'
    + '"notes": "两份 dat 的顶层条目名都是大写。"}';

/**
 * 整份都读不出来的正文。判据是"少了任一块就没有对比基准"，所以两种"整份失败"都在这里：
 * 顶层就不是对象（含空串、解不开、null/数字/字符串/数组、以及 `{}`），
 * 以及 `geosite` / `geoip` 任一块缺失或不是对象。
 * 断言写成"收集漏网的再比空串"，失败时报得出来是哪一份正文漏了。
 */
const UNREADABLE_SIDECARS: string[] = [
    '',
    '{ oops',
    '{"generated_at": ',
    'null',
    '0',
    '123',
    '"a sidecar"',
    'true',
    '[]',
    '[{"release_tag": "x"}]',
    '{}',
    '{"generated_at": "2026-12-12"}',
    '{"geosite": {"release_tag": "20261210040053"}}',
    '{"geoip": {"release_tag": "202612050636"}}',
    '{"geosite": 1, "geoip": {"release_tag": "x"}}',
    '{"geosite": {"release_tag": "x"}, "geoip": "cn"}',
    '{"geosite": null, "geoip": {"release_tag": "x"}}',
    '{"geosite": true, "geoip": true}'
];

function presetNamed(name: string): IGeoAssetPreset {
    for (const preset of GEO_ASSETS) {
        if (preset.name === name) {
            return preset;
        }
    }
    throw new Error(`no such preset in GEO_ASSETS: ${name}`);
}

export default function geoAssetsTest() {
    describe('geoAssetsDecisionTest', () => {
        // -------------------------------------------------------- 这一次要不要写

        it('copies_only_when_the_preset_is_available_and_either_forced_or_missing', TestType.FUNCTION,
            (): void => {
                // 整张表。两个入口的唯一差别就是 force，而 force 只在"目标已存在"那一格里起作用。
                // 预置读不出来时（presetAvailable=false）四格全是 false——这一列是硬门。
                expect(shouldCopyGeoAsset(false, false, false)).assertFalse();
                expect(shouldCopyGeoAsset(false, false, true)).assertFalse();
                expect(shouldCopyGeoAsset(true, false, false)).assertFalse();
                expect(shouldCopyGeoAsset(true, false, true)).assertFalse();
                // 冷启动（force=false）+ 目标不存在：这就是它存在的理由。
                expect(shouldCopyGeoAsset(false, true, false)).assertTrue();
                // 冷启动 + 目标已存在：**不拷**。不比对版本、不随应用升级重拷、不自愈坏文件。
                expect(shouldCopyGeoAsset(false, true, true)).assertFalse();
                // 设置页（force=true）+ 目标已存在：拷贝。这是"存在就不更新"唯一的更新出口。
                expect(shouldCopyGeoAsset(true, true, true)).assertTrue();
                // 设置页 + 目标不存在：也拷（按钮文案会换成"安装内置数据"，行为不用分叉）。
                expect(shouldCopyGeoAsset(true, true, false)).assertTrue();
            });

        it('refuses_to_write_an_unreadable_preset_even_when_forced', TestType.FUNCTION,
            (): void => {
                // 这一格单独钉一次，因为它坏起来最安静：写出一份 0 字节的 .dat，
                // 设置页看上去是成功的，而内核拿到的是"没有任何域名/IP 可直连"。
                expect(shouldCopyGeoAsset(true, false, true)).assertFalse();
                expect(shouldCopyGeoAsset(true, false, false)).assertFalse();
            });

        // -------------------------------------------------------- 时间单位

        it('converts_the_fs_stat_mtime_seconds_into_milliseconds', TestType.FUNCTION,
            (): void => {
                // fs.Stat 的 mtime 是"自 1970 起的秒数"，界面那个 formatEpochMs 收毫秒。
                expect(geoMtimeToEpochMs(1700000000)).assertEqual(1700000000000);
                expect(geoMtimeToEpochMs(1600000000)).assertEqual(1600000000000);
                // 0 与负数都归零：不存在、读不出、以及"未预置"三种情况在界面上是同一件事，
                // 而 0 会被界面当成"没有值"显示成未预置。换算出 1970 附近的正数就会显示成"1970 年落盘"。
                expect(geoMtimeToEpochMs(0)).assertEqual(0);
                expect(geoMtimeToEpochMs(-1)).assertEqual(0);
                expect(geoMtimeToEpochMs(-1700000000)).assertEqual(0);
            });

        // -------------------------------------------------------- sidecar 解析

        it('parses_the_sidecar_that_ships_with_the_data', TestType.FUNCTION,
            (): void => {
                const info = parsePresetInfo(SIDECAR_TEXT);
                expect(info !== undefined).assertTrue();
                if (info === undefined) {
                    return;
                }
                // 这两项并排才有意义：本地 mtime 证明的是"何时落到这台机器上"，
                // 内置 tag 才证明"是哪一版"。用户拿它们判断该不该点替换。
                expect(info.generatedAt).assertEqual('2026-12-12');
                expect(info.geosite.tag).assertEqual('20261210040053');
                expect(info.geosite.publishedAt).assertEqual('2026-12-10T04:01:02Z');
                expect(info.geosite.sha256)
                    .assertEqual('acd4b662cda2127a2053473461a81cdc5c0ab0e3e1bfdb131707b2b08fb458fd');
                expect(info.geosite.sizeBytes).assertEqual(2433644);
                expect(info.geosite.license).assertEqual('MIT');
                expect(info.geoip.tag).assertEqual('202612050636');
                expect(info.geoip.publishedAt).assertEqual('2026-12-05T06:36:27Z');
                expect(info.geoip.sha256)
                    .assertEqual('37d5b4f464305e0b3fa4efd99a1b8c7de51acd26daee483ce2e56b809a3ef96b');
                expect(info.geoip.sizeBytes).assertEqual(238553);
                expect(info.geoip.license).assertEqual('CC-BY-SA-4.0');
                // 署名那几个字段：**界面把许可证名与仓库名原样显示出来，代码里不写死**，
                // 所以这几个必须真解得出来。解不出来的表现不是编译错误，是那一行少一段。
                expect(info.geosite.sourceRepo).assertEqual('v2fly/domain-list-community');
                expect(info.geosite.licenseSource)
                    .assertEqual('https://github.com/v2fly/domain-list-community/blob/master/LICENSE');
                expect(info.geoip.sourceRepo).assertEqual('v2fly/geoip');
                expect(info.geoip.licenseSource).assertEqual('https://github.com/v2fly/geoip#license');
                // geoip 底下那份 IP 数据是**另一份许可**：只解出 license 会把它当成同一份，
                // 于是"底层数据是谁的"这一句在界面上消失。
                expect(info.geoip.underlyingDataLicense).assertEqual('CC-BY-4.0');
                expect(info.geoip.underlyingDataSource)
                    .assertEqual('IP Geolocation data by DB-IP, per v2fly/geoip README');
                // geosite 那一份没有底层数据，界面上就不该出现最后那一段——空串是这个意思。
                expect(info.geosite.underlyingDataLicense).assertEqual('');
                expect(info.geosite.underlyingDataSource).assertEqual('');
            });

        it('degrades_the_attribution_fields_when_the_sidecar_omits_them', TestType.FUNCTION,
            (): void => {
                // 署名那几个字段是**后加的**，所以老 sidecar（或者手工换数据时少写一项）里它们会缺失。
                // 缺失只让那几项变空串、整份仍然解得开：版本那一栏还在，用户至少知道数据是哪一版。
                // 界面对应的行为是"跳过那一段"，而不是显示一个空括号。
                const info = parsePresetInfo('{"generated_at": "2026-12-12",'
                    + '"geosite": {"release_tag": "20261210040053", "license": "MIT"},'
                    + '"geoip": {"release_tag": "202612050636", "license": "CC-BY-SA-4.0",'
                    + ' "underlying_data_license": "CC-BY-4.0"}}');
                expect(info !== undefined).assertTrue();
                if (info === undefined) {
                    return;
                }
                expect(info.geosite.sourceRepo).assertEqual('');
                expect(info.geosite.licenseSource).assertEqual('');
                expect(info.geosite.underlyingDataLicense).assertEqual('');
                expect(info.geosite.underlyingDataSource).assertEqual('');
                expect(info.geoip.sourceRepo).assertEqual('');
                expect(info.geoip.licenseSource).assertEqual('');
                expect(info.geoip.underlyingDataSource).assertEqual('');
                // 而写了的那几个照解不误——退化不能把邻居一起带没。
                expect(info.geosite.tag).assertEqual('20261210040053');
                expect(info.geosite.license).assertEqual('MIT');
                expect(info.geoip.underlyingDataLicense).assertEqual('CC-BY-4.0');
            });

        it('degrades_a_missing_sidecar_field_instead_of_failing_the_whole_parse', TestType.FUNCTION,
            (): void => {
                // 只有 generated_at 与两块的 tag 在：其余字段变空串 / 0，**整份仍然解得开**。
                // 少写一项不该让整栏"内置数据是哪一版"变成"未知"——那一栏是设置页唯一的对比基准。
                const info = parsePresetInfo('{"geosite": {"release_tag": "20261210040053"},'
                    + '"geoip": {"release_tag": "202612050636"}}');
                expect(info !== undefined).assertTrue();
                if (info === undefined) {
                    return;
                }
                expect(info.generatedAt).assertEqual('');
                expect(info.geosite.tag).assertEqual('20261210040053');
                expect(info.geosite.sha256).assertEqual('');
                expect(info.geosite.sizeBytes).assertEqual(0);
                expect(info.geosite.license).assertEqual('');
                expect(info.geoip.tag).assertEqual('202612050636');
                expect(info.geoip.publishedAt).assertEqual('');
            });

        it('degrades_a_wrong_typed_sidecar_field_to_an_empty_value', TestType.FUNCTION,
            (): void => {
                // 类型不对与缺失是同一件事：size_bytes 写成字符串、sha256 写成数字，
                // 都只让那一项变空 / 0，不让整份失败，也不把 '123' 当 123 用。
                const info = parsePresetInfo('{"generated_at": 20261212,'
                    + '"geosite": {"release_tag": 20261210040053, "size_bytes": "2433644"},'
                    + '"geoip": {"release_tag": "202612050636", "size_bytes": 238553.5,'
                    + ' "sha256": null}}');
                expect(info !== undefined).assertTrue();
                if (info === undefined) {
                    return;
                }
                expect(info.generatedAt).assertEqual('');
                expect(info.geosite.tag).assertEqual('');
                expect(info.geosite.sizeBytes).assertEqual(0);
                // 小数仍是 number，照收：这个字段的用途是展示，不做整数校验。
                expect(info.geoip.sizeBytes).assertEqual(238553.5);
                expect(info.geoip.sha256).assertEqual('');
            });

        it('refuses_a_sidecar_without_both_blocks_or_without_an_object_root', TestType.FUNCTION,
            (): void => {
                // 注意 `"{}"` 那一条：顶层是对象但两块都没有 → **整份读不出**（回 undefined），
                // 不是回一份全空的对象。少了任一块就没有对比基准，界面整块显示"未知"；
                // 回一份全空对象的话，"解开了但全是空"与"真的解开了"在界面上就分不开了。
                const offenders: string[] = [];
                for (const text of UNREADABLE_SIDECARS) {
                    if (parsePresetInfo(text) !== undefined) {
                        offenders.push(text);
                    }
                }
                expect(offenders.join(' | ')).assertEqual('');
            });

        it('never_throws_on_any_sidecar_input', TestType.FUNCTION,
            (): void => {
                // 调用它的是设置页刷新展示的那一步：抛出去等于整栏崩掉。
                // 上面那份清单里有解不开的、有顶层不是对象的，这里再补几种会踩到 JSON.parse 的。
                const hostile: string[] = [
                    '\u0000',
                    '   ',
                    '{',
                    '}',
                    '{,',
                    '{"geosite":{}',
                    '{"geosite":{"release_tag":"x"},"geoip":{}}',
                    '\ufeff',
                    '{"\u0000": 1}',
                    '{"geosite":{"release_tag":"x"},"geoip":{"release_tag":202612050636}}'
                ];
                for (const text of hostile) {
                    // 只钉"不抛"：这些正文解得出什么都不是契约。
                    parsePresetInfo(text);
                }
                // 同一批调用里必须有一次是真的解开了，否则"不抛"可能是因为根本没走到解析。
                expect(parsePresetInfo(SIDECAR_TEXT) !== undefined).assertTrue();
            });

        // -------------------------------------------------------- 清单本身

        it('pins_the_preset_manifest_to_the_kernel_paths', TestType.FUNCTION,
            (): void => {
                // 两份数据，一一对应内核那两条 geo 直连规则（Generation.addRules 的 code: 'cn'）。
                expect(GEO_ASSETS.length).assertEqual(2);

                const geosite = presetNamed('geosite.dat');
                const geoip = presetNamed('geoip.dat');

                // 这条最重要：清单一处改、ConfigTags 另一处改，表现就是"拷到 A、内核读 B"。
                expect(geosite.targetPath).assertEqual(GEOSITE_PATH);
                expect(geoip.targetPath).assertEqual(GEOIP_PATH);
                // 两条目标不能撞在一起（撞了就是后拷的覆盖先拷的，而设置页看上去是成功的）。
                expect(geosite.targetPath === geoip.targetPath).assertFalse();
                // 目标是给内核的**沙箱绝对路径**：它必须是绝对路径、且在应用 files 下。
                expect(geosite.targetPath.startsWith('/data/storage/el2/base/files/')).assertTrue();
                expect(geoip.targetPath.startsWith('/data/storage/el2/base/files/')).assertTrue();

                // rawPath 是相对 resources/rawfile 且不带前导斜杠（getRawFileContentSync 的要求）：
                // 带上前导斜杠在真机上的表现是"读不到预置"，而设置页只会显示按钮置灰。
                expect(geosite.rawPath.startsWith('/')).assertFalse();
                expect(geoip.rawPath.startsWith('/')).assertFalse();
                // 与 GEO_PRESET_DIR 同源：GeoStore 判断"包里有没有"是列 `GEO_PRESET_DIR` 那个目录，
                // 而写入读的是 rawPath。两者对不上的话，设置页会说"没有"而拷贝照样成功——
                // 按钮永远灰着，用户看不出为什么。这条不是重复下面两行：它把"列的地方"与"读的地方"
                // 钉在同一个常量上，改目录名时只有一处要改。
                // 常量自己也要满足 getRawFileListSync 对 path 的要求：非空、不带前导斜杠
                // （带斜杠的表现是"列不到"，于是 presetAvailable 全 false、按钮全灰）。
                expect(GEO_PRESET_DIR.length > 0).assertTrue();
                expect(GEO_PRESET_DIR.startsWith('/')).assertFalse();
                expect(GEO_PRESET_DIR.indexOf('/') === -1).assertTrue();
                expect(geosite.rawPath.startsWith(`${GEO_PRESET_DIR}/`)).assertTrue();
                expect(geoip.rawPath.startsWith(`${GEO_PRESET_DIR}/`)).assertTrue();
                expect(GEO_PRESET_INFO_RAW_PATH.startsWith(`${GEO_PRESET_DIR}/`)).assertTrue();
                expect(geosite.rawPath.startsWith('geo/')).assertTrue();
                expect(geoip.rawPath.startsWith('geo/')).assertTrue();
                expect(geosite.rawPath === geoip.rawPath).assertFalse();
                expect(geosite.rawPath.endsWith('.dat')).assertTrue();
                expect(geoip.rawPath.endsWith('.dat')).assertTrue();

                // 两个路径不同源、不能互相推导，所以 GeoStore 的测试目录覆盖是 `dir + '/' + name`
                // 重建落点的：name 必须就是 targetPath 的末段，否则换目录之后写的不是内核读的那个文件。
                expect(geosite.name).assertEqual('geosite.dat');
                expect(geoip.name).assertEqual('geoip.dat');
                expect(geosite.targetPath.endsWith('/' + geosite.name)).assertTrue();
                expect(geoip.targetPath.endsWith('/' + geoip.name)).assertTrue();

                // sidecar 与两份数据同目录（与 GEO_PRESET_DIR 的同源关系上面已经钉过），
                // 且它自己不是数据文件。
                expect(GEO_PRESET_INFO_RAW_PATH.endsWith('.json')).assertTrue();
                // 中间文件的后缀不能与任何一个真目标撞名（撞了"残留的 tmp"就分不清是残留还是目标）。
                expect(GEO_ASSET_TMP_SUFFIX.length > 0).assertTrue();
                expect(GEO_ASSET_TMP_SUFFIX.startsWith('.')).assertTrue();
                expect(geosite.name.endsWith(GEO_ASSET_TMP_SUFFIX)).assertFalse();
                expect(geoip.name.endsWith(GEO_ASSET_TMP_SUFFIX)).assertFalse();
            });
    });
}