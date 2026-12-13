import { application } from "@kit.AbilityKit";
import { DEBUG } from "BuildProfile";
import Logger from "../../utils/Logging";
import fs from '@ohos.file.fs';
import {
    CONNECTIONS_DIR,
    CONNECTIONS_INDEX_FILE,
    connectionConfigPath,
    connectionIdOfConfigPath,
    GROUPS_FILE,
    IBackupFileEntry,
    SETTINGS_FILE
} from "../backup/BackupModel";
import { ConfigRoot } from "./Config";
import { readFullFile, writeTextFile } from "./ConfigCommon";
import { ConfigModel, endpointFamilyOf, IConfigChanges, IGroupRemovalPlan, parseRecordText } from "./ConfigModel";
import {
    DEFAULT_GROUP_ID,
    IGroup,
    IImportedConnection,
    IImportSummary,
    SUBSCRIPTION_GROUP_ID,
    SubscriptionType
} from "./ConfigRecords";
import { Connection } from "./Connection";
import { StartupSettings } from "./StartupSettings";
import { LaunchMode } from "../vpnlaunch/LaunchModel";
import { WireGuardSettings } from "./WgSettings";

const TAG = 'config/ConfigManager';
const CONFIG_FILES_PATH_PREFIX = DEBUG ? 'config-debug' : 'config';

// 这几个类型和两个兜底组 id 现在定义在 ConfigRecords.ets（那一层的界线是不 import 系统 API 与
// native；决策层与界面都要用，决策层不能 import 这个带 fs 的文件）。从这儿转出去：调用方的 import 语句不用改。
export { IImportedConnection, IImportSummary, DEFAULT_GROUP_ID, SUBSCRIPTION_GROUP_ID,
    SubscriptionType } from "./ConfigRecords";

/** 删组的结果。界面要用 removedConnections 说明"顺带删掉了几条连接"，所以不止给一个布尔。 */
export interface IGroupRemovalResult {
    /** false = 组不存在，或是 default/subscription 这类兜底组（删了会被补回来）。 */
    ok: boolean;
    removedConnections: string[];
    /** 落盘是否成功。与其余改动一致：内存已经改了，失败只记日志。 */
    persisted: boolean;
}

/** 建组的结果。id 为空串 = 名字不合法；复用同名组时 persisted 恒为 true（那次没有写盘）。 */
export interface IGroupCreateResult {
    id: string;
    persisted: boolean;
}

/**
 * Notified whenever the in-memory group/connection set changes, so UI that keeps a
 * derived view of it (the group list on the Home page) can rebuild that view.
 */
export type ConfigChangeListener = () => void;

/**
 * 配置的文件读写后端 + 进程内单例。这里只剩五件事：定路径、读正文、把 ConfigModel 生成的写计划
 * 落盘、通知界面，以及持有那份**只在进程内**的连接族属缓存（族属是从正文里算出来的派生值，
 * 不落盘，因此它的失效点全部在本层，不扩到磁盘格式里去）。所有决策与记录格式在
 * core/config/ConfigModel.ets——与 core/backup/ 的 Model/Store、core/vpnlaunch/ 的 Model/Launcher
 * 同一个切法。
 *
 * 公共 API 与拆分前一字不改，包括返回值语义：布尔表示"落盘是否成功"，不是"内存改没改"；
 * 失败只记日志，文案由界面自己决定。@Trace 的活状态现在在 model 里，这里只把同一个实例交出去——
 * Home 的行缓存按 id 复用连接实例（见 pages/components/HomeCommon.ets）。
 */
