// SPDX-License-Identifier: GPL-3.0-or-later

/**
 * 预置 geo 数据的唯一副作用点：读包里的 rawfile、列包里的 rawfile 目录、写沙箱那两个固定路径、
 * 读目标文件的 stat。
 * 判定全在 GeoAssets.ets（纯，用例不碰设备状态）；切法照 core/vpnlaunch/ 的 Launcher / Model 与
 * core/backup/ 的 Store / Model。
 *
 * **geo 文件不在 ConfigManager.configDirPath 之下，因此不进备份。**
 * core/backup/BackupStore.ets 只扫配置目录，这是对的——两份 .dat 有 2.6MB，不该被压进 backup.json。
 * 别把它当成漏了：换机器或清数据之后由冷启动那一步重新拷出来（语义只有
 * GeoAssets.shouldCopyGeoAsset 一处）。也正因为不进备份，**"替换为内置数据"是唯一的更新出口**。
 *
 * 预置源只用 rawfile（resources/rawfile/ 原样打进 HAP，不进 resources.index）：
 * - rawfile 的 fd "并非文件系统的文件描述符"，`fs.copyFile` 出来的大小与内容都异常（官方 FAQ 已写成条目）；
 * - getRawFdSync 给的 fd 指向**整个 HAP**，文件只是包里的一段（offset/length），`/proc/self/fd/<n>` 这条路明确不要走；
 * - 无论 rawfile 还是 resfile，要交给内核一个"路径"最终都必须自己写进沙箱，所以"读成字节再写"是躲不掉的。
 */
import common from '@ohos.app.ability.common';
import fs from '@ohos.file.fs';
import { util } from '@kit.ArkTS';
import Logger from '../../utils/Logging';
import {
    geoMtimeToEpochMs,
    GEO_ASSETS,
    GEO_ASSET_TMP_SUFFIX,
    GEO_PRESET_DIR,
    GEO_PRESET_INFO_RAW_PATH,
    IGeoAssetPreset,
    IGeoPresetEntry,
    IGeoPresetInfo,
    parsePresetInfo,
    shouldCopyGeoAsset
} from './GeoAssets';

const TAG = 'geo/GeoStore';

// 13900015: fs 的 "directory already exists"。目录本来就在是常态，不是错误。
const ERR_DIR_ALREADY_EXISTS = 13900015;

/** 设置页那一栏要展示的东西：两份数据各自的现状 + 包里那一份在不在。 */
export interface IGeoAssetState {
    /** 包里那一份的 rawfile 路径（相对 resources/rawfile，不带前导斜杠）。 */
    presetPath: string;
    targetPath: string;
    name: string;
    /**
     * **"包里有没有"这一份**——判据是包内 `geo/` 目录的清单，不是"这一份读出来是完整的"。
     * 读一次目录就够，而整份读进来要付 2.6MB，且这条路每次进设置页都跑一遍。
     *
     * 它与写入判据（runPreset 里 `bytes !== undefined`：读得出来**且非空**）**刻意不同**，
     * 两者可能不一致：文件在包里但读坏了 → 门禁放行、写入失败。那种情况由
     * replaceGeoAssets 的 failures 报出来，用户照样看得见。不把它们统一成一个：
     * 统一的代价就是每次进设置页都拷一遍全量。
     */
    presetAvailable: boolean;
    targetExists: boolean;
    /** 不存在或读不出都是 0；界面据此显示"未预置"。 */
    targetSize: number;
    /** 换算成毫秒（fs.Stat 的 mtime 是秒，见 GeoAssets.geoMtimeToEpochMs）。 */
    targetMtimeMs: number;
}

/** 内置数据的版本、日期与署名。available=false 时界面上"内置数据"与署名两处都整行不显示。 */
export interface IGeoPresetMeta {
    available: boolean;
    generatedAt: string;
    /** 两份数据各自的 sidecar 条目：版本、日期、许可证与上游出处。界面从里面取值，不自己拼默认值。 */
    geosite: IGeoPresetEntry;
    geoip: IGeoPresetEntry;
}

