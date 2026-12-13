/**
 * "配置"页：Qv2ray GroupManager 式的主从组编辑器（对照物 reference/Qv2ray/src/ui/widgets/windows/
 * w_GroupManager.*，只当参照读）。左列是全部组，右栏是选中组的配置：组名、组类型
 * （普通/订阅）、订阅类型与地址，外加保存/删除/更新订阅。
 *
 * 分工照 Home.ets 与 components/ 的规矩：
 * - 哑表单与左列行：components/GroupEditorDetail.ets（不 import ConfigManager）；
 * - 判定与写盘全部在这里：改名走 renameGroup、订阅走 setGroupSubscription（**只发改动的那一半**）、
 *   更新订阅走 fetchSubscriptionBody → parseSubscriptionBody → importConnections。
 *
 * "是不是订阅组"的判据与 core 一致：subscription.address 非空。类型选择（SubscriptionType）是
 * 界面概念，落盘仍靠地址驱动——选"普通组"保存时传空地址。
 */
import Logger from "../utils/Logging";
import {
    ConfigChangeListener,
    ConfigManager,
    DEFAULT_GROUP_ID,
    SUBSCRIPTION_GROUP_ID
} from "../core/config/ConfigManager";
import { SubscriptionType } from "../core/config/ConfigRecords";
import { fetchSubscriptionBody } from "../core/subscription/SubscriptionFetcher";
import { parseSubscriptionBody } from "../core/subscription/SubscriptionModel";
import { ArkTsBase64Codec, decodeShareLink } from "../core/sharelink/ShareLinkSupport";
import { formatEpochMs, textOfResource } from "./PageCommon";
import {
    ConfigGroupListItem,
    ConfigGroupRow,
    GroupEditorDetailForm,
    GroupEditorDraft
} from "./components/GroupEditorDetail";

const TAG = 'Pages/Configurations';

/**
 * Navigation 自适应分栏参数，与 Home.ets 同一套做法：宽度大于 NAV_BAR_WIDTH + MIN_CONTENT_WIDTH
 * 才进入双栏，否则单栏。组名列比连接列短得多，左栏也窄一档。
 */
const GROUP_DETAIL_ROUTE = 'groupEditorDetail';
const NAV_BAR_WIDTH = 320;
const NAV_BAR_MIN_WIDTH = 220;
const NAV_BAR_MAX_WIDTH = 420;
const MIN_CONTENT_WIDTH = 360;

/**
 * 详情路由的参数。createNew 单独带一份：新建模式下 groupId 是空串，光看 groupId
 * 分不开"空选中占位"与"正在新建"。
 */
interface GroupDetailParam {
    groupIdValue: string;
    createNew: boolean;
}

@ComponentV2
export struct Configurations {
    @Local private pathStack: NavPathStack = new NavPathStack();
    @Local private navMode: NavigationMode = NavigationMode.Stack;
    @Local private selectedGroup: string = '';
    @Local private groupRows: ConfigGroupRow[] = [];
    /**
     * 派生视图的实例按 id 复用（见 refreshGroupRows）：组 id 在改名、订阅变化前后都是同一个值，
     * Repeat 只按键值判断要不要更新，所以内容变化靠 GroupEditorDetail.ets 里那行的 @Trace 属性传下去。
     */
    private groupRowCache: Map<string, ConfigGroupRow> = new Map();
    /** 组编辑器草稿。实例常驻，打开前由 openGroupEditor / openGroupEditorNew 填好——与 Home 的 groupEditDraft 同一手法。 */
    @Local private draft: GroupEditorDraft = new GroupEditorDraft();
    /** 保存进行中：saveGroupEditor 在 await 里，连点会并发两次写盘，忙时直接拒绝。 */
    @Local private groupSaving: boolean = false;
    /** 手动更新订阅进行中：busy 旗与消息通道照 Home 原来的做法搬来。 */
    @Local private groupSubBusy: boolean = false;
    private configListener: ConfigChangeListener = (): void => {
        this.refreshGroupRows();
        // 正在编辑的组被别处删掉（另一个入口、系统还原）：右栏退回空选中态，
        // 免得对着一个已经不存在的组按保存。
        if (this.selectedGroup.length > 0
            && ConfigManager.allGroups.get(this.selectedGroup) === undefined) {
            Logger.Warn(TAG, `the selected group ${this.selectedGroup} disappeared`);
            this.clearGroupSelection();
        }
    };