@ObservedV2
export class ConfigManagerImpl {
    private configPathBase: string = '/data/storage/el2/base/files/' + CONFIG_FILES_PATH_PREFIX;
    // id 生成器注入给模型：界面上要不可猜的随机串，ConfigModel.test.ets 里要给确定序列。
    private model: ConfigModel = new ConfigModel(generateRandomString);
    private listeners: ConfigChangeListener[] = [];
    /**
     * 每条连接的族属（connId → 'IPv4' / 'IPv6' / 空串）。它是从 connections/<id>.json 里算出来的
     * 派生值，**不落盘**：groups.json 与 connections.json 里都不加字段，备份格式也不动，所以还原之后只能重算。
     * 失效规则只有一条：正文被写进来就跟着更新（正文就在手上，删条目等于下一次白读一遍盘）、
     * 正文被删掉就清条目、loadConfigurations / reloadConfigurations 让磁盘重新成为准时整片清空。
     * 只改名字、归属、订阅槽的改动不动正文，因此也不动这份缓存。
     */
    private familyByConnection: Map<string, string> = new Map();
    /**
     * 正在跑的那一次 loadConfigurations()，没在跑就是 undefined。只给 whenLoaded() 用。
     * 它在 loadConfigurations() 的**同步前缀**里被赋值（见那个方法），所以只要
     * EntryAbility.onCreate 已经调用过 loadConfigurations，这里就一定看得见它——
     * 那条"同步前缀"是 whenLoaded 能成立的全部理由，别把赋值挪到某个 await 之后。
     */
    private loadPromise: Promise<void> | undefined = undefined;

    constructor() {
        try {
            const context = application.getApplicationContext();
            this.configPathBase = context.filesDir + '/' + CONFIG_FILES_PATH_PREFIX;
        } catch (error) {
            Logger.Error(TAG, `failed to get filesDir, using '${this.configPathBase}'`);
        }
    }

    public get allGroups(): Map<string, IGroup> {
        return this.model.allGroups;
    }

    public get wireGuard(): WireGuardSettings {
        return this.model.wireGuard;
    }

    public get startup(): StartupSettings {
        return this.model.startup;
    }

    public getConnection(connId: string): Connection | undefined {
        return this.model.getConnection(connId);
    }

    public getGroupOfConnection(connId: string): IGroup | undefined {
        return this.model.getGroupOfConnection(connId);
    }

    private safeMkdir(path: string) {
        try {
            fs.mkdirSync(path, true);
        } catch (error) {
            // 13900015: already exists
            if (error.code !== 13900015) {
                Logger.Error(TAG, `failed to make configuration dir: ${JSON.stringify(error)}`);
            }
        }
    }

    /**
     * 配置目录里的相对路径全部来自 ConfigModel 用的那套词汇（GROUPS_FILE / CONNECTIONS_INDEX_FILE /
     * SETTINGS_FILE / connectionConfigPath），这里只负责拼到绝对路径。原先 ConfigManager 自己又拼了一遍
     * connections/<id>.json，两处不同源就是"备份读不到配置"的入口。
     */
    private absolutePath(relativePath: string): string {
        return this.configPathBase + '/' + relativePath;
    }

    /** 装连接正文的目录。名字与顶层那份连接索引 CONNECTIONS_INDEX_FILE（'connections.json'）只差一个字符，
     * 两者不是同一个东西：这里读的是 connections/<id>.json，索引只是 id / name / metadata 那一层。 */
    private get connectionsDir(): string {
        return this.absolutePath(CONNECTIONS_DIR);
    }

    /** 配置目录的绝对路径，备份/还原在这里读写配置文件。 */
    public get configDirPath(): string {
        return this.configPathBase;
    }

    /**
     * 把配置目录指到别处，只给真机用例用：单例的路径在构造时就定成用户的配置目录了，
     * 用例要是直接跑，就会在设备上盖掉现有的 groups.json / connections.json / connections/。
     * 换完目录要自己调 reloadConfigurations()，让内存里的分组、连接和族属缓存都跟着新目录走。
     */
    public setConfigDirForTest(dir: string): void {
        if (dir.length === 0) {
            Logger.Warn(TAG, 'refusing to point the configuration at an empty directory');
            return;
        }
        this.configPathBase = dir;
    }