/** 一次拷贝的结果。设置页是用户点出来的，失败必须有反馈，所以把每条失败带出来。 */
export interface IGeoAssetRunResult {
    ok: boolean;
    copiedCount: number;
    failedCount: number;
    /** 每条失败一句话：界面按它拼弹窗正文，日志按它排查。 */
    failures: string[];
}

/**
 * 用例把落点指到自建的沙箱临时目录；空串 = 用 GEO_ASSETS 里的原值。
 * 照 core/config/ConfigManager.ets 的 setConfigDirForTest：模块级的东西在加载时就定死了，
 * 用例直接跑会在设备上盖掉 /data/storage/el2/base/files/ 下那两个 .dat（那可能是用户正在用的数据）。
 */
let targetDirOverride: string = '';

function targetPathOf(preset: IGeoAssetPreset): string {
    if (targetDirOverride.length === 0) {
        return preset.targetPath;
    }
    // 覆盖只换目录，文件名不动：GEO_ASSETS 的 targetPath 是 ConfigTags 那两条沙箱常量，
    // 它和包里的 rawPath 不同源、不能互相推导，所以这里只借 name 重建落点。
    return targetDirOverride + '/' + preset.name;
}

/** 删一个文件。清理路径上的失败只记日志——它不该盖掉真正的原因。 */
function removeQuiet(path: string): void {
    try {
        fs.unlinkSync(path);
    } catch (error) {
        Logger.Warn(TAG, `failed to remove '${path}': ${JSON.stringify(error)}`);
    }
}

/** 取一个文件的 stat。不存在是最常见的情况（冷启动之前它就是没有），所以不记日志。 */
function statOf(path: string): fs.Stat | undefined {
    try {
        return fs.statSync(path);
    } catch (error) {
        return undefined;
    }
}

/**
 * 目标所在目录不存在就建出来。真机上它是 filesDir（一定在），但使用例目录指进来时目录是用例建的；
 * 建不出来时这里报的错也比随后 openSync 那句 ENOENT 说得清。
 */
function ensureParentDir(target: string): boolean {
    const separator = target.lastIndexOf('/');
    if (separator <= 0) {
        return true;
    }
    const dir = target.substring(0, separator);
    try {
        fs.mkdirSync(dir, true);
        return true;
    } catch (error) {
        if (error.code === ERR_DIR_ALREADY_EXISTS) {
            return true;
        }
        Logger.Error(TAG, `failed to create '${dir}': ${JSON.stringify(error)}`);
        return false;
    }
}

/**
 * 读包里那一份。空文件也算读不出来：写出一份 0 字节的 .dat 比不写更糟——内核会把它当
 * "没有任何域名/IP 可直连"，而设置页看上去是成功的。
 */
function readPresetBytes(context: common.Context, rawPath: string): Uint8Array | undefined {
    try {
        const bytes = context.resourceManager.getRawFileContentSync(rawPath);
        if (bytes.length === 0) {
            Logger.Error(TAG, `preset '${rawPath}' is empty in the package`);
            return undefined;
        }
        return bytes;
    } catch (error) {
        Logger.Error(TAG, `failed to read preset '${rawPath}': ${JSON.stringify(error)}`);
        return undefined;
    }
}

/**
 * 包里 `geo/` 目录的清单，用来回答"有没有这一份"。**不抛**：调用它的是 readGeoAssetStates，
 * 而那是设置页首屏调的，抛出去整栏就没了。目录不在、或者是空目录（这条 API 对空目录也抛），
 * 一律按"一份都不可用"处理——按钮置灰，与"包里真的没有"是同一种用户处境。
 */
function listPresetNames(context: common.Context): string[] {
    try {
        return context.resourceManager.getRawFileListSync(GEO_PRESET_DIR);
    } catch (error) {
        Logger.Error(TAG, `failed to list the rawfile directory '${GEO_PRESET_DIR}': ${JSON.stringify(error)}`);
        return [];
    }
}

/**
 * rawPath 的末段。清单列的是 `GEO_PRESET_DIR` 这个目录，所以要拿来比的是**目录里的文件名**，
 * 不是 targetPath 的末段——两者今天恰好同名字（GEO_ASSETS 里就是这么写的），但它们的来源不同源，
 * 从 rawPath 取才是"列的地方与读的地方必然一致"的那个写法。
 */
