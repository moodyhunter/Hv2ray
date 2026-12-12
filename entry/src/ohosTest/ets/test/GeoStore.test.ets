// SPDX-License-Identifier: GPL-3.0-or-later

/**
 * 预置 geo 数据的落盘层（core/geo/GeoStore.ets）的真机（Instrument）用例。
 *
 * 这一层的契约只有碰文件才成立：
 * - 冷启动（force=false）**目标不存在才创建**，已存在就完全不碰——不比对版本、不随应用升级重拷、
 *   不自愈坏文件（内容一字不变、mtime 也不动）；
 * - 设置页（force=true）无视目标是否存在，用内置那份覆盖，且 mtime 前移；
 * - 写入是 `<目标>.tmp` → 写 → rename：残留的 tmp 不会被当成目标，下一次写入会把它覆盖掉，
 *   成功路径上它已经被 rename 消费、不留几 MB 的垃圾；
 * - 两条入口**任何输入都不抛**（返回 IGeoAssetRunResult）：调用点在 EntryAbility.onCreate 与
 *   VpnAbility 起内核之前，抛出去等于冷启动失败，而 geo 缺失最多是两条直连规则落空；
 * - readGeoAssetStates 在目标缺失时报 targetExists=false 且 targetMtimeMs=0（不是 1970），
 *   而 presetAvailable 的判据是"**包里的 rawfile 清单有没有这一份**"——它走
 *   getRawFileListSync（列一次 geo/ 目录），不是整份读进来。下面那几条 assertTrue 就是这条 API
 *   在真机上的验证：清单读不到的话 presetAvailable 全 false、设置页的按钮全灰。
 * 判定本身（shouldCopyGeoAsset 的整张表、mtime 的秒→毫秒换算、sidecar 解析、清单与 ConfigTags 同源）
 * 在 GeoAssets.test.ets 里，纯逻辑，这里不重复。
 *
 * 落点走 GeoStore.setTargetDirForTest 指到用例自建的沙箱目录，**不写用户真实的
 * /data/storage/el2/base/files/*.dat**（那可能是用户正在用的数据）；afterAll 里
 * resetTargetDirForTest() 并删掉临时目录，最后一条用例钉的就是"用户那两个 .dat 一个字都没变"。
 *
 * 一处未实测的前提：预置是从 `context.resourceManager.getRawFileContentSync()` 读的，
 * 而这里拿到的是**应用级** context。rawfile 在 entry 模块的 resources 下，
 * 用例进程（entry_test）能不能按同一条相对路径读到它，只有真机能验；
 * 读不到的话这份文件里的用例会成批变红，而现象是 presetAvailable=false / copiedCount=0，
 * 不是"断言值不对"——照这个方向归因，别去改 GeoStore。
 */

import { afterAll, beforeAll, beforeEach, describe, expect, it, TestType } from '@ohos/hypium';
import abilityDelegatorRegistry from '@ohos.app.ability.abilityDelegatorRegistry';
import common from '@ohos.app.ability.common';
import fs from '@ohos.file.fs';
import { util } from '@kit.ArkTS';
import { GEO_ASSETS, GEO_ASSET_TMP_SUFFIX } from '../../../main/ets/core/geo/GeoAssets';
import { GeoStore, IGeoAssetRunResult, IGeoAssetState } from '../../../main/ets/core/geo/GeoStore';

const GEOSITE_NAME = 'geosite.dat';
const GEOIP_NAME = 'geoip.dat';
const GEOSITE_RAW = 'geo/geosite.dat';
const GEOIP_RAW = 'geo/geoip.dat';

/** 用户那份的替身：内容与预置那份不同，所以"内容变没变"就是可观测的。 */
const STALE_BODY = 'a stale geo file written by the test\n';

/**
 * 2020-09-14T08:26:40Z，刻意取整秒的毫秒值：fs.Stat 的 mtime 是秒、GeoAssets 再乘 1000，
 * 取整秒的话向下取整与四舍五入给的是同一个值，这条断言就不会因为取整方向而飘。
 */
