/**
 * 分组管理页：组的增删改查与订阅设置。它是 Home 的 Navigation 里的一个 NavDestination，
 * 和连接详情页同级——返回就回到连接列表。
 *
 * 分工照 pages/components/HomeEditSheet.ets：这里只有列表、表单，以及把用户意图转成对
 * ConfigManager 的调用。判定在 core/config/ConfigModel.ets，落盘在 core/config/ConfigManager.ets，
 * 订阅正文的抓取与解析在 core/subscription/。这个文件不 import fs，也不自己解正文。
 */
import { SymbolGlyphModifier } from '@kit.ArkUI';
import { ConfigChangeListener, ConfigManager, DEFAULT_GROUP_ID, SUBSCRIPTION_GROUP_ID } from '../../core/config/ConfigManager';
import { IImportedConnection } from '../../core/config/ConfigRecords';
import { fetchSubscriptionBody } from '../../core/subscription/SubscriptionFetcher';
import { parseSubscriptionBody } from '../../core/subscription/SubscriptionModel';
import { ArkTsBase64Codec, decodeShareLink } from '../../core/sharelink/ShareLinkSupport';
import Logger from '../../utils/Logging';
import { formatEpochMs, textOfResource } from '../PageCommon';
import {
    GROUP_ROW_HEIGHT,
    HOME_MENU_OPTIONS,
    HomeGroupManageRow
} from './HomeCommon';

const TAG = 'Hv2ray-HomeGroupsPage';

/**
 * 一行分组。菜单挂在行尾的图标上（触屏有入口），点整行进入编辑表单。
 *
 * 菜单 builder 必须是零参 @Builder 按引用传（同 HomeListRow 的说明）：在属性位置调用带参
 * builder 会让菜单内容为空。所以每一行是一个独立组件，菜单里读 this.row。
 */
@ComponentV2
struct HomeGroupManageItem {
    @Require @Param row: HomeGroupManageRow;
    /** 抓取进行中：订阅相关的入口先禁掉，免得两次更新写同一批文件。 */
    @Param busy: boolean = false;
    @Event onConfigure: (groupId: string) => void = (_groupId: string): void => {
    };
    @Event onUpdateSubscription: (groupId: string) => void = (_groupId: string): void => {
    };
    @Event onDelete: (groupId: string) => void = (_groupId: string): void => {
    };

    @Builder
    groupMenu() {
        Menu() {
            MenuItem({
                content: $r('app.string.menu_group_rename'),
                symbolStartIcon: new SymbolGlyphModifier($r('sys.symbol.square_and_pencil'))
                    .fontColor([$r('sys.color.icon_primary')])
            })
                .onClick((): void => {
                    this.onConfigure(this.row.id);
                })

            if (this.row.subscriptionAddress.length > 0) {
                MenuItem({
                    content: $r('app.string.btn_update_subscription'),
                    symbolStartIcon: new SymbolGlyphModifier($r('sys.symbol.arrow_clockwise'))
                        .fontColor([$r('sys.color.icon_primary')])
                })
                    .enabled(!this.busy)
                    .onClick((): void => {
                        this.onUpdateSubscription(this.row.id);
                    })
            }

            // 内置组不给删：删了 seedDefaultGroups 会补回来，界面上需要先有落点。
            if (!this.row.seeded) {
                MenuItem({
                    content: $r('app.string.menu_group_delete'),
                    symbolStartIcon: new SymbolGlyphModifier($r('sys.symbol.trash'))
                        .fontColor([$r('sys.color.alert')])
                    })
                    .onClick((): void => {
                        this.onDelete(this.row.id);
                    })
            }
        }
    }

    @Builder
    trailing() {
        Row({ space: 8 }) {
            Text(this.row.memberCount)
                .fontSize(12)
                .fontColor($r('sys.color.font_tertiary'))
            SymbolGlyph($r('sys.symbol.ellipsis_circle'))
                .fontSize(20)
                .fontColor([$r('sys.color.icon_secondary')])
                .width(32)
                .height(32)
                .accessibilityText($r('app.string.menu_more_actions'))
                .bindMenu(this.groupMenu, HOME_MENU_OPTIONS)
        }
    }