    async aboutToAppear(): Promise<void> {
        // 与 Home 同一条竞态：EntryAbility.onCreate 的 loadConfigurations 与窗口 Stage 的创建
        // 是两条独立的异步链，框架不保证先跑完；等它结束再建第一版列表，否则首屏可能是空的。
        await ConfigManager.whenLoaded();
        ConfigManager.onChanged(this.configListener);
        this.refreshGroupRows();
    }

    aboutToDisappear(): void {
        ConfigManager.offChanged(this.configListener);
    }

    /**
     * 左列表是 ConfigManager 数据的派生视图：不新建视图实例，按 id 取回上一次那个，
     * 再把内容写进 @Trace 属性（组名、成员数、订阅标记都在观测范围内），
     * 所以"键值没变、内容变了"的操作（改名、订阅、还原备份）也能立刻反映到界面上。
     */
    private refreshGroupRows(): void {
        const rows: ConfigGroupRow[] = [];
        const liveGroups: Set<string> = new Set<string>();

        for (const group of Array.from(ConfigManager.allGroups.values())) {
            liveGroups.add(group.id);
            const row = this.takeGroupRow(group.id, group.name);
            row.name = group.name;
            row.memberCount = group.connections.length;
            row.subscribed = group.subscription.address.length > 0;
            rows.push(row);
        }

        // 删掉的组不能留在缓存里，否则视图实例会一直涨。
        for (const groupId of Array.from(this.groupRowCache.keys())) {
            if (!liveGroups.has(groupId)) {
                this.groupRowCache.delete(groupId);
            }
        }
        this.groupRows = rows;
    }

    private takeGroupRow(groupId: string, name: string): ConfigGroupRow {
        const existing = this.groupRowCache.get(groupId);
        if (existing !== undefined) {
            return existing;
        }
        const created = new ConfigGroupRow(groupId, name);
        this.groupRowCache.set(groupId, created);
        return created;
    }

    /** 打开某个组的编辑：填草稿 + 选中 + 推详情路由（窄屏下就是压栈进详情）。 */
    private openGroupEditor(groupId: string): void {
        const group = ConfigManager.allGroups.get(groupId);
        if (group === undefined) {
            // 组不存在只落日志——索引本身可能正读不出来。
            Logger.Warn(TAG, `group ${groupId} disappeared before it could be edited`);
            return;
        }
        const draft = this.draft;
        draft.createNew = false;
        draft.groupId = groupId;
        draft.groupName = group.name;
        draft.originalGroupName = group.name;
        // 组类型 Select 的初值由"已存地址是否为空"推导；类型槽直接读已存的那份。
        draft.isSubscriptionGroup = group.subscription.address.length > 0;
        draft.subscriptionType = group.subscription.type;
        draft.addressText = group.subscription.address;
        // 内置组不给删：与 planRemoveGroup 的兜底同一规则，删了 seedDefaultGroups 会补回来。
        draft.seeded = groupId === DEFAULT_GROUP_ID || groupId === SUBSCRIPTION_GROUP_ID;
        draft.hasSavedSubscription = group.subscription.address.length > 0;
        draft.updatedText = draft.hasSavedSubscription
            ? this.groupUpdatedText(group.subscription.updatedAt)
            : '';
        draft.messages = [];
        this.selectedGroup = groupId;
        this.showDetail(groupId, false);
    }

    /** "+"按钮 → 新建模式：字段全空、无删除按钮、保存走新建语义。 */
    private openGroupEditorNew(): void {
        const draft = this.draft;
        draft.createNew = true;
        draft.groupId = '';
        draft.groupName = '';
        draft.originalGroupName = '';
        draft.isSubscriptionGroup = false;
        draft.subscriptionType = SubscriptionType.Auto;
        draft.addressText = '';
        draft.seeded = false;
        draft.hasSavedSubscription = false;
        draft.updatedText = '';
        draft.messages = [];
        this.selectedGroup = '';
        this.showDetail('', true);
    }

    private hasGroupNamed(name: string): boolean {
        for (const group of Array.from(ConfigManager.allGroups.values())) {
            if (group.name === name) {
                return true;
            }
        }
        return false;
    }

    /** 拼"上次更新于 …"那一行：前缀 + 时间戳或"从未更新"文案。拼好在宿主，表单原样显示。 */
    private groupUpdatedText(updatedAt: number): string {
        const time = updatedAt > 0
            ? formatEpochMs(updatedAt)
            : this.textOf($r('app.string.group_never_updated'));
        return `${this.textOf($r('app.string.group_updated_label'))}${time}`;
    }