    /**
     * 把赋值放在这里而不是散在调用点：`loadConfigurations()` 是 async，调用它的那一刻
     * **同步**跑到第一个 await 为止，所以只要 EntryAbility.onCreate 执行过这一行，
     * this.loadPromise 就已经设好了——whenLoaded() 正是靠这一点才能在"窗口还没建起来"
     * 的时候认出"有一次 load 正在跑"。挪到任何 await 之后都会把这个保证弄丢。
     */
    public async loadConfigurations(): Promise<void> {
        const running = this.readConfigFromDisk();
        this.loadPromise = running;
        try {
            await running;
        } finally {
            if (this.loadPromise === running) {
                this.loadPromise = undefined;
            }
        }
    }

    /**
     * 等 EntryAbility 里那一次 loadConfigurations 跑完。**没在跑就立刻返回**（不阻塞、不轮询）。
     *
     * 存在的理由是 F2 那条竞态：`loadConfigurations()` 在 `EntryAbility.onCreate` 里被 await，
     * 而框架**不保证**等它跑完才走 `onWindowStageCreate → loadContent → 首页 aboutToAppear`
     * ——onCreate 是 async 的，它后面那几个 await 与窗口 Stage 的创建是两条独立的异步链。
     * 首页的自动连接要在读盘结果上做决定（连哪一条、用什么模式），读到构造出来的默认值
     * 就等于"这个进程再也不会自动连"，读到空的索引就等于"对一条其实存在的连接说它没了"。
     * 所以调用方必须**显式等**，而不是赌 aboutToAppear 的时序。
     *
     * 这里不排队、不重试、也不代表"磁盘上的东西是对的"：它只回答"这一次 load 结束没有"。
     */
    public async whenLoaded(): Promise<void> {
        const running = this.loadPromise;
        if (running === undefined) {
            return;
        }
        await running;
    }

    private async readConfigFromDisk(): Promise<void> {
        this.safeMkdir(this.configPathBase);
        this.safeMkdir(this.connectionsDir);

        // 读的是正文，解析与推进内存归 model。connections.json 是拆出来之后的索引，老配置里没有这份
        // ——读不到就交 undefined，由 model 回退去读 groups.json 里那段 legacy 索引（两份解析彼此独立）。
        const groupsText = await this.readText(GROUPS_FILE);
        const settingsText = await this.readText(SETTINGS_FILE);
        const connectionsIndexText = await this.readText(CONNECTIONS_INDEX_FILE);
        this.model.ingestRecords(groupsText, settingsText, connectionsIndexText);

        // 族属缓存在这里作废：磁盘重新成为准，逐条重算是唯一能保证一致的做法。
        // 代价要说明白——清空之后列表上**先还是上一批连接的那些旧标记**（旧行实例还没被丢掉），
        // 界面按 familyOf 取完值之后才整片换成新值。这不是"原子"的一次到位，与 1be802e 那次
        // （靠 reload + 通知重建派生视图）的行为一致。
        this.familyByConnection.clear();
    }

    /**
     * 从磁盘重新读一遍配置。还原备份之后用它把新数据推进内存，
     * 并通知所有持有派生视图的界面重建。族属缓存由 loadConfigurations 那一步清空（这里不重复）。
     */
    public async reloadConfigurations(): Promise<void> {
        this.model.clear();
        await this.loadConfigurations();
        this.notifyChanged();
    }

    public async addConnectionToGroup(connectionName: string, groupId: string, content: ConfigRoot): Promise<void> {
        const plan = this.model.planAddConnection(groupId, connectionName, content);
        if (!plan.ok) {
            return;
        }
        // 缓存先更新再落盘：notifyChanged() 之后界面就会去取值，写失败时内存里这条也已经存在了
        // （AGENTS.md 第 8 节：写失败只记日志），按 model 给的那份正文标是当时唯一说得出的答案。
        this.cacheFamiliesOfWrites(plan.changes.writes);
        await this.applyChanges(plan.changes);
        this.notifyChanged();
    }