    build() {
        Column({ space: 2 }) {
            Row({ space: 8 }) {
                Text(this.row.name)
                    .fontSize(15)
                    .fontWeight(FontWeight.Bold)
                    .fontColor($r('sys.color.font_primary'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .wordBreak(WordBreak.BREAK_ALL)
                    .layoutWeight(1)
                this.trailing();
            }
            .width('100%')

            if (this.row.subscriptionAddress.length > 0) {
                Text(`${textOfResource(TAG, this.getUIContext(), $r('app.string.group_subscription_label'))}${this.row.subscriptionAddress}`)
                    .fontSize(11)
                    .fontColor($r('sys.color.font_tertiary'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .width('100%')
                Text(`${textOfResource(TAG, this.getUIContext(), $r('app.string.group_updated_label'))}${this.row.updatedText}`)
                    .fontSize(11)
                    .fontColor($r('sys.color.font_tertiary'))
                    .maxLines(1)
                    .width('100%')
            } else {
                Text($r('app.string.group_no_subscription'))
                    .fontSize(11)
                    .fontColor($r('sys.color.font_tertiary'))
            }
        }
        // 不用 ListItem：这一页在 Scroll 里，List 套 Scroll 的高度不可定会退化成全量测量。
        // 组就几十个，Column + ForEach（带 key）够用，也不需要懒加载。
        .alignItems(HorizontalAlign.Start)
        .padding({ left: 8, right: 8 })
        .width('100%')
        .height(GROUP_ROW_HEIGHT)
        .backgroundColor($r('sys.color.comp_background_list_card'))
        .borderRadius(8)
        .onClick((): void => {
            this.onConfigure(this.row.id);
        })
    }
}

@ComponentV2
export struct HomeGroupsPage {
    /** true = 从"新建分组"的入口进来，打开就直接展示空表单。@Param 只读，这里只在 aboutToAppear 读一次。 */
    @Param createNew: boolean = false;
    @Local private rows: HomeGroupManageRow[] = [];
    @Local private messages: string[] = [];
    @Local private busy: boolean = false;
    /** 表单：formGroupId 为空串 = 新建一个组。 */
    @Local private formVisible: boolean = false;
    @Local private formGroupId: string = '';
    @Local private draftName: string = '';
    @Local private draftAddress: string = '';
    /**
     * 行的实例按 id 复用：组的 id 在改名、改订阅前后都不变，而 Repeat 只按 .key() 判断
     * 数据项有没有更新——不换实例、只写 @Trace 属性，界面才会跟着变（见 HomeCommon 的说明）。
     */
    private rowCache: Map<string, HomeGroupManageRow> = new Map();
    private configListener: ConfigChangeListener = (): void => {
        this.refreshRows();
    };

    aboutToAppear(): void {
        ConfigManager.onChanged(this.configListener);
        this.refreshRows();
        if (this.createNew) {
            this.openFormForNew();
        }
    }

    aboutToDisappear(): void {
        ConfigManager.offChanged(this.configListener);
    }

    private textOf(name: Resource): string {
        return textOfResource(TAG, this.getUIContext(), name);
    }

    private refreshRows(): void {
        const rows: HomeGroupManageRow[] = [];
        const live: Set<string> = new Set<string>();

        for (const group of Array.from(ConfigManager.allGroups.values())) {
            live.add(group.id);
            const row = this.takeRow(group.id);
            row.seeded = group.id === DEFAULT_GROUP_ID || group.id === SUBSCRIPTION_GROUP_ID;
            row.name = group.name;
            row.memberCount = group.connections.length.toString();
            row.subscriptionAddress = group.subscription.address;
            if (group.subscription.address.length > 0) {
                row.updatedText = group.subscription.updatedAt > 0
                    ? formatEpochMs(group.subscription.updatedAt)
                    : this.textOf($r('app.string.group_never_updated'));
            } else {
                row.updatedText = '';
            }
            rows.push(row);
        }

        this.pruneCache(live);
        this.rows = rows;
    }

    private takeRow(groupId: string): HomeGroupManageRow {
        const existing = this.rowCache.get(groupId);
        if (existing !== undefined) {
            return existing;
        }
        const created = new HomeGroupManageRow(groupId);
        this.rowCache.set(groupId, created);
        return created;
    }

    private pruneCache(live: Set<string>): void {
        for (const groupId of Array.from(this.rowCache.keys())) {
            if (!live.has(groupId)) {
                this.rowCache.delete(groupId);
            }
        }
    }

    private report(lines: string[]): void {
        this.messages = lines;
    }

    private toast(message: Resource): void {
        // showToast 是同步 API（showDialog 才是 Promise），不要 await：linter 报 await-thenable。
        try {
            this.getUIContext()
                .getPromptAction()
                .showToast({ message: message });
        } catch (error) {
            Logger.Error(TAG, `failed to show toast: ${JSON.stringify(error)}`);
        }
    }

    private openFormForNew(): void {
        this.formGroupId = '';
        this.draftName = '';
        this.draftAddress = '';
        this.formVisible = true;
    }

    private openFormFor(groupId: string): void {
        const group = ConfigManager.allGroups.get(groupId);
        if (group === undefined) {
            Logger.Warn(TAG, `group ${groupId} disappeared before it could be edited`);
            return;
        }
        this.formGroupId = groupId;
        this.draftName = group.name;
        this.draftAddress = group.subscription.address;
        this.formVisible = true;
    }

    private hasGroupNamed(name: string): boolean {
        for (const group of Array.from(ConfigManager.allGroups.values())) {
            if (group.name === name) {
                return true;
            }
        }
        return false;
    }

    private async saveForm(): Promise<void> {
        const name = this.draftName.trim();
        const address = this.draftAddress.trim();
        if (name.length === 0) {
            this.report([this.textOf($r('app.string.err_group_name_required'))]);
            return;
        }

        if (this.formGroupId.length === 0) {
            // 建组的判重在 model 里是"同名复用"（导入同一个机场包不该开两个组），
            // 但用户点"新建"时重名是错误，得说清楚——所以这里先查一遍。
            if (this.hasGroupNamed(name)) {
                this.report([this.textOf($r('app.string.err_group_name_taken'))]);
                return;
            }
            const created = await ConfigManager.createGroup(name);
            if (created.id.length === 0 || !created.persisted) {
                this.report([this.textOf($r('app.string.msg_save_failed'))]);
                return;
            }
            // 没填地址就不再写第二次：建组那次已经把 groups.json 存好了。
            if (address.length > 0 && !await ConfigManager.setGroupSubscription(created.id, address)) {
                this.report([this.textOf($r('app.string.msg_save_failed'))]);
                return;
            }
        } else {
            const current = ConfigManager.allGroups.get(this.formGroupId);
            if (current === undefined) {
                Logger.Warn(TAG, `group ${this.formGroupId} disappeared while it was being edited`);
                this.formVisible = false;
                return;
            }
            // 只发真的改了的那一半：renameGroup 与 setGroupSubscription 各会重写一遍 groups.json，
            // 两项都没动就不该写。
            if (current.name !== name && !await ConfigManager.renameGroup(this.formGroupId, name)) {
                this.report([this.textOf($r('app.string.msg_save_failed'))]);
                return;
            }
            // 地址为空串就是取消订阅，这里不当"用户没填"处理。
            if (current.subscription.address !== address
                && !await ConfigManager.setGroupSubscription(this.formGroupId, address)) {
                this.report([this.textOf($r('app.string.msg_save_failed'))]);
                return;
            }
        }

        this.formVisible = false;
        this.report([]);
        this.toast($r('app.string.msg_group_saved'));
    }

    private confirmDelete(groupId: string): void {
        const group = ConfigManager.allGroups.get(groupId);
        if (group === undefined) {
            return;
        }
        const title = `${this.textOf($r('app.string.del_title'))}: ${group.name}`;
        // 要说清会连带删掉几条连接：这是本仓第一个一次删多个文件的操作，
        // 只写"连接也会删除"不够用户判断这一按值不值得按。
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
        if (this.formGroupId === groupId) {
            this.formVisible = false;
        }
        const lines: string[] = [];
        if (!result.persisted) {
            // 删组是本仓第一个一次删多个文件的操作：内存已经改了，磁盘上可能还留着几个孤儿正文。
            // 这句不能被下面那条"已删除 N 条"盖掉，所以先收集再一次性交出去。
            lines.push(this.textOf($r('app.string.msg_save_failed')));
        }
        lines.push(`${this.textOf($r('app.string.msg_group_deleted'))} ${result.removedConnections.length}`);
        this.report(lines);
    }

    /**
     * 手动更新一个订阅组：取正文 → 解析 → 交给既有的批量导入。
     * 抓取失败不改动任何东西（包括 subscription.updatedAt），因为"上次成功更新于"必须是事实。
     */
    private async updateSubscription(groupId: string): Promise<void> {
        const group = ConfigManager.allGroups.get(groupId);
        if (group === undefined) {
            return;
        }
        const address = group.subscription.address;
        if (address.length === 0) {
            this.report([this.textOf($r('app.string.err_sub_address_required'))]);
            return;
        }
        if (this.busy) {
            return;
        }

        this.busy = true;
        const lines: string[] = [];
        try {
            const body = await fetchSubscriptionBody(address);
            if (body === undefined) {
                this.report([this.textOf($r('app.string.err_sub_fetch_failed'))]);
                return;
            }

            const parsed = parseSubscriptionBody(body, new ArkTsBase64Codec(), decodeShareLink);
            for (const note of parsed.notes) {
                lines.push(note);
            }
            if (parsed.entries.length === 0 && parsed.groups.size === 0) {
                this.report(lines);
                return;
            }

            const summary = await ConfigManager.importConnections(parsed.entries, groupId);
            lines.push(`${this.textOf($r('app.string.msg_sub_imported'))} ${summary.created}, ` +
                `${this.textOf($r('app.string.msg_sub_updated'))} ${summary.updated}`);

            // 带名字的整包（ssd:// 机场包）各自开一个组。这里按序 await：原先在页面上是
            // fire-and-forget，退出时机不确定（AGENTS.md §8 记的是同一个坑）。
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
            this.report(lines);
        } catch (error) {
            Logger.Error(TAG, `subscription update failed: ${JSON.stringify(error)}`);
            this.report([this.textOf($r('app.string.err_sub_fetch_failed'))]);
        } finally {
            this.busy = false;
        }
    }

    @Builder
    groupForm() {
        Column({ space: 8 }) {
            Text(this.formGroupId.length === 0
                ? $r('app.string.btn_new_group')
                : $r('app.string.menu_group_rename'))
                .fontSize(14)
                .fontWeight(FontWeight.Bold)

            Text($r('app.string.field_group_name'))
                .fontSize(13)
                .fontColor($r('sys.color.font_secondary'))
            TextInput({ text: this.draftName!! })
                .width('100%')

            Text($r('app.string.field_subscription_address'))
                .fontSize(13)
                .fontColor($r('sys.color.font_secondary'))
            TextInput({ text: this.draftAddress!! })
                .width('100%')
                .placeholderColor($r('sys.color.font_tertiary'))

            Row({ space: 8 }) {
                Button($r('app.string.btn_cancel'))
                    .layoutWeight(1)
                    .onClick((): void => {
                        this.formVisible = false;
                    })
                Button($r('app.string.btn_save'))
                    .layoutWeight(1)
                    .onClick((): void => {
                        this.saveForm();
                    })
            }
            .width('100%')
        }
        .alignItems(HorizontalAlign.Start)
        .padding(12)
        .width('100%')
        .backgroundColor($r('sys.color.comp_background_list_card'))
        .borderRadius(8)
    }

    @Builder
    messageList() {
        Column({ space: 4 }) {
            ForEach(this.messages, (message: string, index: number): void => {
                Text(message)
                    .fontSize(12)
                    .fontColor($r('sys.color.font_secondary'))
                    .wordBreak(WordBreak.BREAK_ALL)
                    .width('100%')
            }, (message: string, index: number): string => `${index}_${message}`)
        }
        .alignItems(HorizontalAlign.Start)
        .width('100%')
    }

    build() {
        NavDestination() {
            Scroll() {
                Column({ space: 12 }) {
                    Row({ space: 8 }) {
                        Button($r('app.string.btn_new_group'))
                            .onClick((): void => {
                                this.openFormForNew();
                            })
                        Text($r('app.string.group_seeded_hint'))
                            .fontSize(11)
                            .fontColor($r('sys.color.font_tertiary'))
                            .layoutWeight(1)
                    }
                    .width('100%')

                    if (this.formVisible) {
                        this.groupForm();
                    }

                    Column({ space: 4 }) {
                        ForEach(this.rows, (row: HomeGroupManageRow): void => {
                            HomeGroupManageItem({
                                row: row,
                                busy: this.busy,
                                onConfigure: (groupId: string): void => {
                                    this.openFormFor(groupId);
                                },
                                onUpdateSubscription: (groupId: string): void => {
                                    this.updateSubscription(groupId);
                                },
                                onDelete: (groupId: string): void => {
                                    this.confirmDelete(groupId);
                                },
                            })
                        }, (row: HomeGroupManageRow): string => row.id)
                    }
                    .width('100%')

                    if (this.messages.length > 0) {
                        this.messageList();
                    }
                }
                .width('100%')
                .padding(12)
            }
            .width('100%')
            .height('100%')
            .align(Alignment.Top)
            // 页面底色压一档，组行卡与组表单卡的层次才成立（与 Settings 页同一手法）：
            // 浅色下 comp_background_list_card 解析为纯白，而本页此前没有页面级背景、
            // 默认底色也是白——白上白，两处卡片的边界完全消失。修复方向是把页面底色压下去、
            // 卡片保持白卡，而不是换卡片色。落点选 Scroll：它是 NavDestination 里承载整页
            // 内容区的容器（100%×100%），与 Settings 的取舍相同——染它即可覆盖整页内容区；
            // 标题栏由系统按自己的 token 画，不受影响。
            // 深色下该 token 为纯黑，与卡片（51,51,51 一档亮卡）拉开层次，视觉中性。
            .backgroundColor($r('sys.color.ohos_id_color_sub_background'))
        }
        .title($r('app.string.groups_title'))
    }
}