    /**
     * 保存/导入成功后刷新草稿上"已存的持久化值"：标题（originalGroupName）、
     * hasSavedSubscription 判定与"上次更新于"那一行。**不覆盖** groupName /
     * addressText / subscriptionType 三个正在编辑的字段——用户改过还没保存的输入
     * 不该被一次"更新订阅"静默还原回内存值（旧的分组管理页也只报结果、不碰表单字段）。
     * **也不清 messages**：更新订阅的成功路径要在本调用**之后**写入结果行，
     * 在这里清的话同一个同步 tick 里 @Trace 只留最后一个值，notes 在渲染前就被抹掉
     * （清空 messages 是保存成功路径自己的事，见 saveGroupEditor）。
     * 只在"草稿还显示着发起这次操作的那个会话"时才动（期间用户可能已切去编辑别的组或新建）。
     */
    private reloadDraft(groupId: string, createNew: boolean): void {
        const draft = this.draft;
        if (draft.groupId !== groupId || draft.createNew !== createNew) {
            return;
        }
        const group = ConfigManager.allGroups.get(groupId);
        if (group === undefined) {
            return;
        }
        draft.originalGroupName = group.name;
        draft.hasSavedSubscription = group.subscription.address.length > 0;
        draft.updatedText = draft.hasSavedSubscription
            ? this.groupUpdatedText(group.subscription.updatedAt)
            : '';
    }

    /**
     * 选中的组被删掉时右栏退回空选中态（与 Home.doDeleteConnection 同形）：
     * 双栏下内容区不能留空，换成空选中占位；单栏下把那份已经不存在的组的表单从栈上弹掉、
     * 回到左列——只清 selectedGroup 不 pop 的话，单栏用户会停在旧表单上按保存毫无反馈。
     */
    private clearGroupSelection(): void {
        this.selectedGroup = '';
        if (this.navMode === NavigationMode.Split) {
            this.showDetail('', false);
        } else if (this.pathStack.size() > 0) {
            this.pathStack.pop();
        }
    }

    /** 组编辑器的保存：新建与编辑两种语义都在这里。失败弹窗提示且**不丢表单**。 */
    private async saveGroupEditor(): Promise<void> {
        if (this.groupSaving) {
            return;
        }
        // 会话标识存局部量：成功那一步要靠它判断"要刷新的还是不是发起这次保存的那个会话"。
        const draft = this.draft;
        const sessionId = draft.groupId;
        const sessionCreate = draft.createNew;
        const name = draft.groupName.trim();
        const address = draft.addressText.trim();
        if (name.length === 0) {
            await this.showFormError($r('app.string.err_group_name_required'));
            return;
        }
        if (draft.isSubscriptionGroup && address.length === 0) {
            // 选了"订阅组"但链接为空：不落盘。"是不是订阅组"的判据是地址非空，
            // 空地址写下去会把这个组变回普通组，与用户刚选的类型矛盾。
            await this.showFormError($r('app.string.err_sub_address_required'));
            return;
        }

        this.groupSaving = true;
        try {
            if (sessionCreate) {
                // 建组的判重在 model 里是"同名复用"（导入同一个机场包不该开两个组），
                // 但用户点"新建"时重名是错误，得说清楚——所以这里先查一遍。
                if (this.hasGroupNamed(name)) {
                    await this.showFormError($r('app.string.err_group_name_taken'));
                    return;
                }
                const created = await ConfigManager.createGroup(name);
                if (created.id.length === 0 || !created.persisted) {
                    await this.showFormError($r('app.string.msg_save_failed'));
                    return;
                }
                // 没选订阅组就不再写第二次：建组那次已经把 groups.json 存好了。
                if (draft.isSubscriptionGroup
                    && !await ConfigManager.setGroupSubscription(created.id, address, draft.subscriptionType)) {
                    await this.showFormError($r('app.string.msg_save_failed'));
                    return;
                }
                // 新建成功：草稿切换成"编辑刚建的这个组"，左列选中它，详情留在原地刷新。
                draft.groupId = created.id;
                draft.createNew = false;
                // 保存成功才清消息（reloadDraft 不再代清，见那里的注释）。
                draft.messages = [];
                this.selectedGroup = created.id;
                this.reloadDraft(created.id, false);
                this.toastMessage($r('app.string.msg_group_saved'));
                return;
            }

            const current = ConfigManager.allGroups.get(sessionId);
            if (current === undefined) {
                // 组可能在编辑期间被别处删掉（另一个入口、或系统还原）：右栏退回空选中态。
                Logger.Warn(TAG, `group ${sessionId} disappeared while it was being edited`);
                if (this.draft.groupId === sessionId) {
                    this.clearGroupSelection();
                }
                return;
            }
            // 只发真的改了的那一半：renameGroup 与 setGroupSubscription 各会重写一遍 groups.json，
            // 两项都没动就不该写。失败走弹窗而不是 messages：右侧面板还看得见，但弹窗更不会被漏掉。
            if (current.name !== name && !await ConfigManager.renameGroup(sessionId, name)) {
                await this.showFormError($r('app.string.msg_save_failed'));
                return;
            }
            // 订阅那一半：切到"普通组"= 传空地址（地址驱动落盘）。注意 core 的
            // planSetGroupSubscription 空地址支是**整槽复位**——type 一并归 Auto，
            // 所以"切回普通组再切回订阅组"时类型会回到"自动检测"，这是磁盘上的实际行为，
            // 不是这一页帮用户记着的。留在"订阅组"时地址或类型任一变化都要写。
            const wantAddress = draft.isSubscriptionGroup ? address : '';
            const wantType = draft.isSubscriptionGroup
                ? draft.subscriptionType
                : current.subscription.type;
            if (current.subscription.address !== wantAddress || current.subscription.type !== wantType) {
                if (!await ConfigManager.setGroupSubscription(sessionId, wantAddress, wantType)) {
                    await this.showFormError($r('app.string.msg_save_failed'));
                    return;
                }
            }

            // 保存成功才清消息（reloadDraft 不再代清，见那里的注释）。
            this.draft.messages = [];
            this.reloadDraft(sessionId, sessionCreate);
            this.toastMessage($r('app.string.msg_group_saved'));
        } finally {
            this.groupSaving = false;
        }
    }

