import { application } from "@kit.AbilityKit";
import { DEBUG } from "BuildProfile";
import Logger from "../../utils/Logging";
import fs from '@ohos.file.fs';
import {
    CONNECTIONS_DIR,
    connectionConfigPath,
    GROUPS_FILE,
    SETTINGS_FILE
} from "../backup/BackupModel";
import { ConfigRoot } from "./Config";
import { readFullFile, writeTextFile } from "./ConfigCommon";
import { ConfigModel, IConfigChanges, parseRecordText } from "./ConfigModel";
import { IGroup, IImportedConnection, IImportSummary } from "./ConfigRecords";
import { Connection } from "./Connection";
import { WireGuardSettings } from "./WgSettings";

const TAG = 'config/ConfigManager';
const CONFIG_FILES_PATH_PREFIX = DEBUG ? 'config-debug' : 'config';

// 这两个类型现在定义在纯的 ConfigRecords.ts（决策层要用，决策层不能 import 这个带 fs 的文件）。
// 从这儿转出去：调用方的 import 语句不用改。
export { IImportedConnection, IImportSummary } from "./ConfigRecords";

/**
 * Notified whenever the in-memory group/connection set changes, so UI that keeps a
 * derived view of it (the group list on the Home page) can rebuild that view.
 */
export type ConfigChangeListener = () => void;

/**
 * 配置的文件读写后端 + 进程内单例。这里只剩四件事：定路径、读正文、把 ConfigModel 生成的写计划
 * 落盘、通知界面。所有决策与记录格式在 core/config/ConfigModel.ets——与 core/backup/ 的
 * Model/Store、core/vpnlaunch/ 的 Model/Launcher 同一个切法。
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
     * 配置目录里的相对路径全部来自 ConfigModel 用的那套词汇（GROUPS_FILE / SETTINGS_FILE /
     * connectionConfigPath），这里只负责拼到绝对路径。原先 ConfigManager 自己又拼了一遍
     * connections/<id>.json，两处不同源就是"备份读不到配置"的入口。
     */
    private absolutePath(relativePath: string): string {
        return this.configPathBase + '/' + relativePath;
    }

    private get connectionsDir(): string {
        return this.absolutePath(CONNECTIONS_DIR);
    }

    /** 配置目录的绝对路径，备份/还原在这里读写配置文件。 */
    public get configDirPath(): string {
        return this.configPathBase;
    }

    /**
     * 把配置目录指到别处，只给真机用例用：单例的路径在构造时就定成用户的配置目录了，
     * 用例要是直接跑，就会在设备上盖掉现有的 groups.json / connections/。
     * 换完目录要自己调 reloadConfigurations()，让内存里的分组和连接跟着新目录走。
     */
    public setConfigDirForTest(dir: string): void {
        if (dir.length === 0) {
            Logger.Warn(TAG, 'refusing to point the configuration at an empty directory');
            return;
        }
        this.configPathBase = dir;
    }

    public async loadConfigurations(): Promise<void> {
        this.safeMkdir(this.configPathBase);
        this.safeMkdir(this.connectionsDir);

        // 读的是正文，解析与推进内存归 model。
        const groupsText = await this.readText(GROUPS_FILE);
        const settingsText = await this.readText(SETTINGS_FILE);
        this.model.ingestRecords(groupsText, settingsText);
    }

    /**
     * 从磁盘重新读一遍配置。还原备份之后用它把新数据推进内存，
     * 并通知所有持有派生视图的界面重建。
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
        await this.applyChanges(plan.changes);
        this.notifyChanged();
    }

    /**
     * 建组。同名复用已有的组时不写盘也不通知——那一次调用没有改动任何东西。
     */
    public async createGroup(name: string): Promise<string> {
        const plan = this.model.planCreateGroup(name);
        if (plan.id.length === 0) {
            return '';
        }
        if (!plan.created) {
            return plan.id;
        }
        await this.applyChanges(plan.changes);
        this.notifyChanged();
        return plan.id;
    }

    /**
     * 批量导入（订阅、机场包）：先一次性把该组的连接正文读出来交给 model 做匹配，
     * 再按它给的写计划落盘。逐条调 addConnectionToGroup 做不到"只写一次 groups.json"。
     */
    public async importConnections(entries: IImportedConnection[], groupId: string): Promise<IImportSummary> {
        const existingContents = await this.readGroupContents(groupId);
        const plan = this.model.planImport(groupId, entries, existingContents);
        if (!plan.ok) {
            return plan.summary;
        }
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

    public async removeConnection(connId: string): Promise<boolean> {
        const plan = this.model.planRemove(connId);
        if (!plan.ok) {
            return false;
        }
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
     * 要不要提示。顺序上连接正文在 groups.json 之前，索引写成功时它指向的文件已经在磁盘上了。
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

    public async saveConfigurations(): Promise<boolean> {
        Logger.Info(TAG, `saveConfigurations in`)
        return await this.applyChanges({ writes: [this.model.renderGroupsRecord()], deletes: [] });
    }

    public async saveWireGuardSettings(settings: WireGuardSettings): Promise<boolean> {
        Logger.Info(TAG, `saveWireGuardSettings in`)
        const written = await this.applyChanges({ writes: [this.model.renderSettingsRecord(settings)], deletes: [] });
        if (!written) {
            Logger.Error(TAG, `failed to persist ${SETTINGS_FILE}, keeping previous settings`);
            return false;
        }
        this.model.setWireGuard(settings);
        return true;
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