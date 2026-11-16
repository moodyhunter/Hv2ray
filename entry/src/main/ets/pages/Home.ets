import { KernelEvent, KernelEventType, Utils } from '../utils/Common';
import { CommonEventUtils } from '../utils/CommonEventUtils';
import { GlobalKernelStatus, kernelStatusColor, kernelStatusLabel, textOfResource } from './PageCommon';
import { ConfigManager, ConfigChangeListener } from '../core/config/ConfigManager';
import { StreamObject } from '../core/config/Config';
import { JsonObject } from '../core/config/ConfigDefs';
import { HomeConnectionDetail } from './components/HomeDetail';
import { HomeConnectionListItem } from './components/HomeListRow';
import { HomeEditDraft, HomeEditSheetForm } from './components/HomeEditSheet';
import { HomeGroupsPage } from './components/HomeGroupsPage';
import {
    GROUP_HEADER_HEIGHT,
    GROUP_ITEM_SPACING,
    GROUP_SECTION_SPACING,
    HOME_MENU_OPTIONS,
    HomeConnectionRow,
    HomeGroupOption,
    HomeGroupRow
} from './components/HomeCommon';
import { VpnLauncher } from '../core/vpnlaunch/VpnLauncher';
import { Connection } from '../core/config/Connection';
import Logger from '../utils/Logging';
import { SymbolGlyphModifier } from '@kit.ArkUI';

const TAG = "Hv2ray-HomePage"

/**
 * Navigation 自适应分栏参数：宽度大于 NAV_BAR_WIDTH + MIN_CONTENT_WIDTH 时
 * NavigationMode.Auto 才进入双栏模式，否则自动降级为单栏。
 * NAV_BAR_MIN/MAX 是双栏下拖动分割线的允许区间；实际可用上限还会被 MIN_CONTENT_WIDTH 夹取。
 * NAV_BAR_WIDTH 是分栏的默认宽度，取值要能容下常见的长连接名（太窄会整列被省略号截断）。
 * 它同时决定双栏的触发门槛：调这个值要一并确认门槛仍在目标设备的窗口宽度之内。
 */
const DETAIL_ROUTE = 'homeConnectionDetail';
/**
 * 分组管理页的路由。它与详情页同级：都在这个 Navigation 的下一层，返回回到连接列表。
 * 两个路由都必须在这里定义——navDestination 的回调按名字分发，散在两处就会有一个进不去。
 */
const GROUPS_ROUTE = 'homeGroups';
const NAV_BAR_WIDTH = 400;
const NAV_BAR_MIN_WIDTH = 240;
const NAV_BAR_MAX_WIDTH = 520;
const MIN_CONTENT_WIDTH = 360;

const MAX_PORT = 65535;

interface HomeDetailParam {
    connectionIdValue: string;
}

/** 组管理页的参数：createNew = 打开就直接进"新建分组"的表单（加号按钮），否则只是管理。 */
interface HomeGroupsParam {
    createNew: boolean;
}

/**
 * 左列（分组 + 连接）与导航壳。其余几块在 pages/components/ 下：
 * - 一行连接怎么画：components/HomeListRow.ets
 * - 详情区（状态、流量、启停）：components/HomeDetail.ets
 * - 编辑半模态的表单：components/HomeEditSheet.ets
 * - 派生视图类型、行尺寸、行菜单参数：components/HomeCommon.ets
 * 这里留下的是：数据到派生视图的推导、增删改与校验、导航与分栏。
 * 起停内核不在这里，也不在 components/：入口调的是 core/vpnlaunch/VpnLauncher.ets。
 */
@ComponentV2
export struct Home {
    @Local private pathStack: NavPathStack = new NavPathStack();
    @Local private selectedConnection: string = '';
    @Local private isFullVpn: boolean = false;
    @Local private navMode: NavigationMode = NavigationMode.Stack;
    @Local private filterKeyword: string = '';
    @Local private groupRows: HomeGroupRow[] = [];
    /**
     * 派生视图的实例按 id 复用（见 refreshGroupRows）。列表的键值就是分组 id 和连接 id，
     * 实例身份必须稳定，内容变化才可能通过 components/HomeCommon.ets 里的 @Trace 属性传下去。
     * 族属标记不走这条路：它在行实例上是 readonly，那一行显示的值与 ConfigManager.familyOf 不一致时
     * 就把那一条从缓存里丢掉换新实例（见 refreshFamilies）。
     */
    private groupRowCache: Map<string, HomeGroupRow> = new Map();
    private connectionRowCache: Map<string, HomeConnectionRow> = new Map();
    @Local private isEditSheetShown: boolean = false;
    @Local private editDraft: HomeEditDraft = new HomeEditDraft();
    private configListener: ConfigChangeListener = (): void => {
        this.refreshGroupRows();
        // 刚才那次改动可能改过连接正文（导入、编辑地址、删连接、移动分组），族属要跟着重算。
        // 这一步不放在 refreshGroupRows 里：搜索框每个按键都会重算派生视图，那种改动不影响族属，
        // 每次按键都去问一遍 core 就是白付一次调用。
        void this.refreshFamilies();
    };

