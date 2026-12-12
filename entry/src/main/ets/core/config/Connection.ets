// SPDX-License-Identifier: GPL-3.0-or-later

/**
 * **connections.json**（连接索引）里一条记录的活状态类。
 *
 * 三份东西各在一处，别混：这条记录只有 id / name / tags / metadata；正文在
 * `connections/<id>.json`（路径词汇是 BackupModel 的 `connectionConfigPath`）；组与成员 id 在
 * groups.json。索引从 groups.json 拆出来之后，这个类就是那份索引文件的条目形状——ConfigModel 里的
 * `ConnectionsIndexRoot`（读盘与渲染）与 `ConfigModel.connections` 那张 Map 用的都是这里的实例，
 * Home 的行缓存按 id 复用的也是同一个实例。所以改名之类的写法是**改这个实例的 `@Trace`**，
 * 不是换新对象（AGENTS.md §8：换新实例 + 换 Repeat 键值才会重画那一行）。
 */

import Logger from "../../utils/Logging";
import { ISerializable } from "../common/ISerializable";
import { ConfigMetadata } from "./ConfigMetadata";
import { IConnectionTag, normalizeTags } from "./ConnectionTags";

const TAG = 'config/Connection';

/**
 * 索引上的活状态类。`tags` 是这一版加上的独立字段（docs/plan-connection-index-and-tags.md §4）：
 * 派生 tag 只由 ConfigModel 在"同一次操作产出新正文"时刷新，用户手加的 `Manual` 永不被自动改动。
 *
 * 一件事写在这里，免得后人改错那处：**`Protocol` tag 只从正文算，与 `metadata` 里那个 `'protocol'`
 * key 没有关系**——两边互不读写，`ConfigMetadata` 与它的白名单一字未动（它内部是
 * `Map<string, string>`，也装不了 `{type, value}` 这种对象数组）。tag 的数据规则全在
 * core/config/ConnectionTags.ts，这个文件只负责把它读回来。
 */
@ObservedV2
export class Connection extends ISerializable {
    id: string = '<unknown>';
    @Trace name: string = '<unknown>';
    /** 默认空数组：没有 tag 与"这个字段还没写出来"在磁盘上是同一个形状，读回来也是同一个值。 */
    tags: IConnectionTag[] = [];
    metadata: ConfigMetadata = new ConfigMetadata();

    constructor() {
        super('Connection')
    }

    protected doFill(input: object): void {
        this.id = input['id'] as string;
        this.name = input['name'] as string;
        this.tags = readTags(input['tags']);
        this.metadata.Fill(input['metadata']);
    }

    protected doSerialize(): object {
        let result: object = new Object();
        result['id'] = this.id;
        result['name'] = this.name;
        // 始终以数组落盘（没有 tag 也写 `"tags": []`）：这份文件要自描述，读侧不必猜"缺这个键算什么"。
        // 字段顺序就是索引文件里的顺序（docs §2.2 的 id / name / tags / metadata），
        // 逐字往返能成立是因为它只在这一处定义。
        result['tags'] = this.tags;
        result['metadata'] = this.metadata.Serialize();
        return result;
    }
}

/**
 * 读索引条目上的 `tags`。磁盘是人也能改的文件，所以逐项验：不是数组就当没有（空），
 * 项不是对象、或 type/value 不是字符串的整项丢掉——与备份层 readConnectionTags 的形状判定同一套。
 * 剩下的交给 `normalizeTags`：**读盘与写入走的是同一个函数**，这里不再判"哪个 type 能重复、按什么排"。
 *
 * 被丢掉的那几条要在这里出声：去重与丢弃的规则在纯层 ConnectionTags.ts，而那个文件按约定不写日志
 * （纯 `.ts` 不 import 带 hilog 的 `.ets`，与 KernelFault 同一个切法）；读盘就是它的边界。
 * 不报的话，用户下次看到的就是"我加的 tag 少了一条"，一点线索都没有。
 * 项上的额外字段（人手加进去的）不在 IConnectionTag 的形状里，读回来就没了——tag 只有 type/value
 * 两个字段是契约，与 metadata 那条"未知 key 照样保留"不是一回事。
 */
function readTags(rawTags: Object | undefined): IConnectionTag[] {
    const items = Array.isArray(rawTags) ? rawTags as object[] : [];
    const read: IConnectionTag[] = [];
    for (const item of items) {
        const fields = item as Record<string, Object | undefined>;
        const type = fields['type'];
        const value = fields['value'];
        if (typeof type !== 'string' || typeof value !== 'string') {
            continue;
        }
        read.push({ type: type, value: value });
    }
    const normalized = normalizeTags(read);
    if (normalized.length < read.length) {
        Logger.Warn(TAG, `dropped ${read.length - normalized.length} invalid or duplicate tag entries in the connection index`);
    }
    return normalized;
}