    /**
     * 建组。同名复用已有的组时不写盘也不通知——那一次调用没有改动任何东西。
     * 返回值把"落盘是否成功"一起带出来：原先这里把 applyChanges 的结果丢掉，界面就只能假定一定存上了；
     * 而新建一个不带订阅地址的组是没有任何其它调用能暴露这次写失败的。
     */
    public async createGroup(name: string): Promise<IGroupCreateResult> {
        const plan = this.model.planCreateGroup(name);
        if (plan.id.length === 0) {
            return { id: '', persisted: false };
        }
        if (!plan.created) {
            return { id: plan.id, persisted: true };
        }
        const persisted = await this.applyChanges(plan.changes);
        this.notifyChanged();
        return { id: plan.id, persisted: persisted };
    }

    /** 组改名。只动 groups.json 里的显示名，成员与订阅槽不变。 */
    public async renameGroup(groupId: string, name: string): Promise<boolean> {
        const plan = this.model.planRenameGroup(groupId, name);
        if (!plan.ok) {
            return false;
        }
        const persisted = await this.applyChanges(plan.changes);
        this.notifyChanged();
        return persisted;
    }

    /**
     * 设组的订阅地址与类型；空串 = 取消订阅。这里只存不抓取——抓取在 core/subscription/，
     * 它失败的时候不该把一个已经存在的订阅改掉。type 默认 Auto，让只传地址的旧调用方不受影响。
     */
    public async setGroupSubscription(groupId: string, address: string,
        type: SubscriptionType = SubscriptionType.Auto): Promise<boolean> {
        const plan = this.model.planSetGroupSubscription(groupId, address, type);
        if (!plan.ok) {
            return false;
        }
        const persisted = await this.applyChanges(plan.changes);
        this.notifyChanged();
        return persisted;
    }

    /**
     * 删组，并连带删掉只有这个组在引用的连接（含 connections/<id>.json）。
     * 返回值把删掉的连接 id 交回界面：它要说明"顺带删了几条"，这不是界面能自己算的
     * （"是不是最后一个引用"归 model 判）。
     */
    public async removeGroup(groupId: string): Promise<IGroupRemovalResult> {
        const plan: IGroupRemovalPlan = this.model.planRemoveGroup(groupId);
        if (!plan.ok) {
            return { ok: false, removedConnections: [], persisted: false };
        }
        // 只清"这个组是它最后一个引用"的那几条：别的组还在引用它，正文还在磁盘上，
        // 缓存留着既正确也省一次读盘。
        this.dropFamilies(plan.removedConnections);
        const persisted = await this.applyChanges(plan.changes);
        this.notifyChanged();
        return { ok: true, removedConnections: plan.removedConnections, persisted: persisted };
    }

    /**
     * 批量导入（订阅、机场包）：先一次性把该组的连接正文读出来交给 model 做匹配，
     * 再按它给的写计划落盘。逐条调 addConnectionToGroup 做不到"只写一次索引（connections.json 与
     * groups.json 各一份）"。
     * 时间戳在这里取（Date.now()）：model 不碰时钟，用例才能给确定值断言 subscription.updatedAt。
     */
    public async importConnections(entries: IImportedConnection[], groupId: string): Promise<IImportSummary> {
        const existingContents = await this.readGroupContents(groupId);
        const plan = this.model.planImport(groupId, entries, existingContents, Date.now());
        if (!plan.ok) {
            return plan.summary;
        }
        this.cacheFamiliesOfWrites(plan.changes.writes);
        await this.applyChanges(plan.changes);
        this.notifyChanged();
        return plan.summary;
    }

    /**
     * 读出某一组连接的正文。读不到的就不放进 Map——它的正文不可用，匹配只能当没有。
     * 每组一次，取代原先"名字没中才边扫边读"（N 条订阅最坏 O(N²) 次打开文件）。
     * 代价要说明白：按名字就能命中的常见情况原先一次都不读，现在每组读一次——
     * 一个订阅组就是几十个几 KB 的文件，换来的是匹配与写盘调度无关，可以做。
     */
    private async readGroupContents(groupId: string): Promise<Map<string, ConfigRoot>> {
        const contents = new Map<string, ConfigRoot>();
        const group = this.model.getGroup(groupId);
        if (group === undefined) {
            return contents;
        }
        for (const connId of group.connections) {
            const content = await this.loadConnectionFromFile(connId);
            if (content !== undefined) {
                contents.set(connId, content);
            }
        }
        return contents;
    }

