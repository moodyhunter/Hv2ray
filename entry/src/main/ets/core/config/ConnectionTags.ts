// SPDX-License-Identifier: GPL-3.0-or-later

/**
 * 连接 tag 的**词汇与数据规则**（docs/plan-connection-index-and-tags.md §4）。
 *
 * 放在纯 `.ts` 里的理由与 ConfigRecords.ts / KernelFault.ts 一样：ConfigModel.ets（写索引的一侧）和
 * pages/（显示 tag 的一侧）都要用同一份判定，而界面侧不许自己再写一遍"哪个 type 能重复、按什么顺序排"。
 * 这个文件只 import `./Config` 的纯类型，不 import fs / hilog / application / 网络 / BuildProfile，
 * 也不 import Logger——本仓的纯 `.ts` 一律不 import `.ets`（那样就把 hilog 拖进来了），
 * 所以**这里不写日志**：归一化丢了多少条由读盘那一侧（core/config/Connection.ets 的 doFill）出声，
 * 与 KernelFault 那种"判定在纯层、副作用在外面"是同一个切法。
 *
 * 一件事必须说白：**`derivedTagsOf` 不在这里**，它在 ConfigModel.ets（名字与签名就是下面契约里那一份）。
 * 派生 tag 要读的是正文里的主出站，而那两处判定——"主出站的端点怎么取"（`primaryEndpoint`）和
 * "什么算字面量 IP"（`addressFamily`）——是 ConfigModel 私有的，AGENTS.md §0.3 的硬规矩是这类判定
 * 只在一个文件里有一份。把它们导出给本模块用会形成 ConfigModel ↔ ConnectionTags 的循环 import
 * （ConfigModel 本来就要用这里的归一化与词汇），而纯 `.ts` import `.ets` 又是这个仓库没有先例的做法
 * （ConfigRecords.ts / WgParams.ts / KernelFault.ts 都只 import 纯 `.ts`）。
 * 所以这里的分工是：**"哪些 type 是派生的"（数据词汇，就在 DERIVED_TAG_TYPES）留在这里；
 * "派生值怎么从正文算"（`DERIVED_TAG_SOURCES` + `derivedTagsOf`）留在 ConfigModel**。扩展一个派生类型
 * = 这里加 type（TAG_TYPE_ORDER 与 DERIVED_TAG_TYPES 各一行）+ ConfigModel 的注册表加一行取值；
 * 用例 every_declared_derived_type_is_produced_and_reported_as_derived 钉住两份清单不会各自漂。
 *
 * 为什么用 string 常量 + 清单而不是 enum：`tags` 要落 JSON，enum 反序列化没有编译期保证；而且必须能
 * 原样保留不认识的历史 type——本仓对 ConfigMetadata 已经是这条规则（磁盘上的未知字段不能在读回时消失）。
 */

import { ConfigRoot } from './Config';

/** 一条 tag：类型 + 值。形状固定就这两个字段（索引里落盘的就是它，备份层按同一形状原样搬运）。 */
export interface IConnectionTag {
    type: string;
    value: string;
}

/** 派生：主出站地址的族属。值域 '4' | '6' | 'domain'（'domain' 落盘但界面按展示表关掉，docs D8）。 */
export const TAG_TYPE_ADDRESS_FAMILY = 'AddressFamily';
/** 派生：正文主出站的协议名，原样。与 Connection.metadata 里的 'protocol' key 无关，互不读写。 */
export const TAG_TYPE_PROTOCOL = 'Protocol';
/** 用户输入。唯一允许多值的类型。 */
export const TAG_TYPE_MANUAL = 'Manual';

/** AddressFamily 的三个取值里"有 address 但不是字面量 IP"那一个（域名、写坏的 IP 都算）。 */
export const TAG_VALUE_DOMAIN = 'domain';

/** 只有这里列出的类型可以重复出现；其余类型（含未知 type）每个 type 最多一条。 */
export const MULTI_VALUE_TAG_TYPES: string[] = [TAG_TYPE_MANUAL];

/** 落盘与展示的稳定顺序。未知 type 排在这之后并保持它们在输入里的相对顺序。加新类型在这里加一行。 */
export const TAG_TYPE_ORDER: string[] = [TAG_TYPE_ADDRESS_FAMILY, TAG_TYPE_PROTOCOL, TAG_TYPE_MANUAL];

/**
 * 派生类型：从正文算出来，任何刷新都只换这一部分；**不在这里的 type 一律当可编辑 tag**（含未知 type），
 * 所以扩展类型不需要迁移数据。与 ConfigModel.ets 的 DERIVED_TAG_SOURCES 必须同集合——那边每加一行
 * 这里也要加一行，用例 `every_derived_type_is_reported_as_derived` 钉着这件事。
 */
export const DERIVED_TAG_TYPES: string[] = [TAG_TYPE_ADDRESS_FAMILY, TAG_TYPE_PROTOCOL];

/**
 * 一个派生来源：只说"这个 type 的值怎么从正文里取"。**返回空串 = 这一条说不出，不打这个 tag**
 * （没有正文、端点读不出，都走这一支；不猜一个值贴上）。实现放在 ConfigModel.ets，理由见文件头。
 */
export interface IDerivedTagSource {
    type: string;
    valueOf(content: ConfigRoot): string;
}

/** 这个 type 是派生的吗（派生的不许被界面/用户改，也不参与 manual）。 */
export function isDerivedTagType(type: string): boolean {
    return DERIVED_TAG_TYPES.indexOf(type) >= 0;
}

function isMultiValueTagType(type: string): boolean {
    return MULTI_VALUE_TAG_TYPES.indexOf(type) >= 0;
}