const OLD_MTIME_MS = 1600000000000;

let scratchDir = '';
let geoDir = '';
let realGeoBefore = '';

// ---------------------------------------------------------------- 沙箱里的那点工具

function context(): common.Context {
    return abilityDelegatorRegistry.getAbilityDelegator().getAppContext();
}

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

function existsAt(absolute: string): boolean {
    try {
        return fs.accessSync(absolute);
    } catch (error) {
        return false;
    }
}

/** 用例目录里的落点：GeoStore 的覆盖只换目录、文件名不动，所以这里照同一条规则拼。 */
function targetInTestDir(name: string): string {
    return geoDir + '/' + name;
}

function tmpInTestDir(name: string): string {
    return targetInTestDir(name) + GEO_ASSET_TMP_SUFFIX;
}

function readBytes(path: string): Uint8Array {
    const file = fs.openSync(path, fs.OpenMode.READ_ONLY);
    try {
        const size = fs.statSync(file.fd).size;
        const buffer = new ArrayBuffer(size);
        const read = fs.readSync(file.fd, buffer);
        // 短读在 2.4MB 上没出现过；真短读了就让这一句变红，而不是悄悄拿半份去比。
        expect(read).assertEqual(size);
        return new Uint8Array(buffer);
    } finally {
        fs.closeSync(file);
    }
}

function readText(path: string): string {
    return new util.TextDecoder().decodeToString(readBytes(path));
}