    /**
     * 界面上那一行的族属标记：'IPv4' / 'IPv6' / 空串（空串就是什么都不显示）。只读缓存，不碰磁盘。
     * 空串**同时**表示"没算过"和"这条标不出族属"——界面这两种情况都不显示标记，所以不必分得更细；
     * 但取值之前要先走 ensureFamilies()，否则冷启动时每一条都是空串。
     */
    public familyOf(connId: string): string {
        return this.familyByConnection.get(connId) ?? '';
    }

    /**
     * 把这一批 connId 的族属取到"当前正文对应的那份值"，仅此而已——**它不回报变化**。
     * 哪一行要重画不是这一层能判的：cache 与 cache 自己比，看不见界面上显示的还是旧值。三条写入路径
     * 都在 notifyChanged() 之前就把缓存更新到新值了，界面随后调用到这里的时候每个 id 都 `has()` 命中，
     * 任何"与调用前不同"的差分必然全是空列表，而那一行还挂着旧的族属（行实例上显示的那份不会自己改）。
     * 所以比较归界面：它拿行实例上当**前显示的值**与 familyOf() 比，不同就换新实例重画那一行；
     * 这一层只保证"到这里之后取值取得到"。
     * 读不到正文（索引指向一个不存在的、或被人改坏读不出的文件）、或者标不出族属（域名节点），
     * 照样缓存空串：不缓存就等于每次配置变更都要把它们的正文重读一遍。
     * 逐条 await 而不是并发：都是同一目录里几 KB 的小文件，并发省不了时间，只会让几个回调同时在改缓存。
     * 这里不需要 pass 守卫：缓存只朝"从当前正文算出来的那份值"收敛，重叠的几轮最多是第二次全部命中缓存、
     * 什么都不做，值不会漂——只是这一层不因此替界面决定谁要重画。
     */
    public async ensureFamilies(connIds: string[]): Promise<void> {
        for (const connId of connIds) {
            if (this.familyByConnection.has(connId)) {
                continue;
            }
            const content = await this.loadConnectionFromFile(connId);
            this.familyByConnection.set(connId, endpointFamilyOf(content));
        }
    }

    /**
     * 写计划里带着新的连接正文，就把缓存直接算到那份值上，而不是删条目——正文就在手上，
     * 删掉等于下一次白读一遍盘。id 从路径反推（connectionIdOfConfigPath 与 ConfigModel 渲染正文时
     * 用的是同一套词汇），不去猜"哪条 entry 落到了哪个 id"：那是 planImport 的调度，按调用顺序去对
     * 就等于把两件本无契约关系的事钉在一起。刚渲染出来的正文解析回来，比读盘便宜得多。
     */
    private cacheFamiliesOfWrites(writes: IBackupFileEntry[]): void {
        for (const write of writes) {
            const connId = connectionIdOfConfigPath(write.path);
            if (connId === undefined) {
                continue;
            }
            this.familyByConnection.set(connId,
                endpointFamilyOf(parseRecordText(ConfigRoot, write.content, write.path)));
        }
    }

    /** 正文没了，条目也跟着清掉：留着会把一条已经不存在的连接标在界面上。 */
    private dropFamilies(connIds: string[]): void {
        for (const connId of connIds) {
            this.familyByConnection.delete(connId);
        }
    }

    public async removeConnection(connId: string): Promise<boolean> {
        const plan = this.model.planRemove(connId);
        if (!plan.ok) {
            return false;
        }
        this.dropFamilies([connId]);
        const persisted = await this.applyChanges(plan.changes);
        this.notifyChanged();
        return persisted;
    }

