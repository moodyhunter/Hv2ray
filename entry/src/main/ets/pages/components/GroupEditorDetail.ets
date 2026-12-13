/**
 * 组编辑器（pages/Configurations.ets）的右栏哑表单与左列派生视图，分工照 HomeEditSheet.ets：
 * 这里只管表单——保存/删除/更新订阅的判定与写盘都在 Configurations.ets（它持有 ConfigManager
 * 的变更入口），所以本文件不 import ConfigManager / fs / 订阅层，点按钮只是把事件抛回宿主。
 * 对照 Qv2ray 的 w_GroupManager：组名、是否订阅组、订阅地址与类型都在这里填。
 */
import Logger from '../../utils/Logging';
import { SubscriptionType } from '../../core/config/ConfigRecords';
import { HomeEditField } from './HomeEditSheet';

const TAG = 'Pages/GroupEditorDetail';

/**
 * 左列一行的派生视图，不持久化，只由 ConfigManager 的组数据推导。
 * @ObservedV2 而不是 interface 的理由与 HomeCommon.ets 的 HomeGroupRow 相同：
 * 列表的 Repeat 只按 .key() 判断某一项要不要更新，而组 id 在改名、订阅变化前后都是同一个值，
 * 所以实例按 id 复用、可观测性挂在 @Trace 属性上。
 */
@ObservedV2
export class ConfigGroupRow {
    /** 列表的键值：这个实例代表哪一组，一次定下就不变（缓存按 id 复用实例）。 */
    readonly id: string;
    @Trace name: string;
    @Trace memberCount: number = 0;
    /** 订阅标记：判据与 core 一致——subscription.address 非空。 */
    @Trace subscribed: boolean = false;

    constructor(id: string, name: string) {
        this.id = id;
        this.name = name;
    }
}

/**
 * 组编辑器的草稿。实例常驻在宿主上，打开前由宿主填好字段。
 * isSubscriptionGroup 是**界面概念**：初值由"已存地址是否为空"推导，
 * 落盘仍靠地址驱动（选"普通组"保存时宿主传空地址，见 Configurations.saveGroupEditor）。
 */
@ObservedV2
export class GroupEditorDraft {
    @Trace groupId: string = '';
    @Trace groupName: string = '';
    /** 打开时的组名，只读用途：标题绑它——绑 groupName 的话一打字标题就跟着变。 */
    @Trace originalGroupName: string = '';
    /** true = 新建模式：字段为空、没有删除按钮，保存走新建语义。 */
    @Trace createNew: boolean = false;
    /** 内置组（default / subscription）标记：删了会被 seedDefaultGroups 补回来，界面上不给删的入口。 */
    @Trace seeded: boolean = false;
    @Trace isSubscriptionGroup: boolean = false;
    @Trace subscriptionType: SubscriptionType = SubscriptionType.Auto;
    @Trace addressText: string = '';
    /** 该组已存订阅地址：决定"更新订阅"按钮与"上次更新于"那一行是否出现。 */
    @Trace hasSavedSubscription: boolean = false;
    /** 已拼好的只读一行（宿主用 group_updated_label + 时间/从未更新文案拼好），表单原样显示。 */
    @Trace updatedText: string = '';
    /** 更新订阅的多行结果：面板自己承载（组编辑器没有别处的消息列表）。 */
    @Trace messages: string[] = [];
}

/**
 * 左列的一行：组名、订阅标记（地址非空时）、成员数。点按整行把这一组交给宿主
 * （填草稿 + 打开详情）。选中高亮画在行自己的底色上（与 HomeListRow 同一批语义色 token）。
 */
@ComponentV2
export struct ConfigGroupListItem {
    @Require @Param row: ConfigGroupRow;
    @Require @Param isSelected: boolean;
    @Event onRowOpen: (groupId: string) => void = (_groupId: string): void => {
    };

