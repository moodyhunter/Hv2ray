// SPDX-License-Identifier: GPL-3.0-or-later

/**
 * 预置 geo 数据的全部**决策**：包里哪一份、落到沙箱哪里、这一次要不要写、内置数据是哪一版。
 * 这里没有任何副作用——不读文件、不取 context、不写日志、不 import 任何系统 API——所以整份判定
 * 能在不碰设备状态的情况下被用例覆盖。切法照 core/vpnlaunch/ 的 LaunchModel / VpnLauncher 与
 * core/backup/ 的 Model / Store；副作用都在 GeoStore.ets。
 *
 * 为什么需要这一层：路由规则里那两条 geo 直连规则（core/config/Generation.ets 的 addRules）按
 * GEOSITE_PATH / GEOIP_PATH 指文件，而**全仓原先没有任何一处创建它们**——新装的机器上这两条规则
 * 指向不存在的文件。目标路径继续用 ConfigTags 那两条常量，所以 Generation / LaunchModel /
 * ConfigTags / LaunchPlan.test.ets 全都不需要改。
 *
 * 三条取舍（照做，写在这里是因为将来有人找不到方向）：
 * 1. **自动路径不升级数据。** 应用升级换了内置数据，老用户那份仍留着，唯一出口是设置页那个
 *    "替换为内置数据"按钮（force=true）。这是刻意的：否则将来有人收到"某些国内域名没走直连"
 *    的反馈，会以为数据是最新的。
 * 2. **本地 mtime 不是版本。** 它证明的是"这份文件何时落到这台机器上"，能被"清数据后重拷"刷成今天。
 *    真要判断版本一致性得比 sha256（sidecar 里已经存下来了，将来要用不用改数据格式），本次不做。
 * 3. **坏文件不自愈。** 半拷已被 GeoStore 的 tmp + rename 挡住；人为损坏挡不住，同样由设置页那个
 *    按钮兜。
 */
import { GEOSITE_PATH, GEOIP_PATH } from '../config/ConfigTags';

/**
 * 一份预置资产：包里哪一份、落到沙箱哪里。
 * rawPath 是**相对 resources/rawfile 且不带前导斜杠**的路径（getRawFileContentSync 的要求），
 * targetPath 是内核要的那个沙箱绝对路径，两者不同源、不能互相推导。
 */
export interface IGeoAssetPreset {
    rawPath: string;
    targetPath: string;
    /** 展示用文件名，如 'geosite.dat'；GeoStore 拿它在使用例目录里重建落点。 */
    name: string;
}

/**
 * 预置数据在包里的子目录（相对 resources/rawfile、**不带前导斜杠**——getRawFileListSync 的要求）。
 *
 * 它存在的理由是"列目录"这条路：GeoStore 判断"包里有没有这一份"时列一次 `geo/` 就够，
 * 不必把 2.4MB + 0.2MB 整份读进来。而列目录用的目录名必须与下面 rawPath 里那一段是同一个地方，
 * 否则列的和读的就不是同一处——所以两份 rawPath 与 sidecar 路径都由这一个常量拼出来，
 * 纯用例再钉一遍"每一项 rawPath 都以 GEO_PRESET_DIR + '/' 开头"。
 */
export const GEO_PRESET_DIR = 'geo';

/** sidecar 在包里的位置。它不是数据，只是"内置数据是哪一版"的说明书，坏了不影响拷数据。 */
export const GEO_PRESET_INFO_RAW_PATH = `${GEO_PRESET_DIR}/source.json`;

/** 写入的中间文件后缀：先写 `<目标>.tmp` 再 rename 到目标，见 GeoStore。 */
export const GEO_ASSET_TMP_SUFFIX = '.tmp';

/**
 * 随包预置的三份数据（两份 .dat + 一份 sidecar 元信息在 resources/rawfile/geo/ 下）。
 * 只装 cn 变体：Generation.addRules() 只用 code: 'cn'，全量 geoip/geosite 是 33MB，纯付包体。
 * targetPath 取自 ConfigTags，改这里不改那里就是静默的路由错误。
 */
export const GEO_ASSETS: IGeoAssetPreset[] = [
    { rawPath: `${GEO_PRESET_DIR}/geosite.dat`, targetPath: GEOSITE_PATH, name: 'geosite.dat' },
    { rawPath: `${GEO_PRESET_DIR}/geoip.dat`, targetPath: GEOIP_PATH, name: 'geoip.dat' }
];

/**
 * 本次要不要写这一份。两个入口的**唯一**差别就是这个 force：
 * - 冷启动 force=false：目标不存在才创建，已存在就完全不碰（不比对版本、不随应用升级重拷）；
 * - 设置页 force=true：无视目标是否存在，用内置那份覆盖。
 * 预置本身读不出来时两者都不写：写出一份空的 .dat 比不写更糟——内核会拿它当"没有域名可直连"。
 */
export function shouldCopyGeoAsset(force: boolean, presetAvailable: boolean, targetExists: boolean): boolean {
    return presetAvailable && (force || !targetExists);
}

/**
 * fs.Stat 的 mtime 是**秒**（SDK 注释：number of seconds elapsed since 1970），
 * 而界面那个 formatEpochMs 收毫秒。换算收在这里是为了能被纯用例钉住：写错的表现是显示 1970 年，
 * 一眼能看出来，但用例比肉眼靠得住。
 */
