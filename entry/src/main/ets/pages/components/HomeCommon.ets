/**
 * Home 这一族页面（Home / HomeListRow / HomeDetail / HomeEditSheet / HomeGroupsPage）共用的东西：
 * 列表的派生视图类型、行与分组的尺寸、行菜单参数。
 * 不给其它页面用；其它页面的共用件在 PageCommon.ets（取文案、格式化时间）。
 * 起停内核不在这里：装配与副作用都在 core/vpnlaunch/ 下。
 */
import { Connection } from '../../core/config/Connection';

/**
 * 行高与组头高度显式固定；HdsListItemCard 的 cardHeight 用同一个值。
 * cardWidth 不要给百分比，见 HomeListRow 里的说明。
 */
export const ROW_HEIGHT = 48;
export const GROUP_HEADER_HEIGHT = 40;
/** 分组管理页的一行有两行文字（组名 + 订阅/更新时间），比连接行高。 */
export const GROUP_ROW_HEIGHT = 64;

/** 卡片间距：组内 4vp，组之间 6vp。分组不再用 CARD 样式，所以这两个值就是全部的间隔 */
export const GROUP_ITEM_SPACING = 4;
export const GROUP_SECTION_SPACING = 6;

/**
 * 菜单模态化：点非菜单区域时不再穿透触发下层 ListItem 的点击。
 * mask 在 2in1 上不生效（系统配置不显示菜单蒙层），所以真正起作用的是 modalMode；
 * 两者都给，手机/平板上有蒙层，2in1 上靠 modalMode 拦住穿透。
 */
export const HOME_MENU_OPTIONS: MenuOptions = {
    modalMode: ModalMode.TARGET_WINDOW,
    mask: true,
};

/**
 * 列表渲染用的派生视图，不持久化，只由 ConfigManager 的数据推导。
 *
 * 这两个视图是 @ObservedV2 类而不是 interface：左列表的 Repeat 用的是全量加载模式，
 * 它只按 .key() 判断数据项有没有更新——Repeat 指南的「懒加载能力说明」写得很直白：
 * 键值相同的情况下，数据变了页面也不刷新。而分组 id 和连接 id 在还原备份、改名、
 * 移动分组前后都是同一个值，所以"重新推导并换掉整个数组"这条路反映不了内容变化，
 * 只能把可观测性挂在属性上：Home 按 id 复用实例，这里用 @Trace 驱动更新。
 * 例外是连接行的族属标记：那种"晚到的值"靠 @Trace 反映不出来，只能换新实例 + 换键值，
 * 所以它是 readonly（见下面的 family 与 Home.refreshFamilies）。
 */
@ObservedV2
export class HomeConnectionRow {
    /**
     * 列表的键值用它，不用 connection.id：后者穿过一个可变的 @Trace 属性，
     * 而键值要的是"这个实例代表哪条连接"这种一次定下就不变的事实
     * （缓存本来就按 id 复用实例，见 Home.takeConnectionRow）。
     * **例外**：连接行的键值后面还接了这一行的族属标记（Home 里内层 Repeat 的 .key）。
     * 族属要读 connections/<id>.json 的正文才知道，比这一项建好时晚到，而已经建好的行不会重新求值
     * 它传给 HdsListItem 的参数对象——换这一行的实例 + 换键值才会重画，所以那个值进了键值
     * （见下面的 family）。组的键值不放这种东西。
     */
    readonly connId: string;
    /**
     * 这一行的地址族属标记：'IPv4' / 'IPv6'，空串 = 不显示。文字由 core 给出
     * （`ConfigManager.familyOf`），页面不再拼、也不再判断"有没有重名"。
     * **为什么是 readonly 而不是 @Trace**：AGENTS.md §8 实测过——已经建好的行不会重新求值它传给
     * `HdsListItem` 的参数对象（挂 @Trace、换 `Repeat` 键值、宿主 @Local→@Param 三条路都不会让
     * 那一行的 build 再跑），所以族属变了只能换新实例 + 换键值：Home.refreshFamilies 把"这一行显示的
     * 值 ≠ ConfigManager.familyOf 的当前值"的那几条从行缓存里丢掉，再走一遍派生视图。在这里加 @Trace
     * 只是多一个不起作用的装饰。
     * 构造时读的是当时的缓存值（`ConfigManager.familyOf` 同步、不读盘）：缓存还没填的连接先按空串画，
     * 等 `ensureFamilies` 把值取到、下一轮比对出这一行旧了再换新实例补上——所以取族属的时机与画行
     * 分开是可接受的。**判定不能挪到 core 那边**：core 写正文时会在通知之前先更新它自己的缓存，
     * 它不知道界面上显示的是什么（见 Home.refreshFamilies）。
     */
    readonly family: string;
    /**
     * 还原备份会让同名同 id 的连接换成新实例，所以这一层也要 @Trace；
     * 不换实例的改名由 Connection 自己的 @Trace name 覆盖——**这条没单独验证过**：同名提示那条
     * 实测到的恰恰是"已经建好的行不重求值它的参数"（见 AGENTS.md §8）。要改这条先验证改名。
     */
    @Trace connection: Connection;
    /** 只在事件回调里读（打开编辑表单时取归属），不进 build，因此不需要被观测。 */
    groupId: string;

    constructor(connection: Connection, groupId: string, family: string) {
        this.connId = connection.id;
        this.family = family;
        this.connection = connection;
        this.groupId = groupId;
    }
}

@ObservedV2
export class HomeGroupRow {
    readonly id: string;
    @Trace name: string;
    @Trace connections: HomeConnectionRow[] = [];

    constructor(id: string, name: string) {
        this.id = id;
        this.name = name;
    }
}

export interface HomeGroupOption {
    id: string;
    name: string;
}

/**
 * 分组管理页（HomeGroupsPage）的一行。和 HomeGroupRow 分开是有意的：那一行要的是连接实例，
 * 这一行要的是组的元信息（成员数、订阅地址、上次更新时间），两者更新的东西不一样。
 *
 * 同样必须是 @ObservedV2 + @Trace：Repeat 只按 .key() 判断数据项有没有变，组 id 在改名、
 * 改订阅前后都是同一个值，键值不变内容变了就不会刷新（见上面的说明）。页面按 id 复用实例，
 * 内容写进这些 @Trace 属性。
 */
@ObservedV2
export class HomeGroupManageRow {
    readonly id: string;
    /** 内置组（default / subscription）不给删，界面上先把那一项藏掉。 */
    @Trace seeded: boolean = false;
    @Trace name: string = '';
    @Trace memberCount: string = '';
    /** 空串 = 这个组不是订阅组。 */
    @Trace subscriptionAddress: string = '';
    /** 已经拼好的"上次更新于 …"或"从未更新"；空串 = 不是订阅组，界面上不显示这一行。 */
    @Trace updatedText: string = '';

    constructor(id: string) {
        this.id = id;
    }
}