    async aboutToAppear() {
        CommonEventUtils.subscribeKernelEvent(async (kernelEvent: KernelEvent) => {
            if (kernelEvent.type === KernelEventType.Crashed) {
                await VpnLauncher.stop();
                // message 是分段后的错误内容，一段一行。内核没有给出任何一段时不能弹一个
                // 没有内容的对话框，这种情况也要说明失败本身。
                const detail = kernelEvent.message
                    .filter((line: string): boolean => line.length > 0)
                    .join('\n');
                const content: ResourceStr = detail.length > 0
                    ? detail
                    : $r('app.string.err_kernel_start_failed');
                await this.getUIContext()
                    .getPromptAction()
                    .showDialog({
                        message: content
                    })
                    .catch(() => {
                        Logger.Error(TAG, `show dialog failed!`);
                    });
            }
        });

        ConfigManager.onChanged(this.configListener);
        // 先把族属取到手，再建第一版列表：那一行标记要读连接正文才知道，而已经建好的行不会重新
        // 求值它的参数（见 components/HomeCommon.ets 里 HomeConnectionRow.family 的说明），
        // 所以"先建单行、到了再整片重建"就是启动时那次跳变。
        // 代价和原来的同名提示不一样了：那时是"组里没重名就一次 I/O 都不花"，现在冷启动要对
        // 每条连接各读一次正文（只有 core 那份缓存是冷的时候；填上之后就只是查表）。
        await this.refreshFamilies();
        this.refreshGroupRows();
    }

    /**
     * 重算所有连接的族属标记。要问的 id 是从 allGroups 全量收集的，**不**按搜索关键字过滤：
     * 过滤只影响显示，不该决定这条连接要不要取值——否则清掉关键字时又是满屏的读盘。
     * `ensureFamilies` 只保证把 core 那份进程内缓存取到最新（返回 void），它不参与"哪些行要重画"。
     */
    private async refreshFamilies(): Promise<void> {
        const ids: string[] = [];
        const requested: Set<string> = new Set<string>();
        for (const group of Array.from(ConfigManager.allGroups.values())) {
            for (const connId of group.connections) {
                // 一条连接可以被几个组同时引用，行实例也只有一份：问一次就够了。
                if (requested.has(connId)) {
                    continue;
                }
                requested.add(connId);
                ids.push(connId);
            }
        }
        try {
            await ConfigManager.ensureFamilies(ids);
        } catch (error) {
            Logger.Error(TAG, `failed to work out the connection families: ${JSON.stringify(error)}`);
            return;
        }
        // 失效判定只能拿"行实例上正在显示的值"和 core 的当前值比，不能靠 core 回报的差分：
        // 它那三条写正文的路径会在 notifyChanged() **之前**就把缓存更新到新值，core 看不见
        // "界面上还是旧值"——照着它的差分走，编辑地址（1.2.3.4 → 2001:db8::1）、订阅按身份复用
        // 同一个 id 换 IP 这两条最常见的路就一条都重画不了。冷启动填值、写正文、还原现在共用这一个判定。
        // 族属在行实例上是 readonly：要让这一行换值只能把它换成新实例 + 换键值（实测已经建好的行不会
        // 重新求值它传给 HdsListItem 的参数对象，见 AGENTS.md §8）。
        let stale = 0;
        for (const connId of Array.from(this.connectionRowCache.keys())) {
            const row = this.connectionRowCache.get(connId);
            if (row !== undefined && row.family !== ConfigManager.familyOf(connId)) {
                this.connectionRowCache.delete(connId);
                stale++;
            }
        }
        // 第一版列表还没建（aboutToAppear 里先取后建）时行缓存是空的，把 core 的缓存填上就够了。
        if (stale === 0) {
            return;
        }
        // 取族属只在配置变更和启动时发生，这里再走一遍派生视图不会把自己再触发一次。
        this.refreshGroupRows();
    }