    private confirmDeleteGroup(groupId: string): void {
        const group = ConfigManager.allGroups.get(groupId);
        if (group === undefined) {
            return;
        }
        const title = `${this.textOf($r('app.string.del_title'))}: ${group.name}`;
        // 要说清会连带删掉几条连接：删组是一次删多个文件的操作，
        // 只写"连接也会删除"不够用户判断这一按值不值得按（照搬 Home 原来的做法）。
        const detail = `${this.textOf($r('app.string.del_group_message'))}\n` +
            `${this.textOf($r('app.string.group_members_label'))}${group.connections.length}`;
        this.getUIContext()
            .showAlertDialog({
                title: title,
                message: detail,
                primaryButton: {
                    value: $r('app.string.btn_cancel'),
                    action: (): void => {
                    }
                },
                secondaryButton: {
                    value: $r('app.string.btn_delete'),
                    action: (): void => {
                        this.doDeleteGroup(groupId);
                    }
                }
            });
    }

    private async doDeleteGroup(groupId: string): Promise<void> {
        const result = await ConfigManager.removeGroup(groupId);
        if (!result.ok) {
            // 只有兜底组会走到这里（界面已经把它藏了），留一条日志就够。
            Logger.Warn(TAG, `refused to remove group ${groupId}`);
            return;
        }
        // 删掉的正是右栏正在编辑的组时，右栏由 configListener 那条"组消失了"的判定退回空选中态
        // （removeGroup 内部的 notifyChanged 在这里返回之前就跑完了），这里不重复处理。
        // 删组可能留下孤儿正文：落盘失败要在"已删除 N 条"前面补一句，先收集再拼。
        const lines: string[] = [];
        if (!result.persisted) {
            lines.push(this.textOf($r('app.string.msg_save_failed')));
        }
        lines.push(`${this.textOf($r('app.string.msg_group_deleted'))} ${result.removedConnections.length}`);
        this.toastMessage(lines.join('\n'));
    }