    public async renameConnection(connId: string, name: string): Promise<boolean> {
        const plan = this.model.planRename(connId, name);
        if (!plan.ok) {
            return false;
        }
        const persisted = await this.applyChanges(plan.changes);
        this.notifyChanged();
        return persisted;
    }

    public async moveConnection(connId: string, targetGroupId: string): Promise<boolean> {
        const plan = this.model.planMove(connId, targetGroupId);
        if (!plan.ok) {
            return false;
        }
        const persisted = await this.applyChanges(plan.changes);
        this.notifyChanged();
        return persisted;
    }

    public async updateConnectionContent(connId: string, content: ConfigRoot): Promise<boolean> {
        const plan = this.model.planUpdateContent(connId, content);
        if (!plan.ok) {
            return false;
        }
        // 这里连路径都不用反推：connId 和正文就在参数上。改完正文不重读盘就能拿到新值，靠的是这一句。
        this.familyByConnection.set(connId, endpointFamilyOf(content));
        const persisted = await this.applyChanges(plan.changes);
        this.notifyChanged();
        return persisted;
    }

    /**
     * 界面靠这里登记的监听重建派生视图（Home.refreshGroupRows）。注意 @Trace 不负责传播这些改动：
     * 三个 Map 现在在 ConfigModel 里，界面对它们没有观测关系，只有 Connection 自己的 @Trace name
     * 有作用（换实例的改动由这里通知）。新加一条改动配置的分支，别忘了调用 notifyChanged()。
     */
    public onChanged(listener: ConfigChangeListener): void {
        this.listeners.push(listener);
    }

    public offChanged(listener: ConfigChangeListener): void {
        const index = this.listeners.indexOf(listener);
        if (index >= 0) {
            this.listeners.splice(index, 1);
        }
    }

    private notifyChanged(): void {
        for (const listener of this.listeners) {
            listener();
        }
    }

    private readText(relativePath: string): Promise<string | undefined> {
        return readFullFile(this.absolutePath(relativePath));
    }

    /**
     * 执行写计划：先删后写。删除失败只记日志，不影响返回的布尔——原先 removeConnection 的返回值
     * 就只来自 groups.json 是否写成功。写失败同样只记日志，但会让布尔变成 false，由调用方决定
     * 要不要提示。顺序照 model 给的写计划走：连接正文 → connections.json → groups.json，
     * 引用方永远最后写，所以索引写成功时它指向的文件已经在磁盘上了。
     */
    private async applyChanges(changes: IConfigChanges): Promise<boolean> {
        for (const relativePath of changes.deletes) {
            try {
                await fs.unlink(this.absolutePath(relativePath));
            } catch (error) {
                Logger.Error(TAG, `failed to remove configuration file: ${JSON.stringify(error)}`);
            }
        }

        let persisted = true;
        for (const write of changes.writes) {
            if (!await writeTextFile(write.content, this.absolutePath(write.path))) {
                Logger.Error(TAG, `failed to write configuration file '${write.path}'`);
                persisted = false;
            }
        }
        return persisted;
    }

    public async loadConnectionFromFile(connId: string): Promise<ConfigRoot | undefined> {
        const relativePath = connectionConfigPath(connId);
        const text = await this.readText(relativePath);
        return parseRecordText(ConfigRoot, text, this.absolutePath(relativePath));
    }