    aboutToDisappear(): void {
        ConfigManager.offChanged(this.configListener);
    }

    /**
     * 左列表是 ConfigManager 数据的派生视图。这里不新建视图实例，而是按 id 取回上一次那个，
     * 再把内容写进被 @Trace 装饰的属性：分组名、成员数组、连接实例都在观测范围内，
     * 所以"键值没变、内容变了"的操作（还原备份、改名、移动分组）也能立刻反映到界面上。
     * 整份数组仍然重新赋值——那是给真正的增删分组换键值用的。
     */
    private refreshGroupRows(): void {
        const keyword = this.filterKeyword.trim().toLowerCase();
        const rows: HomeGroupRow[] = [];
        const liveGroups: Set<string> = new Set<string>();
        const liveConnections: Set<string> = new Set<string>();

        for (const group of Array.from(ConfigManager.allGroups.values())) {
            liveGroups.add(group.id);
            const connections: HomeConnectionRow[] = [];
            for (const connId of group.connections) {
                const connection = ConfigManager.getConnection(connId);
                if (!connection) {
                    Logger.Warn(TAG, `group ${group.id} references unknown connection ${connId}`);
                    continue;
                }
                liveConnections.add(connId);
                // 先绑定再过滤：缓存里的行不能因为关键字没命中就停在旧的连接实例上
                const row = this.takeConnectionRow(connection, group.id);
                if (keyword.length > 0 && connection.name.toLowerCase().indexOf(keyword) < 0) {
                    continue;
                }
                connections.push(row);
            }

            if (keyword.length > 0 && connections.length === 0) {
                continue;
            }

            const groupRow = this.takeGroupRow(group.id, group.name);
            groupRow.name = group.name;
            groupRow.connections = connections;
            rows.push(groupRow);
        }

        this.pruneRowCache(liveGroups, liveConnections);
        this.groupRows = rows;
    }

    private takeGroupRow(groupId: string, name: string): HomeGroupRow {
        const existing = this.groupRowCache.get(groupId);
        if (existing !== undefined) {
            return existing;
        }
        const created = new HomeGroupRow(groupId, name);
        this.groupRowCache.set(groupId, created);
        return created;
    }

    private takeConnectionRow(connection: Connection, groupId: string): HomeConnectionRow {
        const existing = this.connectionRowCache.get(connection.id);
        if (existing !== undefined) {
            // 还原备份之后同一个 id 对应的是新的 Connection 实例；移动分组会换归属。
            // 族属不在这里更新：它是 readonly，显示值和 core 当前值不一致时那一行已经被丢掉了
            // （refreshFamilies 的比对），走到这里只会拿到刚造出来的新实例。
            existing.connection = connection;
            existing.groupId = groupId;
            return existing;
        }
        // familyOf 只查 core 的进程内缓存，不读盘；缓存还没填的连接先按空串画，
        // 等 refreshFamilies 取到值、比对出这一行旧了再换新实例补上。
        const created = new HomeConnectionRow(connection, groupId, ConfigManager.familyOf(connection.id));
        this.connectionRowCache.set(connection.id, created);
        return created;
    }

    /** 只留还存在的分组和连接：删掉的不能留在缓存里，否则视图实例会一直涨。 */
    private pruneRowCache(liveGroups: Set<string>, liveConnections: Set<string>): void {
        for (const groupId of Array.from(this.groupRowCache.keys())) {
            if (!liveGroups.has(groupId)) {
                this.groupRowCache.delete(groupId);
            }
        }
        for (const connId of Array.from(this.connectionRowCache.keys())) {
            if (!liveConnections.has(connId)) {
                this.connectionRowCache.delete(connId);
            }
        }
    }

    private showDetail(connectionId: string): void {
        this.selectedConnection = connectionId;
        const param: HomeDetailParam = { connectionIdValue: connectionId };
        if (this.pathStack.size() > 0) {
            this.pathStack.replacePath({ name: DETAIL_ROUTE, param: param });
        } else {
            this.pathStack.pushDestination({ name: DETAIL_ROUTE, param: param })
                .catch(() => {
                    Logger.Error(TAG, `failed to open ${DETAIL_ROUTE}`);
                });
        }
    }