    /**
     * 手动更新一个订阅组：取正文 → 按该组已存的类型解析 → 交给既有的批量导入。
     * 抓取失败不改动任何东西（包括 subscription.updatedAt），因为"上次成功更新于"必须是事实。
     * 结果进 draft.messages——面板自己就是消息的唯一落点。
     */
    private async updateGroupSubscription(): Promise<void> {
        const groupId = this.draft.groupId;
        const group = ConfigManager.allGroups.get(groupId);
        if (group === undefined) {
            return;
        }
        const address = group.subscription.address;
        if (address.length === 0) {
            await this.showFormError($r('app.string.err_sub_address_required'));
            return;
        }
        if (this.groupSubBusy) {
            return;
        }

        this.groupSubBusy = true;
        const lines: string[] = [];
        try {
            const body = await fetchSubscriptionBody(address);
            if (body === undefined) {
                this.draft.messages = [this.textOf($r('app.string.err_sub_fetch_failed'))];
                return;
            }

            // 解析形状按该组**已存的类型**，不是表单里当前选的：表单可能刚被改过还没保存，
            // 而"更新"作用的是磁盘上那份订阅。
            const parsed = parseSubscriptionBody(body, new ArkTsBase64Codec(), decodeShareLink,
                group.subscription.type);
            for (const note of parsed.notes) {
                lines.push(note);
            }
            if (parsed.entries.length === 0 && parsed.groups.size === 0) {
                this.draft.messages = lines;
                return;
            }

            const summary = await ConfigManager.importConnections(parsed.entries, groupId);
            lines.push(`${this.textOf($r('app.string.msg_sub_imported'))} ${summary.created}, ` +
                `${this.textOf($r('app.string.msg_sub_updated'))} ${summary.updated}`);

            // 带名字的整包（ssd:// 机场包）各自开一个组。按序 await（fire-and-forget 的退出时机不确定）。
            for (const groupName of Array.from(parsed.groups.keys())) {
                const entries = parsed.groups.get(groupName);
                if (entries === undefined) {
                    continue;
                }
                const created = await ConfigManager.createGroup(groupName);
                if (created.id.length === 0 || !created.persisted) {
                    lines.push(`${this.textOf($r('app.string.msg_save_failed'))} ${groupName}`);
                    continue;
                }
                const groupSummary = await ConfigManager.importConnections(entries, created.id);
                lines.push(`${this.textOf($r('app.string.msg_group_imported'))} ${groupName}, ` +
                    `${this.textOf($r('app.string.msg_sub_imported'))} ${groupSummary.created}, ` +
                    `${this.textOf($r('app.string.msg_sub_updated'))} ${groupSummary.updated}`);
            }
            // 先刷"上次更新于 / 更新订阅"那一块：导入成功后 updatedAt 已推进，
            // 只在草稿还显示这个组时才动（更新期间用户可能已切去编辑别的组或新建）。
            // **再**写入结果行：reloadDraft 不清 messages（见那里的注释），
            // 同一 tick 里 @Trace 只留最后一个值，顺序错了结果行就会被抹掉。
            this.reloadDraft(groupId, false);
            this.draft.messages = lines;
        } catch (error) {
            Logger.Error(TAG, `subscription update failed: ${JSON.stringify(error)}`);
            this.draft.messages = [this.textOf($r('app.string.err_sub_fetch_failed'))];
        } finally {
            this.groupSubBusy = false;
        }
    }

    /**
     * 双栏模式下内容区默认为空，这里补上详情（或新建表单），保证宽屏（平板 / 2in1）上
     * 编辑器始终可见。createNew 决定推的是空选中占位还是新建表单（见 GroupDetailParam）。
     */
    private onNavigationModeChanged(mode: NavigationMode): void {
        this.navMode = mode;
        if (mode === NavigationMode.Split && this.pathStack.size() === 0) {
            this.showDetail(this.selectedGroup, this.draft.createNew);
        }
    }

    private showDetail(groupId: string, createNew: boolean): void {
        const param: GroupDetailParam = { groupIdValue: groupId, createNew: createNew };
        if (this.pathStack.size() > 0) {
            this.pathStack.replacePath({ name: GROUP_DETAIL_ROUTE, param: param });
        } else {
            this.pathStack.pushDestination({ name: GROUP_DETAIL_ROUTE, param: param })
                .catch(() => {
                    Logger.Error(TAG, `failed to open ${GROUP_DETAIL_ROUTE}`);
                });
        }
    }

    /** showToast 是同步 API（showDialog 才是 Promise），不要 await：linter 报 await-thenable。 */
    private toastMessage(message: ResourceStr): void {
        try {
            this.getUIContext()
                .getPromptAction()
                .showToast({ message: message });
        } catch (error) {
            Logger.Error(TAG, `failed to show toast: ${JSON.stringify(error)}`);
        }
    }