function rawFileNameOf(preset: IGeoAssetPreset): string {
    const separator = preset.rawPath.lastIndexOf('/');
    if (separator < 0) {
        return preset.rawPath;
    }
    return preset.rawPath.substring(separator + 1);
}

/**
 * 两条入口共用的写入实现：`<目标>.tmp` → 写 → fsync → close → rename 到目标。
 *
 * rename 覆盖是 POSIX 语义：正在跑的内核握着旧 inode 不受影响，所以**强制替换时 VPN 在跑也不会
 * 读到半份数据**，代价是新数据要下次启动才生效（这句话必须写进按钮的确认弹窗）。就地 truncate 覆盖做不到这一点。
 *
 * 但 rename 保证的是**原子换名**，不是"内容已经落盘"：没有 fsync 就断电，目标可能在，
 * 而里面是 0 长度或短了一份。偏偏冷启动那条路"存在就不动"（shouldCopyGeoAsset(false, *, true) 是 false），
 * **永远不会去修它**，只能靠设置页那个按钮。所以 rename 之前先把这份 tmp 刷到存储上。
 * fsync 的异常落在下面那个 catch 里：清掉 tmp、回 false，与写失败同一条处理路径。
 *
 * fs.writeSync 收 ArrayBuffer，而 getRawFileContentSync 给的是 Uint8Array，ArkTS 不做这层隐式转换，
 * 所以显式搬一次。2.4MB 的一次堆拷贝是这条路线要付的成本。
 */
