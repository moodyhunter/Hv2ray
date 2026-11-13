/**
 * Home 这一族页面（Home / HomeListRow / HomeDetail / HomeEditSheet）共用的东西：
 * 列表的派生视图类型、行与分组的尺寸、行菜单参数。
 * 不给其它页面用；其它页面的共用件在 PageCommon.ets。
 * 起停内核不在这里：装配与副作用都在 core/vpnlaunch/ 下。
 */
import { Connection } from '../../core/config/Connection';

/**
 * 行高与组头高度显式固定；HdsListItemCard 的 cardHeight 用同一个值。
 * cardWidth 不要给百分比，见 HomeListRow 里的说明。
 */
export const ROW_HEIGHT = 48;
export const GROUP_HEADER_HEIGHT = 40;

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
 */
@ObservedV2
export class HomeConnectionRow {
    /**
     * 列表的键值用它，不用 connection.id：后者穿过一个可变的 @Trace 属性，
     * 而键值要的是"这个实例代表哪条连接"这种一次定下就不变的事实
     * （缓存本来就按 id 复用实例，见 Home.takeConnectionRow）。
     */
    readonly connId: string;
    /**
     * 还原备份会让同名同 id 的连接换成新实例，所以这一层也要 @Trace；
     * 不换实例的改名由 Connection 自己的 @Trace name 覆盖。
     */
    @Trace connection: Connection;
    /** 只在事件回调里读（打开编辑表单时取归属），不进 build，因此不需要被观测。 */
    groupId: string;

    constructor(connection: Connection, groupId: string) {
        this.connId = connection.id;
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