    private textOf(name: Resource): string {
        return textOfResource(TAG, this.getUIContext(), name);
    }

    private async showFormError(message: ResourceStr): Promise<void> {
        await this.getUIContext()
            .getPromptAction()
            .showDialog({ message: message })
            .catch(() => {
                Logger.Error(TAG, `show dialog failed!`);
            });
    }

    @Builder
    detailPageMap(name: string, param: Object) {
        if (name === GROUP_DETAIL_ROUTE) {
            if ((param as GroupDetailParam).groupIdValue.length === 0
                && !(param as GroupDetailParam).createNew) {
                // 空选中占位：单栏下从详情页返回、或双栏下没有任何选中时看到的就是它。
                // 根节点同样必须是 NavDestination（裸 Column 会 load page failed，右栏渲染不出来；
                // 它的第一次 push 与表单走的是同一条 navDestination 通道）。
                NavDestination() {
                    Column() {
                        Text($r('app.string.none_selected'))
                            .fontSize(14)
                            .fontColor($r('sys.color.font_tertiary'))
                    }
                    .justifyContent(FlexAlign.Center)
                    .alignItems(HorizontalAlign.Center)
                    .width('100%')
                    .height('100%')
                }
                .title($r('app.string.cfg_editor_title'))
                .onBackPressed((): boolean => {
                    // 双栏下消费返回事件，与 GroupEditorDetailForm / HomeDetail 同一条判定。
                    return this.navMode === NavigationMode.Split;
                })
            } else {
                GroupEditorDetailForm({
                    draft: this.draft,
                    // 保存与更新订阅互斥地禁按钮：两者各自写盘，busy 取两者的或。
                    busy: this.groupSaving || this.groupSubBusy,
                    isSplitMode: this.navMode === NavigationMode.Split,
                    onSave: (): void => {
                        this.saveGroupEditor();
                    },
                    onDelete: (groupId: string): void => {
                        this.confirmDeleteGroup(groupId);
                    },
                    onUpdateSubscription: (): void => {
                        this.updateGroupSubscription();
                    },
                })
            }
        }
    }

    /** 左列的表头：标题 + "+"新建组入口（组名必填、重名报错的判定在 saveGroupEditor）。 */
    @Builder
    groupListHeader() {
        Row({ space: 8 }) {
            Text($r('app.string.cfg_editor_title'))
                .fontSize(18)
                .fontWeight(FontWeight.Bold)
                .fontColor($r('sys.color.font_primary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)

            Button({ type: ButtonType.Circle }) {
                SymbolGlyph($r('sys.symbol.plus'))
                    .fontColor([$r('sys.color.font_on_primary')])
                    .fontSize(20)
            }
            .backgroundColor($r('sys.color.brand'))
            .width(36)
            .height(36)
            .accessibilityText($r('app.string.btn_new_group'))
            .onClick((): void => {
                this.openGroupEditorNew();
            })
        }
        .width('100%')
        .padding({ left: 4, right: 4, top: 4, bottom: 4 })
    }

    build() {
        Navigation(this.pathStack) {
            Column({ space: 8 }) {
                this.groupListHeader();

                List({ space: 6 }) {
                    Repeat(this.groupRows)
                        .each((groupItem: RepeatItem<ConfigGroupRow>) => {
                            ConfigGroupListItem({
                                row: groupItem.item,
                                isSelected: this.selectedGroup === groupItem.item.id,
                                onRowOpen: (groupId: string): void => {
                                    this.openGroupEditor(groupId);
                                },
                            })
                        })
                        .key((item: ConfigGroupRow): string => item.id)
                }
                .layoutWeight(1)
                .width('100%')
            }
            .backgroundColor($r('sys.color.background_secondary'))
            .padding(8)
            .width('100%')
            .height('100%')
        }
        .navDestination(this.detailPageMap)
        .mode(NavigationMode.Auto)
        .navBarWidth(NAV_BAR_WIDTH)
        // 与 Home 同一套：给了区间分割线才可拖拽调宽（双栏模式生效）。
        .navBarWidthRange([NAV_BAR_MIN_WIDTH, NAV_BAR_MAX_WIDTH])
        .minContentWidth(MIN_CONTENT_WIDTH)
        .hideTitleBar(true)
        .onNavigationModeChange((mode: NavigationMode): void => {
            this.onNavigationModeChanged(mode);
        })
        .width('100%')
        .height('100%')
    }
}