function writePresetToTarget(preset: IGeoAssetPreset, bytes: Uint8Array): boolean {
    const target = targetPathOf(preset);
    const tmp = target + GEO_ASSET_TMP_SUFFIX;
    if (!ensureParentDir(target)) {
        return false;
    }

    const buffer = new ArrayBuffer(bytes.length);
    new Uint8Array(buffer).set(bytes);

    try {
        const file = fs.openSync(tmp, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
        try {
            const written = fs.writeSync(file.fd, buffer);
            if (written !== buffer.byteLength) {
                // 短写会把一份**截断的** .dat rename 到目标上，而冷启动那条路永远不再修它
                // （shouldCopyGeoAsset(false, *, true) 是 false），只能靠设置页那个按钮。
                throw new Error(`short write to '${tmp}': ${written} of ${buffer.byteLength} bytes`);
            }
            // 必须在 closeSync 之前：fd 一关就没得刷了。也刻意放在 try 里面，
            // 让 fsync 自己的失败走同一条"清 tmp + 回 false"的路，而不是另起一套错误处理。
            fs.fsyncSync(file.fd);
        } finally {
            fs.closeSync(file);
        }
    } catch (error) {
        Logger.Error(TAG, `failed to write '${tmp}': ${JSON.stringify(error)}`);
        // 半份的 tmp 留着会让下一次误以为"上一轮拷过了"，而且它挂在目标旁边，几 MB 白占。
        removeQuiet(tmp);
        return false;
    }

    try {
        fs.renameSync(tmp, target);
        return true;
    } catch (error) {
        Logger.Warn(TAG, `failed to rename '${tmp}' onto '${target}': ${JSON.stringify(error)}`);
    }

    // rename 抛了才动目标：删掉它再重试一次。成功路径上 tmp 已被 rename 消费掉，不留残留。
    removeQuiet(target);
    try {
        fs.renameSync(tmp, target);
        return true;
    } catch (error) {
        Logger.Error(TAG, `failed to replace '${target}': ${JSON.stringify(error)}`);
        removeQuiet(tmp);
        return false;
    }
}

function recordFailure(result: IGeoAssetRunResult, name: string, detail: string): void {
    result.failedCount++;
    result.failures.push(`${name}: ${detail}`);
}

/** 一条全空的 sidecar 条目。空串/0 与 parsePresetInfo 的退化值一致，所以"读不出"和"少写一项"在界面上同形。 */
function emptyPresetEntry(): IGeoPresetEntry {
    return {
        tag: '',
        publishedAt: '',
        sha256: '',
        sizeBytes: 0,
        license: '',
        sourceRepo: '',
        licenseSource: '',
        underlyingDataLicense: '',
        underlyingDataSource: ''
    };
}

/** sidecar 读不出时的形状：两份条目都是全空。**页面不要自己手拼一份**（九个字段拼两遍必漂）。 */
function unreadablePresetMeta(): IGeoPresetMeta {
    return { available: false, generatedAt: '', geosite: emptyPresetEntry(), geoip: emptyPresetEntry() };
}

/** sidecar 读不出或解不开都回 available=false：它只是"内置数据是哪一版"的说明书，坏了不该让整栏崩掉。 */
function readMetaOf(bytes: Uint8Array | undefined): IGeoPresetMeta {
    if (bytes === undefined) {
        return unreadablePresetMeta();
    }
    let info: IGeoPresetInfo | undefined = undefined;
    try {
        info = parsePresetInfo(new util.TextDecoder().decodeToString(bytes));
    } catch (error) {
        Logger.Error(TAG, `failed to decode the preset sidecar: ${JSON.stringify(error)}`);
        return unreadablePresetMeta();
    }
    if (info === undefined) {
        Logger.Warn(TAG, `the preset sidecar '${GEO_PRESET_INFO_RAW_PATH}' cannot be parsed`);
        return unreadablePresetMeta();
    }
    return {
        available: true,
        generatedAt: info.generatedAt,
        // 两份条目整份带过去，不在这里挑字段：界面要显示版本也要显示署名，
        // 挑一个字段就等于把"下一项要显示什么"提前抄一份在这里。
        geosite: info.geosite,
        geoip: info.geoip
    };
}

/**
 * 两条入口的唯一实现，差别只有 force（语义在 GeoAssets.shouldCopyGeoAsset）。
 *
 * 判定本身只有 shouldCopyGeoAsset 一处，force=true 那一支一路走到它。
 * 但 force=false 且目标已存在时多一条**前置短路**，理由见那一段注释——它省掉的是两次白读，
 * 不是第二份判定。
 *
 * 任何一步失败都 catch、落 Logger、记进 failures：冷启动那条路径的调用方**不弹窗**（照
 * VpnLauncher 的做法），所以日志必须能独立说明问题。
 */
function runPreset(context: common.Context, force: boolean): IGeoAssetRunResult {
    const result: IGeoAssetRunResult = { ok: true, copiedCount: 0, failedCount: 0, failures: [] };
    try {
        for (const preset of GEO_ASSETS) {
            const target = targetPathOf(preset);
            const targetExists = statOf(target) !== undefined;
            if (!force && targetExists) {
                // 冷启动 + 目标已存在 → shouldCopyGeoAsset(false, x, true) === false，
                // **与 x 是什么无关**：!(targetExists) 是 false，`false || false` 是 false，
                // 再 && 上任何东西都还是 false。所以这一次读预置是谓词的一个**推论**，不是第二份谓词——
                // 谓词没被复制，它仍然只在 shouldCopyGeoAsset 一处定义，这里只是不去付那次读的代价。
                // 付的代价是实的：2.4MB + 0.2MB 整份读进内存然后扔掉，而这条路径每次冷启动都跑，
                // 而且 EntryAbility 与 VpnAbility 各跑一次。
                continue;
            }
            const bytes = readPresetBytes(context, preset.rawPath);
            if (!shouldCopyGeoAsset(force, bytes !== undefined, targetExists)) {
                if (force) {
                    // 用户点的是"替换"，而包里那一份读不出来：磁盘一个字都不会动。
                    // 这跟"存在就不更新"不是一回事，**必须报失败**——否则下面那句
                    // `ok = failedCount === 0` 会拿着 copiedCount=0 回 true，
                    // 设置页照样弹一句"分流数据已替换"，而用户下次看还是旧数据。
                    recordFailure(result, preset.name, `preset '${preset.rawPath}' is not available`);
                }
                // 否则：目标已存在而这次不是强制替换，这就是"存在就不更新"，不是失败。
                continue;
            }
            if (bytes === undefined) {
                // 走不到：谓词在预置不可用时必为 false。留着是为了那条判定将来变了
                // 也不会把 undefined 塞进写入实现。
                recordFailure(result, preset.name, `preset '${preset.rawPath}' is not available`);
                continue;
            }
            if (writePresetToTarget(preset, bytes)) {
                result.copiedCount++;
                Logger.Info(TAG, `${force ? 'replaced' : 'created'} '${preset.name}' at '${target}'`);
            } else {
                recordFailure(result, preset.name, `failed to write '${target}'`);
            }
        }
    } catch (error) {
        // 兜底：这两条入口的调用点在 EntryAbility.onCreate 与 VpnAbility 起内核之前，
        // 抛出去等于让冷启动失败，而 geo 缺失最多是两条直连规则落空。
        Logger.Error(TAG, `geo asset run failed: ${JSON.stringify(error)}`);
        recordFailure(result, 'geo', 'unexpected failure while preparing the preset assets');
    }
    result.ok = result.failedCount === 0;
    return result;
}

export namespace GeoStore {
    /**
     * 冷启动用（force=false）：目标不存在才创建，已存在就完全不碰。
     * EntryAbility 与 VpnAbility 各调一次不是冗余——用户可以直接在系统设置里开 VPN，
     * 那条路径不经过 EntryAbility。两进程同一沙箱，重复调用只多付一次 stat 与一次读预置。
     */
    export async function ensureGeoAssets(context: common.Context): Promise<IGeoAssetRunResult> {
        return runPreset(context, false);
    }

    /** 设置页用（force=true）：无视目标是否存在，用内置那份覆盖。这是"存在就不更新"唯一的更新出口。 */
    export async function replaceGeoAssets(context: common.Context): Promise<IGeoAssetRunResult> {
        return runPreset(context, true);
    }

    /** 两份数据的现状 + 包里有没有那一份，供设置页展示那几行。 */
    export async function readGeoAssetStates(context: common.Context): Promise<IGeoAssetState[]> {
        // 列一次目录，而不是把两份 .dat 各整份读进来只为填两个布尔：这条路**每次进设置页都跑**，
        // 按数据体积付费不划算（2.4MB + 0.2MB）。判据的差别写在 IGeoAssetState.presetAvailable 上。
        const names = listPresetNames(context);
        const states: IGeoAssetState[] = [];
        for (const preset of GEO_ASSETS) {
            const target = targetPathOf(preset);
            const stat = statOf(target);
            states.push({
                presetPath: preset.rawPath,
                targetPath: target,
                name: preset.name,
                presetAvailable: names.includes(rawFileNameOf(preset)),
                targetExists: stat !== undefined,
                targetSize: stat !== undefined ? stat.size : 0,
                targetMtimeMs: stat !== undefined ? geoMtimeToEpochMs(stat.mtime) : 0
            });
        }
        return states;
    }

    /** 内置数据的版本、日期与署名（sidecar）。读不出或解不开都回 available=false。 */
    export async function readPresetMeta(context: common.Context): Promise<IGeoPresetMeta> {
        return readMetaOf(readPresetBytes(context, GEO_PRESET_INFO_RAW_PATH));
    }

    /**
     * "读不出来"时那份 meta。给页面当初值用：IGeoPresetEntry 有九个字段、要两份，
     * 在页面里手拼一遍的话，将来加字段就会拼出少一个键的字面量（ArkTS 会当场报错，
     * 但那是编译错误而不是"默认值不对"，而这里的写法让它根本不需要跟着改）。
     */
    export function emptyPresetMeta(): IGeoPresetMeta {
        return unreadablePresetMeta();
    }

    /**
     * 用例把落点指到自建的沙箱临时目录，免得盖掉设备上那两个 .dat（那可能是用户正在用的数据）。
     * 空串 = 用 GEO_ASSETS 里那两条原值，与 targetDirOverride 的表示法一致——所以它与
     * resetTargetDirForTest() 等价，后者只是 afterAll 里读得懂的那个写法。
     * （ConfigManager.setConfigDirForTest 对空串是"拒绝"，这里刻意不同：那边的空目录会拼出
     * '/groups.json' 这种坏路径，这边空串有明确含义。）
     */
    export function setTargetDirForTest(dir: string): void {
        targetDirOverride = dir;
    }

    /** 指回 GEO_ASSETS 里那两条沙箱常量。用例的 afterAll 要调它。 */
    export function resetTargetDirForTest(): void {
        targetDirOverride = '';
    }
}