    /**
     * 打开分组管理页。总是 push（不用 replacePath）：详情页可能就在栈里，用户要从组页
     * 返回到原来的位置，而不是把详情换掉。双栏下它占内容列，返回回到详情。
     */
    private showGroups(createNew: boolean): void {
        const param: HomeGroupsParam = { createNew: createNew };
        this.pathStack.pushPath({ name: GROUPS_ROUTE, param: param });
    }

    @Builder
    homeActions() {
        Menu() {
            MenuItem({
                content: $r('app.string.menu_group_manage'),
                symbolStartIcon: new SymbolGlyphModifier($r('sys.symbol.square_grid_2x2'))
                    .fontColor([$r('sys.color.icon_primary')])
            })
                .onClick((): void => {
                    this.showGroups(false);
                })
        }
    }

    /**
     * 双栏模式下内容区默认为空，这里补上详情页，保证宽屏（平板 / 2in1）上
     * 状态、流量、启停按钮与适配前一样始终可见。
     */
    private onNavigationModeChanged(mode: NavigationMode): void {
        this.navMode = mode;
        if (mode === NavigationMode.Split && this.pathStack.size() === 0) {
            this.showDetail(this.selectedConnection);
        }
    }

    private textOf(name: Resource): string {
        // 实现挪到 components/HomeCommon.ets 的 textOfResource：分组管理页也要同一份（吞异常的方式必须一致）。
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

    private confirmDeleteConnection(row: HomeConnectionRow): void {
        const title = `${this.textOf($r('app.string.del_title'))}: ${row.connection.name}`;
        this.getUIContext()
            .showAlertDialog({
                title: title,
                message: $r('app.string.del_message'),
                primaryButton: {
                    value: $r('app.string.btn_cancel'),
                    action: (): void => {
                    }
                },
                secondaryButton: {
                    value: $r('app.string.btn_delete'),
                    action: (): void => {
                        this.doDeleteConnection(row);
                    }
                }
            });
    }

    private async doDeleteConnection(row: HomeConnectionRow): Promise<void> {
        const removed = await ConfigManager.removeConnection(row.connection.id);
        if (!removed) {
            await this.showFormError($r('app.string.msg_save_failed'));
            return;
        }

        if (this.selectedConnection === row.connection.id) {
            this.selectedConnection = '';
            if (this.navMode === NavigationMode.Split) {
                // 双栏下右侧不能留空，换成空选中态的详情页。
                this.showDetail('');
            } else if (this.pathStack.size() > 0) {
                this.pathStack.pop();
            }
        }
        this.refreshGroupRows();
    }

    private async openEditSheet(row: HomeConnectionRow): Promise<void> {
        const draft = this.editDraft;
        draft.connId = row.connection.id;
        draft.connName = row.connection.name;
        draft.groupId = row.groupId;
        draft.hostText = '';
        draft.portText = '';
        draft.protocolText = '';
        draft.transportText = '';

        const options: HomeGroupOption[] = [];
        for (const group of Array.from(ConfigManager.allGroups.values())) {
            const option: HomeGroupOption = { id: group.id, name: group.name };
            options.push(option);
        }
        draft.groupOptions = options;

        const root = await ConfigManager.loadConnectionFromFile(row.connection.id);
        if (!root || !root.outbounds || root.outbounds.length === 0) {
            Logger.Error(TAG, `connection ${row.connection.id} has no outbound to edit`);
            await this.showFormError($r('app.string.err_config_unreadable'));
            return;
        }

        const outbound = root.outbounds[0];
        draft.protocolText = outbound.protocol ?? '';
        draft.transportText = outbound.streamSettings?.transport ?? '';
        const settings = outbound.settings;
        if (settings) {
            const address = settings['address'];
            const port = settings['port'];
            draft.hostText = typeof address === 'string' ? address : '';
            if (typeof port === 'number') {
                draft.portText = port.toString();
            } else if (typeof port === 'string') {
                draft.portText = port;
            }
        }

        this.isEditSheetShown = true;
    }

    private async saveEditDraft(): Promise<void> {
        const draft = this.editDraft;
        const connId = draft.connId;
        if (connId.length === 0) {
            this.isEditSheetShown = false;
            return;
        }

        const name = draft.connName.trim();
        if (name.length === 0) {
            await this.showFormError($r('app.string.err_name_required'));
            return;
        }

        const portText = draft.portText.trim();
        if (!Utils.isUnsignedDecimal(portText)) {
            await this.showFormError($r('app.string.err_port_invalid'));
            return;
        }
        const portValue = parseInt(portText);
        if (portValue <= 0 || portValue > MAX_PORT) {
            await this.showFormError($r('app.string.err_port_invalid'));
            return;
        }

        const host = draft.hostText.trim();
        if (host.length === 0) {
            await this.showFormError($r('app.string.err_host_required'));
            return;
        }

        if (!await ConfigManager.renameConnection(connId, name)) {
            await this.showFormError($r('app.string.msg_save_failed'));
            return;
        }

        const currentGroup = ConfigManager.getGroupOfConnection(connId);
        if (!currentGroup || currentGroup.id !== draft.groupId) {
            if (!await ConfigManager.moveConnection(connId, draft.groupId)) {
                await this.showFormError($r('app.string.msg_save_failed'));
                return;
            }
        }

        const root = await ConfigManager.loadConnectionFromFile(connId);
        if (root && root.outbounds && root.outbounds.length > 0) {
            const outbound = root.outbounds[0];
            const protocol = draft.protocolText.trim();
            if (protocol.length > 0) {
                outbound.protocol = protocol;
            }
            if (outbound.settings === undefined) {
                outbound.settings = new JsonObject();
            }
            outbound.settings['address'] = host;
            outbound.settings['port'] = portValue;

            const transport = draft.transportText.trim();
            if (transport.length > 0) {
                if (outbound.streamSettings === undefined) {
                    outbound.streamSettings = new StreamObject();
                }
                outbound.streamSettings.transport = transport;
            }

            if (!await ConfigManager.updateConnectionContent(connId, root)) {
                await this.showFormError($r('app.string.msg_save_failed'));
                return;
            }
        }

        this.isEditSheetShown = false;
        try {
            this.getUIContext()
                .getPromptAction()
                .showToast({ message: $r('app.string.msg_conn_saved') });
        } catch (error) {
            Logger.Error(TAG, `failed to show saved toast: ${JSON.stringify(error)}`);
        }
        this.refreshGroupRows();
    }

    @Builder
    detailPageMap(name: string, param: Object) {
        if (name === DETAIL_ROUTE) {
            HomeConnectionDetail({
                connectionIdValue: (param as HomeDetailParam).connectionIdValue,
                isFullVpnValue: this.isFullVpn,
                isSplitMode: this.navMode === NavigationMode.Split,
                onFullVpnChange: (isFullVpn: boolean): void => {
                    this.isFullVpn = isFullVpn;
                },
            })
        }
        if (name === GROUPS_ROUTE) {
            HomeGroupsPage({ createNew: this.groupsParamWantsNew(param) })
        }
    }

    /**
     * 组页参数里的 createNew。系统会把 param 原样递过来，可能是 undefined（别的入口 pushPath
     * 没带参数），所以按 Record 取字段再 typeof 判定——不在 @Builder 里声明局部变量。
     */
    private groupsParamWantsNew(param: Object): boolean {
        const fields = param as Record<string, Object | undefined>;
        const wants = fields['createNew'];
        return typeof wants === 'boolean' && wants;
    }

    @Builder
    kernelStatusSummary() {
        Row({ space: 8 }) {
            Circle()
                .width(12)
                .height(12)
                .foregroundColor(kernelStatusColor(GlobalKernelStatus.status))
            Text(kernelStatusLabel(GlobalKernelStatus.status))
                .fontSize(14)
        }
        .padding({ left: 8, top: 4, bottom: 4 })
        .width('100%')
    }

    @Builder
    groupHeader(groupRow: HomeGroupRow) {
        Row({ space: 8 }) {
            Text(groupRow.name)
                .fontSize(16)
                .fontWeight(FontWeight.Bold)
                .fontColor($r('sys.color.font_primary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .wordBreak(WordBreak.BREAK_ALL)
                .layoutWeight(1)
            Text(`${groupRow.connections.length}`)
                .fontSize(12)
                .fontColor($r('sys.color.font_tertiary'))
            // 组的增删改查不在这里做：组管理页是唯一入口。菜单挂在图标上（触屏有入口），
            // 整个组头不加点击——列表滚动时长按组头很容易误触发跳转。
            SymbolGlyph($r('sys.symbol.ellipsis_circle'))
                .fontSize(18)
                .fontColor([$r('sys.color.icon_secondary')])
                .width(32)
                .height(32)
                .accessibilityText($r('app.string.menu_group_manage'))
                .bindMenu(this.homeActions, HOME_MENU_OPTIONS)
        }
        // 分组用的是 ListItemGroupStyle.NONE，没有系统内边距，组头的左右间距自己给。
        .padding({ left: 8, right: 8 })
        .width('100%')
        .height(GROUP_HEADER_HEIGHT)
    }

    @Builder
    editSheet() {
        HomeEditSheetForm({
            draft: this.editDraft,
            onSave: (): void => {
                this.saveEditDraft();
            },
            onCancel: (): void => {
                this.isEditSheetShown = false;
            },
        })
    }

    /**
     * 这个加号按钮原先没有接任何动作（界面上一直是个空壳）。现在它是"新建分组"的入口：
     * 新建连接还没有表单可走（连接的来源是导入/订阅），所以先给组这一层。
     */
    @Builder
    addSomethingButton() {
        Button({ type: ButtonType.Circle }) {
            SymbolGlyph($r('sys.symbol.plus'))
                .fontColor([$r('sys.color.font_on_primary')])
                .fontSize(24)
        }
        .backgroundColor($r('sys.color.brand'))
        .width(48)
        .height(48)
        .accessibilityText($r('app.string.btn_new_group'))
        .onClick((): void => {
            this.showGroups(true);
        })
    }

    build() {
        Navigation(this.pathStack) {
            Column({ space: 4 }) {
                this.kernelStatusSummary();

                Search({ placeholder: $r('app.string.list_search_hint'), value: this.filterKeyword })
                    .width('100%')
                    .onChange((value: string): void => {
                        this.filterKeyword = value;
                        this.refreshGroupRows();
                    })
                    .onSubmit((value: string): void => {
                        this.filterKeyword = value;
                        this.refreshGroupRows();
                    })

                if (this.groupRows.length === 0) {
                    Text($r('app.string.list_empty_hint'))
                        .fontSize(13)
                        .fontColor($r('sys.color.font_tertiary'))
                        .padding(8)
                }

                // 分组列表：组头吸顶。分组本身不用 ListItemGroupStyle.CARD——HdsListItemCard 已经
                // 是卡片了，再套一层分组卡就会出现两层外框和双重内边距。
                List({ space: GROUP_SECTION_SPACING }) {
                    Repeat(this.groupRows)
                        .each((groupItem: RepeatItem<HomeGroupRow>) => {
                            ListItemGroup({
                                header: this.groupHeader(groupItem.item),
                                space: GROUP_ITEM_SPACING,
                                style: ListItemGroupStyle.NONE
                            }) {
                                Repeat(groupItem.item.connections)
                                    .each((connectionItem: RepeatItem<HomeConnectionRow>) => {
                                        HomeConnectionListItem({
                                            row: connectionItem.item,
                                            endpointFamily: connectionItem.item.family,
                                            isSelected: this.selectedConnection === connectionItem.item.connection.id,
                                            onRowOpen: (connectionId: string): void => {
                                                this.showDetail(connectionId);
                                            },
                                            onEditRequested: (row: HomeConnectionRow): void => {
                                                this.openEditSheet(row);
                                            },
                                            onDeleteRequested: (row: HomeConnectionRow): void => {
                                                this.confirmDeleteConnection(row);
                                            },
                                        })
                                    })
                                    .key((row: HomeConnectionRow): string =>
                                        // connId 之外带上这一行的族属：族属要读正文才知道，比这一项建好时
                                        // 晚到，而已建好的行不会重新求值它传给 HdsListItem 的参数对象。
                                        // 换新实例 + 换键值才会重画，所以那个值进了键值。
                                        `${row.connId}|${row.family}`)
                            }
                        })
                        .key((item: HomeGroupRow): string => item.id)
                }
                .sticky(StickyStyle.Header)
                .layoutWeight(1)

                Row() {
                    this.addSomethingButton();
                }
                .hitTestBehavior(HitTestMode.Transparent)
                .justifyContent(FlexAlign.Center)
                .width('100%')
                .position({ bottom: '20vp' })
            }
            .backgroundColor($r('sys.color.background_secondary'))
            .padding(8)
            .width('100%')
            .height('100%')
            .bindSheet($$this.isEditSheetShown, this.editSheet, {
                detents: [SheetSize.MEDIUM, SheetSize.LARGE],
                dragBar: true,
                showClose: true,
                title: { title: $r('app.string.sheet_edit_title') }
            })
        }
        .navDestination(this.detailPageMap)
        .mode(NavigationMode.Auto)
        .navBarWidth(NAV_BAR_WIDTH)
        // 只设 navBarWidth 时分割线不可拖；给了区间就能拖拽调宽（双栏模式生效）。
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