export function geoMtimeToEpochMs(mtimeSeconds: number): number {
    if (mtimeSeconds <= 0) {
        return 0;
    }
    return mtimeSeconds * 1000;
}

/** sidecar（source.json）里一份数据的条目。字段名是界面关心的那一层，不是 JSON 里的原名。 */
export interface IGeoPresetEntry {
    /** 上游 release tag，如 domain-list-community 的 '20261210040053'。 */
    tag: string;
    publishedAt: string;
    /** 数据文件的 sha256。本次不拿它做判定，存下来是为了将来要比时不用改数据格式。 */
    sha256: string;
    sizeBytes: number;
    license: string;
    /**
     * 上游仓库名，如 'v2fly/geoip'。署名那一行显示它——**不在代码里写死**：
     * 换数据时署名要跟着 sidecar 走，写死的话换了上游还在显示旧名字，而且看不出来。
     */
    sourceRepo: string;
    /**
     * 许可证正文的链接。当前**不渲染**：那一行已经把仓库名和许可证名摆在一起了，再挂两条 URL
     * 会把它撑到换三四行。留在这里的理由与 sha256 相同——将来要显示时不用改数据格式。
     */
    licenseSource: string;
    /**
     * 底下那份数据的许可证（只有 geoip 有：v2fly 的 geoip 本身是 CC-BY-SA，
     * 而它底下的 IP 数据来自 DB-IP，是另一份许可）。缺失就是空串，界面跳过那一段。
     */
    underlyingDataLicense: string;
    /** 同上，底下那份数据的出处说明。 */
    underlyingDataSource: string;
}

/**
 * source.json 解出来的形状，界面拿来显示"内置数据是哪一版"。
 * 只显示本地时间，用户无从判断该不该点替换——两者并排，含义才是"我这份是不是早于内置那份"。
 */
export interface IGeoPresetInfo {
    generatedAt: string;
    geosite: IGeoPresetEntry;
    geoip: IGeoPresetEntry;
}

/**
 * 取一个字符串字段。缺失或类型不对就回空串：sidecar 是手工换数据时写的说明书，
 * 少写一项不该让整栏"内置数据是哪一版"变成"未知"。
 */
function readStringField(block: Record<string, Object>, key: string): string {
    const value: Object | undefined = block[key];
    if (value === undefined || value === null) {
        return '';
    }
    if (typeof value !== 'string') {
        return '';
    }
    return value;
}

/** 取一个数字字段，兜底同 readStringField（回 0）。 */
function readNumberField(block: Record<string, Object>, key: string): number {
    const value: Object | undefined = block[key];
    if (value === undefined || value === null) {
        return 0;
    }
    if (typeof value !== 'number') {
        return 0;
    }
    return value;
}

/** 取一个嵌套对象字段；缺失或不是对象都回 undefined，由调用方决定那算不算"整份读不出"。 */
function readObjectField(block: Record<string, Object>, key: string): Record<string, Object> | undefined {
    const value: Object | undefined = block[key];
    if (value === undefined || value === null) {
        return undefined;
    }
    if (typeof value !== 'object') {
        return undefined;
    }
    return value as Record<string, Object>;
}

/** 把一个 sidecar 条目映射到界面用的形状。JSON 里的键名只出现在这里。 */
function readPresetEntry(block: Record<string, Object>): IGeoPresetEntry {
    return {
        tag: readStringField(block, 'release_tag'),
        publishedAt: readStringField(block, 'release_published_at'),
        sha256: readStringField(block, 'sha256'),
        sizeBytes: readNumberField(block, 'size_bytes'),
        license: readStringField(block, 'license'),
        sourceRepo: readStringField(block, 'source_repo'),
        licenseSource: readStringField(block, 'license_source'),
        underlyingDataLicense: readStringField(block, 'underlying_data_license'),
        underlyingDataSource: readStringField(block, 'underlying_data_source')
    };
}

/**
 * 解 sidecar 正文。空串、解不开、顶层不是对象、`geosite` / `geoip` 任一块缺失或不是对象都回
 * undefined（少了任一块就没有对比基准，界面显示"未知"）；块内的单个字段缺失或类型不对只让那一项
 * 变空串/0，**不让整份解析失败**。
 * 这里任何输入都不许抛，照 core/vpnlaunch/LaunchModel.ets 的 parseLaunchPayload 的样子写：
 * 调用它的是设置页刷新展示的那一步，抛出去就等于整栏崩掉。
 */
export function parsePresetInfo(text: string): IGeoPresetInfo | undefined {
    if (text.length === 0) {
        return undefined;
    }
    try {
        const root = JSON.parse(text) as Record<string, Object>;
        if (!root) {
            // 'null'、'0'、'""' 都走到这儿：在 null 上取属性是会抛的，先挡掉。
            return undefined;
        }
        // 顶层是数组时下面两次取键都是 undefined，同样落到这个 return——不必单独判 Array.isArray。
        const geositeBlock = readObjectField(root, 'geosite');
        const geoipBlock = readObjectField(root, 'geoip');
        if (geositeBlock === undefined || geoipBlock === undefined) {
            return undefined;
        }
        return {
            generatedAt: readStringField(root, 'generated_at'),
            geosite: readPresetEntry(geositeBlock),
            geoip: readPresetEntry(geoipBlock)
        };
    } catch (error) {
        return undefined;
    }
}