function writeText(path: string, text: string): void {
    const encoded = new util.TextEncoder().encodeInto(text);
    const buffer = new ArrayBuffer(encoded.byteLength);
    new Uint8Array(buffer).set(encoded);
    const file = fs.openSync(path, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
    try {
        fs.writeSync(file.fd, buffer);
    } finally {
        fs.closeSync(file);
    }
}

/**
 * 把 mtime 拨回一个明确的旧值。用它而不是"睡一秒再比大小"：
 * stat 的 mtime 是秒级，睡一秒要跨过秒边界才算数，那种断言会以 1/N 的概率变红。
 * 这一句同时也是 plan 里"fs.Stat 的时间字段单位要按真机实测"那条的落点——
 * 它要是抛了或读回来不是 OLD_MTIME_MS，说明单位这件事本身还没成立。
 */
async function setMtimeTo(path: string, mtimeMs: number): Promise<void> {
    await fs.utimes(path, mtimeMs);
}

function sameBytes(actual: Uint8Array, expected: Uint8Array): boolean {
    if (actual.length !== expected.length) {
        return false;
    }
    for (let index = 0; index < expected.length; index++) {
        if (actual[index] !== expected[index]) {
            return false;
        }
    }
    return true;
}

function presetBytesOf(rawPath: string): Uint8Array {
    return context().resourceManager.getRawFileContentSync(rawPath);
}

function rawPathOf(name: string): string {
    for (const preset of GEO_ASSETS) {
        if (preset.name === name) {
            return preset.rawPath;
        }
    }
    throw new Error(`no such preset in GEO_ASSETS: ${name}`);
}

function stateOf(states: IGeoAssetState[], name: string): IGeoAssetState | undefined {
    for (const state of states) {
        if (state.name === name) {
            return state;
        }
    }
    return undefined;
}

async function states(): Promise<IGeoAssetState[]> {
    return await GeoStore.readGeoAssetStates(context());
}

/** fs.rmdir 没有递归重载：目录里只有用例自己写出来的那几个文件，逐个删即可。 */
function removeTree(dir: string): void {
    let names: string[] = [];
    try {
        names = fs.listFileSync(dir);
    } catch (error) {
        return;
    }
    for (const name of names) {
        try {
            fs.unlinkSync(dir + '/' + name);
        } catch (error) {
            // 已经没了
        }
    }
    try {
        fs.rmdirSync(dir);
    } catch (error) {
        // 已经没了
    }
}

/** 每条用例都从空目录开始：残留的 .dat 会让"缺失才拷"那几步假绿。 */
async function resetGeoDir(): Promise<void> {
    removeTree(geoDir);
    ensureDir(geoDir);
    GeoStore.setTargetDirForTest(geoDir);
}

/** 用户那两个 .dat 的现状：在不在、多大、什么时候落的盘、旁边有没有残留。 */
function snapshotRealGeoFiles(): string {
    let snapshot = '';
    for (const preset of GEO_ASSETS) {
        // 这里刻意用 GEO_ASSETS 上的原值（不是被覆盖后的落点）：要看的正是内核真正去读的那两条路径。
        let stat = '<missing>';
        try {
            const info = fs.statSync(preset.targetPath);
            stat = `${info.size}@${info.mtime}`;
        } catch (error) {
            // 不存在是常态：这台机器上可能从没拷过（这一层原先就是谁都不创建它们）。
        }
        snapshot += `${preset.name}: ${stat}`
            + ` tmp=${existsAt(preset.targetPath + GEO_ASSET_TMP_SUFFIX)}\n`;
    }
    return snapshot;
}

export default function geoStoreTest() {
    describe('geoStoreDiskTest', () => {
        beforeAll(async (): Promise<void> => {
            scratchDir = context().filesDir + '/geo-it';
            geoDir = scratchDir + '/config';
            ensureDir(scratchDir);
            realGeoBefore = snapshotRealGeoFiles();
        });

        afterAll(async (): Promise<void> => {
            removeTree(geoDir);
            removeTree(scratchDir);
            // 指回 GEO_ASSETS 里那两条沙箱常量：留着覆盖的话，后面任何用例写的都不是用户那两个文件。
            GeoStore.resetTargetDirForTest();
        });

        beforeEach(async (): Promise<void> => {
            await resetGeoDir();
        });

        // -------------------------------------------------------- 冷启动：缺失才拷

        it('creates_both_targets_from_the_package_on_a_cold_start', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                // 缺失状态的可观测面：不存在就是 0，而**不是 1970**——界面据此显示"未预置"，
                // 换算写错的话这里会出现一个 1970 附近的正数，看上去却像"早就落盘了"。
                const before = await states();
                expect(before.length).assertEqual(2);
                for (const state of before) {
                    expect(state.targetExists).assertFalse();
                    expect(state.targetSize).assertEqual(0);
                    expect(state.targetMtimeMs).assertEqual(0);
                    // 包里那份不在的话设置页会把"替换"按钮置灰，所以这一句同时钉住
                    // getRawFileListSync 在真机上列得到 geo/ 这个目录（判据从"整份读得出来"
                    // 换成了"清单里有它"，换了实现而这一句还在，就是在验新的那一条）。
                    expect(state.presetAvailable).assertTrue();
                    // 覆盖真的生效了：报出来的落点就是用例自建的那个目录。
                    expect(state.targetPath).assertEqual(targetInTestDir(state.name));
                }
                expect(existsAt(targetInTestDir(GEOSITE_NAME))).assertFalse();
                expect(existsAt(targetInTestDir(GEOIP_NAME))).assertFalse();

                const result: IGeoAssetRunResult = await GeoStore.ensureGeoAssets(context());
                expect(result.ok).assertTrue();
                expect(result.copiedCount).assertEqual(2);
                expect(result.failedCount).assertEqual(0);
                expect(result.failures.length).assertEqual(0);

                for (const name of [GEOSITE_NAME, GEOIP_NAME]) {
                    const target = targetInTestDir(name);
                    expect(existsAt(target)).assertTrue();
                    const preset = presetBytesOf(rawPathOf(name));
                    expect(preset.length > 0).assertTrue();
                    // 内容一致：长度 + 逐字节。半份数据在这里就是要变红的东西。
                    expect(sameBytes(readBytes(target), preset)).assertTrue();
                    // 成功路径上 tmp 已经被 rename 消费掉，不留几 MB 的残留。
                    expect(existsAt(target + GEO_ASSET_TMP_SUFFIX)).assertFalse();
                }

                const after = await states();
                for (const state of after) {
                    expect(state.targetExists).assertTrue();
                    expect(state.targetSize).assertEqual(presetBytesOf(rawPathOf(state.name)).length);
                    // 不是 1970，也不是一个荒谬的大数（单位换算错的那一头）。
                    expect(state.targetMtimeMs > OLD_MTIME_MS).assertTrue();
                    expect(state.targetMtimeMs <= Date.now() + 60000).assertTrue();
                }
                done();
            });

        it('leaves_an_existing_target_untouched_on_a_cold_start', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                // 这一条就是"存在就不更新"：应用升级换了内置数据，老用户那份仍留着，
                // 唯一出口是设置页那个按钮。冷启动再跑一百次也不该动它。
                // 两份都先造好：只造一份的话这一轮会拷出另一份，copiedCount 就不是 0 了。
                const geositeTarget = targetInTestDir(GEOSITE_NAME);
                const geoipTarget = targetInTestDir(GEOIP_NAME);
                writeText(geositeTarget, STALE_BODY);
                writeText(geoipTarget, STALE_BODY);
                await setMtimeTo(geositeTarget, OLD_MTIME_MS);
                await setMtimeTo(geoipTarget, OLD_MTIME_MS);

                const before = await states();
                for (const state of before) {
                    expect(state.targetExists).assertTrue();
                    expect(state.targetSize).assertEqual(STALE_BODY.length);
                    expect(state.targetMtimeMs).assertEqual(OLD_MTIME_MS);
                }

                const result: IGeoAssetRunResult = await GeoStore.ensureGeoAssets(context());
                // 目标已存在而这次不是强制替换：这就是"存在就不更新"，**不是失败**。
                expect(result.ok).assertTrue();
                expect(result.copiedCount).assertEqual(0);
                expect(result.failedCount).assertEqual(0);
                expect(result.failures.length).assertEqual(0);

                // 内容一字不变，mtime 也没被拨回现在——跳过的那一份实现根本不碰盘。
                expect(readText(geositeTarget)).assertEqual(STALE_BODY);
                expect(readText(geoipTarget)).assertEqual(STALE_BODY);
                const after = await states();
                for (const state of after) {
                    expect(state.targetSize).assertEqual(STALE_BODY.length);
                    expect(state.targetMtimeMs).assertEqual(OLD_MTIME_MS);
                }
                // 顺手钉住"跳过"没有留下中间文件。
                expect(existsAt(tmpInTestDir(GEOSITE_NAME))).assertFalse();
                expect(existsAt(tmpInTestDir(GEOIP_NAME))).assertFalse();
                done();
            });

        // -------------------------------------------------------- 设置页：显式替换

        it('replaces_an_existing_target_when_forced', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                const geositeTarget = targetInTestDir(GEOSITE_NAME);
                const seeded: IGeoAssetRunResult = await GeoStore.ensureGeoAssets(context());
                expect(seeded.ok).assertTrue();
                expect(seeded.copiedCount).assertEqual(2);
                writeText(geositeTarget, STALE_BODY);
                await setMtimeTo(geositeTarget, OLD_MTIME_MS);

                const before = stateOf(await states(), GEOSITE_NAME);
                expect(before !== undefined).assertTrue();
                if (before !== undefined) {
                    expect(before.targetMtimeMs).assertEqual(OLD_MTIME_MS);
                }
                expect(readText(geositeTarget)).assertEqual(STALE_BODY);

                const result: IGeoAssetRunResult = await GeoStore.replaceGeoAssets(context());
                expect(result.ok).assertTrue();
                expect(result.copiedCount).assertEqual(2);
                expect(result.failedCount).assertEqual(0);
                expect(result.failures.length).assertEqual(0);

                // 内容变成预置那份：这是"存在就不更新"唯一的更新出口。
                expect(sameBytes(readBytes(geositeTarget), presetBytesOf(GEOSITE_RAW))).assertTrue();
                expect(existsAt(geositeTarget + GEO_ASSET_TMP_SUFFIX)).assertFalse();

                // mtime 前移：从拨回去的旧值走到现在这一档。
                const after = stateOf(await states(), GEOSITE_NAME);
                expect(after !== undefined).assertTrue();
                if (before !== undefined && after !== undefined) {
                    expect(after.targetMtimeMs > before.targetMtimeMs).assertTrue();
                }
                if (after !== undefined) {
                    expect(after.targetMtimeMs > OLD_MTIME_MS).assertTrue();
                    expect(after.targetMtimeMs <= Date.now() + 60000).assertTrue();
                }

                // 另一份也一样被替换（force 对两份都成立，入口不为任何一份开特例）。
                const geoipTarget = targetInTestDir(GEOIP_NAME);
                expect(sameBytes(readBytes(geoipTarget), presetBytesOf(GEOIP_RAW))).assertTrue();
                done();
            });

        it('replaces_a_target_that_does_not_exist_yet', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                // 空目录上按"替换"：行为与冷启动那一条一样是拷出来（按钮文案会换成"安装内置数据"，
                // 但实现不为这一种情况分叉）。
                const result: IGeoAssetRunResult = await GeoStore.replaceGeoAssets(context());
                expect(result.ok).assertTrue();
                expect(result.copiedCount).assertEqual(2);
                expect(result.failedCount).assertEqual(0);
                expect(sameBytes(readBytes(targetInTestDir(GEOSITE_NAME)), presetBytesOf(GEOSITE_RAW)))
                    .assertTrue();
                done();
            });

        // -------------------------------------------------------- 残留的 .tmp

        it('does_not_mistake_a_leftover_tmp_file_for_the_target', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                // 上一轮写到一半被杀掉：目标旁边留着一份 `.tmp`，而目标本身没有。
                // 那份 tmp 既不是目标（状态里报的是目标那一条），也不能被当成"已经拷过了"。
                const stale = 'half written last time';
                writeText(tmpInTestDir(GEOSITE_NAME), stale);
                expect(existsAt(tmpInTestDir(GEOSITE_NAME))).assertTrue();
                expect(existsAt(targetInTestDir(GEOSITE_NAME))).assertFalse();

                const state = stateOf(await states(), GEOSITE_NAME);
                expect(state !== undefined).assertTrue();
                if (state !== undefined) {
                    // 旁边有残留也照报"目标不存在"。
                    expect(state.targetExists).assertFalse();
                    expect(state.targetMtimeMs).assertEqual(0);
                }

                const result: IGeoAssetRunResult = await GeoStore.ensureGeoAssets(context());
                expect(result.ok).assertTrue();
                expect(result.copiedCount).assertEqual(2);
                // 目标是预置那份，不是那份残留：写的是同一个 tmp 路径（TRUNC），所以残留被覆盖掉。
                // 逐字节比长度就把"追加在残留后面"这种情况也排除了。
                expect(sameBytes(readBytes(targetInTestDir(GEOSITE_NAME)), presetBytesOf(GEOSITE_RAW)))
                    .assertTrue();
                // 成功之后 tmp 已被 rename 消费：不留残留，也不留几 MB。
                expect(existsAt(tmpInTestDir(GEOSITE_NAME))).assertFalse();
                done();
            });

        it('overwrites_a_stale_tmp_file_instead_of_leaving_it_beside_the_target', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                // 目标已存在（陈旧内容）+ 旁边一份陈旧 tmp：force=false 不碰盘，
                // force=true 写完之后那份 tmp 必须消失（被 rename 消费），而不是留在目标旁边白占几 MB。
                //
                // **两份都要造成替身**：beforeEach 把落点目录清空过，只铺 geosite 的话 geoip 仍是缺失，
                // 于是 force=false 那次会正当地拷 geoip——copiedCount 就是 1 而不是 0，
                // 红的不是实现而是这条用例自己的前置条件。
                const geositeTarget = targetInTestDir(GEOSITE_NAME);
                const geoipTarget = targetInTestDir(GEOIP_NAME);
                writeText(geositeTarget, STALE_BODY);
                writeText(geoipTarget, STALE_BODY);
                writeText(tmpInTestDir(GEOSITE_NAME), 'stale tmp from an older run');

                const ensured: IGeoAssetRunResult = await GeoStore.ensureGeoAssets(context());
                expect(ensured.copiedCount).assertEqual(0);
                expect(readText(geositeTarget)).assertEqual(STALE_BODY);
                expect(readText(geoipTarget)).assertEqual(STALE_BODY);
                expect(readText(tmpInTestDir(GEOSITE_NAME))).assertEqual('stale tmp from an older run');

                const replaced: IGeoAssetRunResult = await GeoStore.replaceGeoAssets(context());
                expect(replaced.ok).assertTrue();
                expect(replaced.copiedCount).assertEqual(2);
                expect(sameBytes(readBytes(geositeTarget), presetBytesOf(GEOSITE_RAW))).assertTrue();
                expect(existsAt(tmpInTestDir(GEOSITE_NAME))).assertFalse();
                done();
            });

        // -------------------------------------------------------- 失败路径与不抛

        it('reports_a_failed_run_without_throwing', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                // 让"写不进去"这件事发生：把落点指到一个**普通文件**下面，
                // 于是 mkdir、打开、写入全都失败。两条入口的调用点在冷启动上，
                // 抛出去等于让冷启动失败，而 geo 缺失最多是两条直连规则落空——所以只能回报。
                writeText(scratchDir + '/blocked', 'not a directory');
                GeoStore.setTargetDirForTest(scratchDir + '/blocked/geo');

                const result: IGeoAssetRunResult = await GeoStore.ensureGeoAssets(context());
                expect(result.ok).assertFalse();
                expect(result.copiedCount).assertEqual(0);
                expect(result.failedCount).assertEqual(2);
                // 每条失败一句话：界面按它拼弹窗正文，日志按它排查，所以条数与内容都要对得上。
                expect(result.failures.length).assertEqual(2);
                const joined = result.failures.join(' | ');
                for (const failure of result.failures) {
                    expect(failure.length > 0).assertTrue();
                }
                expect(joined.includes(GEOSITE_NAME)).assertTrue();
                expect(joined.includes(GEOIP_NAME)).assertTrue();

                // 同一条路径上按"替换"也一样只回报、不抛。
                const forced: IGeoAssetRunResult = await GeoStore.replaceGeoAssets(context());
                expect(forced.ok).assertFalse();
                expect(forced.failedCount).assertEqual(2);
                done();
            });

        // -------------------------------------------------------- 内置数据的版本

        it('reads_the_preset_sidecar_version_for_the_settings_page', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                // 只给本地时间用户无从判断该不该点替换：两者并排，含义才是"我这份是不是早于内置那份"。
                const meta = await GeoStore.readPresetMeta(context());
                expect(meta.available).assertTrue();
                expect(meta.generatedAt).assertEqual('2026-12-12');
                expect(meta.geosite.tag).assertEqual('20261210040053');
                expect(meta.geoip.tag).assertEqual('202612050636');
                // 署名那一段的字段值全部来自 sidecar，所以它们在设备上必须真读得出来：
                // 读不出来的表现是设置页少一段署名，而不是任何一处报错。
                expect(meta.geosite.sourceRepo.length > 0).assertTrue();
                expect(meta.geosite.license.length > 0).assertTrue();
                expect(meta.geoip.sourceRepo.length > 0).assertTrue();
                expect(meta.geoip.license.length > 0).assertTrue();
                expect(meta.geoip.underlyingDataLicense.length > 0).assertTrue();
                expect(meta.geoip.underlyingDataSource.length > 0).assertTrue();
                done();
            });

        // 放在最后：上面每一步都经过落点覆盖，用户那边必须一个字都没变。
        it('leaves_the_users_real_geo_files_untouched', TestType.FUNCTION,
            async (done: Function): Promise<void> => {
                // 这两条路径不在 configDirPath 之下，所以任何一次"指到临时目录"的疏忽
                // 都会直接盖掉用户正在用的数据（几 MB，重拷一次要几秒）。
                expect(await snapshotRealGeoFiles()).assertEqual(realGeoBefore);
                done();
            });
    });
}