    /**
     * 把内存里的两份索引落盘（connections.json 在前、groups.json 在后，顺序由 model 的
     * renderIndexRecords 定义）。EntryAbility.onCreate 里 loadConfigurations 之后紧接着的就是这一步，
     * 所以它同时**就是老格式 → 新格式的执行点**：冷启动把 groups.json 里那段 legacy 索引原样搬到
     * connections.json，从此 groups.json 只剩 groups；settings.json 的老形状（顶层直接是
     * WireGuard 那几个字段）也在这里改成 `{ wireguard: {...}, startup: {...} }`。
     * 两件事都没有独立的迁移器——读侧的回退通道本身就是迁移通道。
     *
     * 三条守卫，语义都来自 model 的 IIngestFlags（那是"这一轮读到了什么"的唯一现场）：
     * - **无迁移不回写**：三份文件都与内存同形（两份索引没合并过、兜底组早就在、
     *   settings.json 已经是新形状）时重写一遍只会白白打开一次 TRUNC 截断窗口
     *   （写失败 / 进程被杀都会在这一窗口里留下坏文件），所以直接返回 true。
     *   截断窗口从"每次启动"缩到"真要迁移的那一次"。
     * - **不拿空盖好数据**：任一份索引"有正文但读不出"、而内存里除了兜底组什么都没有——这正是
     *   "整份被 parseRecordText 吞成空"的现场，此时回写等于用空配置盖掉磁盘上那份（可能只是
     *   坏了一小段、人工还能救的）文件。跳过并 Error 落日志，把决定权留给人。
     *   **这一条也挡住 settings.json 的迁移**：那份文件这时候多半也读不出（同一个坏现场），
     *   而内存里的 startup 是内置默认值——与上面同一条理由，宁可下次启动再说一次。
     * - **只改形状也要回写**：settingsShapeOutdated 单独成立时（两份索引都不用动、
     *   只有 settings.json 是老形状）照样写，而且**只写那一份**——把与这次无关的两份索引
     *   也拖进来，就等于为一次改形状白开两次截断窗口。
     * 布尔的契约不变：跳过也算"落盘成功"（没有失败发生）。reloadConfigurations（还原备份后）
     * 与各 plan* 路径不走这里，守卫影响不到它们。
     */
    public async saveConfigurations(): Promise<boolean> {
        const flags = this.model.lastIngestFlags;
        if (flags.unreadableIndex && this.model.allConnections.size === 0 && this.onlyBuiltinGroupsRemain()) {
            Logger.Error(TAG, 'an index file is unreadable and memory holds nothing but the builtin groups; '
                + 'keeping the files on disk instead of overwriting them with an empty configuration');
            return true;
        }
        if (!flags.migrationNeeded && !flags.defaultsSeeded && !flags.settingsShapeOutdated) {
            Logger.Info(TAG, 'nothing to migrate at startup, skipping the index rewrite');
            return true;
        }
        const writes: IBackupFileEntry[] = [];
        if (flags.settingsShapeOutdated) {
            // settings.json **谁也不引用它**，所以放最前——与备份侧 renderBackupConfigFiles
            // 的写序同一条规矩（"引用方永远最后写"在这里退化成"没人引用就先写"）。
            // 内容是内存里那两份：wireguard 段是刚从老形状读出来的那七个字段（所以迁移不改语义），
            // startup 段是内置默认值（老文件里没有这一段，这就是"没有"该有的样子）。
            writes.push(this.model.renderSettingsRecord(this.model.wireGuard, this.model.startup));
        }
        // 两份索引只在真要动它们时才加进来："只有 settings.json 是老形状"是常态里最常见的一格
        // （索引早就迁完了），把无关的两份也拖进来就是为一次改形状白开两次截断窗口。
        // 顺序仍然由 renderIndexRecords 定（connections.json → groups.json）。
        if (flags.migrationNeeded || flags.defaultsSeeded) {
            for (const write of this.model.renderIndexRecords()) {
                writes.push(write);
            }
        }
        return await this.applyChanges({ writes: writes, deletes: [] });
    }

    /** 内存里除了兜底组（default / subscription）没有任何别的组。索引读不出时的"空现场"判定用。 */
    private onlyBuiltinGroupsRemain(): boolean {
        for (const group of this.model.allGroups.values()) {
            if (group.id !== DEFAULT_GROUP_ID && group.id !== SUBSCRIPTION_GROUP_ID) {
                return false;
            }
        }
        return true;
    }