/**
 * 一条 tag 的稳定键。(type,value) 都带长度前缀，所以这个串是单射的：值里出现分隔符也不会和
 * 另一组 (type,value) 撞上——那正是 tagsSignature 要的性质。
 */
function tagKeyOf(tag: IConnectionTag): string {
    return `${tag.type.length}|${tag.type}|${tag.value.length}|${tag.value}`;
}

/**
 * 取出一条 tag 里可用的那两份。类型上已经是 string，运行时不一定是：磁盘上人改过、别的工具写过，
 * 只有 typeof 这一道挡得住 "value": 7 这种形状。空 type / 空 value 也在这里丢：
 * 空值在界面上就是一个空胶囊，在索引里就是一条没有信息量的记录。不做 trim、不规范化大小写——
 * tag 的值就是用户写进去的那串，改它归界面。
 */
function asTag(raw: IConnectionTag): IConnectionTag | undefined {
    if (typeof raw !== 'object' || raw === null) {
        return undefined;
    }
    if (typeof raw.type !== 'string' || typeof raw.value !== 'string') {
        return undefined;
    }
    if (raw.type.length === 0 || raw.value.length === 0) {
        return undefined;
    }
    return { type: raw.type, value: raw.value };
}

/**
 * 归一化：唯一性 / 去重 / 排序。**读盘与写入走的是同一个函数**（docs §4），两处各写一遍就是
 * "备份里带着、读回来没了"那一类坑。规则全部数据驱动，没有按具体 type 的 if：
 *  - 空串、非字符串的 type/value：整条丢掉；
 *  - 派生类型与未知类型：每个 type 最多一条，留第一条（多余的丢弃，调用方按数量差出声）；
 *  - 多值类型（只有 Manual）：按 (type,value) 去重，并保持写入序——用户加的先后顺序就是显示顺序；
 *  - 输出顺序：先 TAG_TYPE_ORDER，其中没出现的 type 一律排在这些已知类型之后，按它们在输入里的
 *    相对顺序（未知 type 原样保留，不因为读不懂就消失）。
 * 输入数组不被改动，返回的总是新数组。
 */
export function normalizeTags(tags: IConnectionTag[]): IConnectionTag[] {
    const buckets: Map<string, IConnectionTag[]> = new Map();
    const takenPairs: Set<string> = new Set<string>();

    for (const raw of tags) {
        const tag = asTag(raw);
        if (tag === undefined) {
            continue;
        }
        const bucket = buckets.get(tag.type);
        if (bucket === undefined) {
            buckets.set(tag.type, [tag]);
            takenPairs.add(tagKeyOf(tag));
            continue;
        }
        if (!isMultiValueTagType(tag.type)) {
            continue;
        }
        const key = tagKeyOf(tag);
        if (takenPairs.has(key)) {
            continue;
        }
        takenPairs.add(key);
        bucket.push(tag);
    }

    const result: IConnectionTag[] = [];
    for (const type of TAG_TYPE_ORDER) {
        appendBucket(result, buckets, type);
    }
    // Map 的迭代顺序就是第一次出现的顺序，所以未知 type 天然保持原相对序。
    for (const type of Array.from(buckets.keys())) {
        if (TAG_TYPE_ORDER.indexOf(type) < 0) {
            appendBucket(result, buckets, type);
        }
    }
    return result;
}

function appendBucket(target: IConnectionTag[], buckets: Map<string, IConnectionTag[]>, type: string): void {
    const bucket = buckets.get(type);
    if (bucket === undefined) {
        return;
    }
    for (const tag of bucket) {
        target.push(tag);
    }
}

/** 一份 tag 里可编辑（非派生）的那一半。刷派生之前先取它，manual 就不会被自动改动（docs §3 不变量 3）。 */
export function manualTagsOf(tags: IConnectionTag[]): IConnectionTag[] {
    const manual: IConnectionTag[] = [];
    for (const tag of tags) {
        if (!isDerivedTagType(tag.type)) {
            manual.push(tag);
        }
    }
    return normalizeTags(manual);
}

/**
 * 换掉派生、留下手工。`manual` 是调用方从现有 tag 里取出的那一半（传整份也行——派生类型在这一步
 * 会被丢掉，所以"手写的 AddressFamily"不会顶掉正文里算出来的那个）；`derived` 是新正文算出来的派生值。
 * 结果仍然过 normalizeTags：顺序与去重规则只有一份定义。
 */
export function mergeTags(manual: IConnectionTag[], derived: IConnectionTag[]): IConnectionTag[] {
    const merged: IConnectionTag[] = manualTagsOf(manual);
    for (const tag of derived) {
        merged.push(tag);
    }
    return normalizeTags(merged);
}

/**
 * 同一份 tag 集合吗？与顺序无关（先两边各自归一化，再比排过序的键）——
 * 界面用它判"这一行显示的还是不是当前那份 tag"，只多一条重复项、只换个排列都不该让一行重建。
 */
export function sameTagSet(a: IConnectionTag[], b: IConnectionTag[]): boolean {
    return tagsSignature(normalizeTags(a)) === tagsSignature(normalizeTags(b));
}

/**
 * 一份 tag 的稳定签名：同一个集合不管什么顺序都是同一个串（AGENTS.md §8：重画只认"换新实例 + 换
 * Repeat 键值"，键值要的就是这个性质）。含长度前缀的键 + 排序，所以不会有两个不同的集合撞进同一个串。
 */
export function tagsSignature(tags: IConnectionTag[]): string {
    const keys: string[] = [];
    for (const tag of tags) {
        const valid = asTag(tag);
        if (valid !== undefined) {
            keys.push(tagKeyOf(valid));
        }
    }
    keys.sort((left: string, right: string): number => {
        if (left === right) {
            return 0;
        }
        return left < right ? -1 : 1;
    });
    return keys.join(',');
}