    build() {
        ListItem() {
            Row({ space: 8 }) {
                Text(this.row.name)
                    .fontSize(14)
                    .fontColor($r('sys.color.font_primary'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .wordBreak(WordBreak.BREAK_ALL)
                    .layoutWeight(1)

                if (this.row.subscribed) {
                    // 订阅标记用文字而不是图标：图标在不同 symbol 库里可用性不一致，
                    // 而"这一组的连接是从订阅来的"这件事用两个字说得最清楚。
                    Text($r('app.string.group_subscribed_badge'))
                        .fontSize(11)
                        .fontColor($r('sys.color.brand'))
                        .padding({ left: 6, right: 6, top: 1, bottom: 1 })
                        .border({ width: 1, color: $r('sys.color.brand'), radius: 8 })
                }

                Text(`${this.row.memberCount}`)
                    .fontSize(12)
                    .fontColor($r('sys.color.font_tertiary'))
            }
            .alignItems(VerticalAlign.Center)
            .padding({ left: 12, right: 12, top: 10, bottom: 10 })
            .width('100%')
        }
        .borderRadius(12)
        .backgroundColor(this.isSelected
            ? $r('sys.color.ohos_id_color_component_activated_transparent')
            : $r('sys.color.comp_background_list_card'))
        .onClick((): void => {
            this.onRowOpen(this.row.id);
        })
    }
}

/**
 * 右栏的组编辑表单：组名、组类型（普通/订阅）、订阅类型与地址，外加保存 / 删除（编辑且非内置组时）
 * 与更新订阅（已存订阅时）按钮。保存/更新失败时表单不重置（由宿主决定何时刷新草稿），
 * 这里不判断任何结果。
 */
@ComponentV2
export struct GroupEditorDetailForm {
    @Require @Param draft: GroupEditorDraft;
    /** 保存或更新订阅进行中：禁掉保存与更新订阅按钮，免得连点并发两次写盘（宿主侧另有防重入旗）。 */
    @Param busy: boolean = false;
    /** 双栏模式下详情与组列表并排显示，返回键不该把详情弹掉（与 HomeDetail 同一条判定）。 */
    @Param isSplitMode: boolean = false;
    @Event onSave: () => void = (): void => {
    };
    @Event onDelete: (groupId: string) => void = (_groupId: string): void => {
    };
    @Event onUpdateSubscription: () => void = (): void => {
    };

    /**
     * 组类型的两个档位。**这份顺序就是下拉的索引**（onGroupTypePicked 与它必须同序，
     * 与 Settings.ets 的 autoConnectOptions 同一条做法）；候选用显式 SelectOption 常量构造，
     * 不靠数组字面量推断。
     */
    private groupTypeOptions(): SelectOption[] {
        const options: SelectOption[] = [];
        const plain: SelectOption = { value: $r('app.string.group_type_plain') };
        const subscription: SelectOption = { value: $r('app.string.group_type_subscription') };
        options.push(plain, subscription);
        return options;
    }

    private groupTypeLabel(): ResourceStr {
        return this.draft.isSubscriptionGroup
            ? $r('app.string.group_type_subscription')
            : $r('app.string.group_type_plain');
    }

    private onGroupTypePicked(index: number): void {
        if (index === 0) {
            this.draft.isSubscriptionGroup = false;
            return;
        }
        if (index === 1) {
            this.draft.isSubscriptionGroup = true;
            return;
        }
        Logger.Error(TAG, `group type option index out of range: ${index}`);
    }

    /** 订阅类型的三个档位。顺序与 subscriptionTypeAt() 同序。 */
    private subscriptionTypeOptions(): SelectOption[] {
        const options: SelectOption[] = [];
        const auto: SelectOption = { value: $r('app.string.sub_type_auto') };
        const base64: SelectOption = { value: $r('app.string.sub_type_base64') };
        const plain: SelectOption = { value: $r('app.string.sub_type_plain') };
        options.push(auto, base64, plain);
        return options;
    }

    /** 与 subscriptionTypeOptions() 同序；越界回 undefined。 */
    private subscriptionTypeAt(index: number): SubscriptionType | undefined {
        if (index === 0) {
            return SubscriptionType.Auto;
        }
        if (index === 1) {
            return SubscriptionType.Base64;
        }
        if (index === 2) {
            return SubscriptionType.Plain;
        }
        Logger.Error(TAG, `subscription type option index out of range: ${index}`);
        return undefined;
    }

    private subscriptionTypeLabel(): ResourceStr {
        if (this.draft.subscriptionType === SubscriptionType.Base64) {
            return $r('app.string.sub_type_base64');
        }
        if (this.draft.subscriptionType === SubscriptionType.Plain) {
            return $r('app.string.sub_type_plain');
        }
        return $r('app.string.sub_type_auto');
    }

    private onSubscriptionTypePicked(index: number): void {
        const type = this.subscriptionTypeAt(index);
        if (type === undefined) {
            return;
        }
        this.draft.subscriptionType = type;
    }

    /** 更新订阅的结果消息（照 HomeGroupEditSheet 的 messageList 形状搬来，面板是自己消息的唯一落点）。 */
    @Builder
    messageList() {
        Column({ space: 4 }) {
            ForEach(this.draft.messages, (message: string, index: number): void => {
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
        // 根节点必须是 NavDestination：这个组件是 Navigation 的 navDestination，
        // 裸容器当根时系统报 "can't find name in config file" → load page failed，
        // 右栏整栏渲染不出来（真机实测；与 HomeDetail.ets 的 build 同一做法）。
        NavDestination() {
            Column({ space: 12 }) {
                Scroll() {
                    Column({ space: 12 }) {
                        // 标题展示"正在编辑的是哪一个组"，尤其是列表里名字相近的组。
                        // 编辑模式绑打开时的快照（originalGroupName）而不是可编辑的 groupName。
                        Text(this.draft.createNew
                            ? $r('app.string.btn_new_group')
                            : $r('app.string.sheet_group_edit_title'))
                            .fontSize(14)
                            .fontWeight(FontWeight.Medium)
                            .fontColor($r('sys.color.font_secondary'))
                            .width('100%')
                        if (!this.draft.createNew) {
                            Text(this.draft.originalGroupName)
                                .fontSize(16)
                                .fontWeight(FontWeight.Bold)
                                .maxLines(1)
                                .textOverflow({ overflow: TextOverflow.Ellipsis })
                                .width('100%')
                        }

                        HomeEditField({
                            fieldLabel: $r('app.string.field_group_name'),
                            fieldValue: this.draft.groupName,
                            // 忙时连输入一起禁掉：删除与保存会交错改同一份表单，
                            // 在途那次成功后刷新的"已存值"会盖掉用户在途中敲的字。
                            fieldEnabled: !this.busy,
                            onFieldValue: (value: string): void => {
                                this.draft.groupName = value;
                            },
                        })

                        Column({ space: 4 }) {
                            Text($r('app.string.group_type'))
                                .fontSize(13)
                                .fontColor($r('sys.color.font_secondary'))
                            Select(this.groupTypeOptions())
                                .value(this.groupTypeLabel())
                                .enabled(!this.busy)
                                .width('100%')
                                .onSelect((index: number, value: string): void => {
                                    this.onGroupTypePicked(index);
                                })
                        }
                        .alignItems(HorizontalAlign.Start)
                        .width('100%')

                        if (this.draft.isSubscriptionGroup) {
                            Column({ space: 4 }) {
                                Text($r('app.string.sub_type'))
                                    .fontSize(13)
                                    .fontColor($r('sys.color.font_secondary'))
                                Select(this.subscriptionTypeOptions())
                                    .value(this.subscriptionTypeLabel())
                                    .enabled(!this.busy)
                                    .width('100%')
                                    .onSelect((index: number, value: string): void => {
                                        this.onSubscriptionTypePicked(index);
                                    })
                            }
                            .alignItems(HorizontalAlign.Start)
                            .width('100%')

                            HomeEditField({
                                fieldLabel: $r('app.string.field_subscription_address'),
                                fieldValue: this.draft.addressText,
                                fieldPlaceholder: $r('app.string.sub_address_hint'),
                                fieldEnabled: !this.busy,
                                onFieldValue: (value: string): void => {
                                    this.draft.addressText = value;
                                },
                            })

                            if (this.draft.hasSavedSubscription) {
                                // "上次更新于 …"是只读行：拼好的整串（含前缀与"从未更新"文案）由宿主给出，
                                // 表单不碰 formatEpochMs 也不选文案——判定与格式化都留在宿主。
                                Text(this.draft.updatedText)
                                    .fontSize(11)
                                    .fontColor($r('sys.color.font_tertiary'))
                                    .maxLines(1)
                                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                                    .width('100%')

                                Button($r('app.string.btn_update_subscription'))
                                    .width('100%')
                                    .enabled(!this.busy)
                                    .onClick((): void => {
                                        this.onUpdateSubscription();
                                    })
                            }
                        }

                        if (this.draft.messages.length > 0) {
                            this.messageList();
                        }
                    }
                    .width('100%')
                    // ArkUI 的 Scroll 在子组件小于自身视口时把子组件**居中**显示（真机实测：普通组
                    // 字段少，表单浮在右栏正中，标题从 y≈976 才开始）。minHeight: '100%' 相对 Scroll
                    // 视口解析，让内容至少占满视口、消除居中条件，同时不锁死高度——内容超高时
                    // （订阅组 + 一长串更新消息）仍撑得开、照旧可滚。别改成 .height('100%')，那会把
                    // 可滚动性一起锁掉。
                    .constraintSize({ minHeight: '100%' })
                }
                .layoutWeight(1)
                .width('100%')

                Row({ space: 8 }) {
                    // 保存是主动作走 EMPHASIZED；删除是破坏性动作，普通样式即可（与 Settings 同一档做法）。
                    Button($r('app.string.btn_save'))
                        .layoutWeight(1)
                        .buttonStyle(ButtonStyleMode.EMPHASIZED)
                        .enabled(!this.busy)
                        .onClick((): void => {
                            this.onSave();
                        })

                    // 删除只在"编辑既有组"时出现：新建没有可删的东西；内置组不给删——
                    // 与 planRemoveGroup 的兜底同一规则（删了 seedDefaultGroups 会补回来）。
                    // 忙时也禁掉：删除与保存各自走一次写盘，交错时"删掉正在保存的组"没有好结局。
                    if (!this.draft.createNew && !this.draft.seeded) {
                        Button($r('app.string.btn_delete'))
                            .layoutWeight(1)
                            .enabled(!this.busy)
                            .onClick((): void => {
                                this.onDelete(this.draft.groupId);
                            })
                    }
                }
                .width('100%')
            }
            .width('100%')
            .height('100%')
            .padding(16)
        }
        .title($r('app.string.cfg_editor_title'))
        .onBackPressed((): boolean => {
            // 双栏下导航栏本来就在旁边，弹出详情只会让内容区留白，直接消费返回事件
            // （与 HomeDetail 的同一条判定）。
            return this.isSplitMode;
        })
    }
}