    /**
     * 存 WireGuard 那一段。写的是**整份记录**（另一段带上内存里的当前值）：settings.json 是一整份
     * TRUNC 重写，只渲染 wireguard 那一段就会把 startup 抹成默认值。
     * 时序不变：落盘成功才推进内存，失败留旧值只记日志（返回值一律表示"落盘是否成功"）。
     * 与 saveStartupSettings 一样**不 notifyChanged**：这两段没有派生视图，界面自己就是那份数据的主人。
     */
    public async saveWireGuardSettings(settings: WireGuardSettings): Promise<boolean> {
        Logger.Info(TAG, `saveWireGuardSettings in`)
        const written = await this.applyChanges({
            writes: [this.model.renderSettingsRecord(settings, this.model.startup)], deletes: []
        });
        if (!written) {
            Logger.Error(TAG, `failed to persist ${SETTINGS_FILE}, keeping previous settings`);
            return false;
        }
        this.model.setWireGuard(settings);
        return true;
    }

    /** 存启动行为那一段。与 saveWireGuardSettings 同一时序：先落盘、成功才推进内存、失败只回 false。 */
    public async saveStartupSettings(startup: StartupSettings): Promise<boolean> {
        const written = await this.applyChanges({
            writes: [this.model.renderSettingsRecord(this.model.wireGuard, startup)], deletes: []
        });
        if (!written) {
            Logger.Error(TAG, `failed to persist ${SETTINGS_FILE}, keeping previous startup settings`);
            return false;
        }
        this.model.setStartup(startup);
        return true;
    }

    /**
     * 记下"上一次成功启动的是哪一条、用什么模式"。由 `VpnLauncher.start()` 在**启动成功之后**调用，
     * 语义照 Qv2ray 的 `lastConnectedId`：启动失败不推进，所以"上次"必须是事实而不是意图
     * （"跟着上次"那条策略靠它决定下一次自动连什么，猜一个就把失败也记成了成功）。
     *
     * 两条刻意的行为：
     * - **值没变就不写盘**：每次重启 VPN 都调一次，而 settings.json 是一整份 TRUNC 重写，
     *   每次都是一个截断窗口（进程在窗口里被杀就留下一份坏文件）。同一条连接反复重启是常态，
     *   为它开 N 次窗口不值当。
     * - **失败只落日志**，内存里留旧值：与其余写入路径一致（AGENTS.md §8 那条"写失败只记日志、不上报"）。
     *   写成功才推进内存，而且**改的是同一个实例的字段**、不换实例——界面可能正持有
     *   ConfigManager.startup 这个对象，换掉它等于让界面拿着一份旧值。
     *
     * 落盘走 applyChanges 而**不是**直接 writeTextFile（F3）：这一度是 settings.json 的第三个
     * 写入者，绕开了那个唯一入口。今天两者行为等价，但下次有人给 applyChanges 加东西
     * （建目录、加守卫、调顺序、换 .tmp 策略）就会静默漏掉这一条——而它的失败路径只有一行日志，
     * 漏掉之后没有任何症状。
     */
    public async rememberLastLaunch(connId: string, mode: LaunchMode): Promise<void> {
        const live = this.model.startup;
        if (live.lastConnectionId === connId && live.lastMode === mode) {
            return;
        }
        // 先渲染"要写的那一份"：内存里的值只在写成功之后才动，所以这里必须先有一份副本。
        const next = new StartupSettings();
        next.autoConnect = live.autoConnect;
        next.fixedConnectionId = live.fixedConnectionId;
        next.mode = live.mode;
        next.lastConnectionId = connId;
        next.lastMode = mode;

        const record = this.model.renderSettingsRecord(this.model.wireGuard, next);
        if (!await this.applyChanges({ writes: [record], deletes: [] })) {
            Logger.Error(TAG, `failed to persist ${SETTINGS_FILE} after a launch, keeping the previous last-launch value`);
            return;
        }
        // 另外三个字段是从 live 复制过来的，没变；只推进这两个。
        live.lastConnectionId = connId;
        live.lastMode = mode;
    }
}

function generateRandomString(length: number = 16) {
    const characters = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';
    let result = '';
    for (let i = 0; i < length; i++) {
        result += characters.charAt(Math.floor(Math.random() * characters.length));
    }
    return result;
}

export const ConfigManager = new ConfigManagerImpl();