import Logger from "../utils/Logging";
import { ConfigManager, IImportedConnection, SUBSCRIPTION_GROUP_ID } from "../core/config/ConfigManager";
import { ArkTsBase64Codec, decodeShareLink } from "../core/sharelink/ShareLinkSupport";
import { fetchSubscriptionBody } from "../core/subscription/SubscriptionFetcher";
import { parseSubscriptionBody } from "../core/subscription/SubscriptionModel";
import { textOfResource } from "./PageCommon";

const TAG = 'Pages/Configuration';

/**
 * 订阅页：拉一份正文、看一眼、导进来。
 * 正文怎么解（base64 还是明文、每行是什么链接、哪些要跳过）不在这里——那是
 * core/subscription/SubscriptionModel.ets 的判定，用例不建 context 就能跑。
 * 这个文件只负责：取回文本、把结果交给 ConfigManager、把 notes 显示出来。
 */

@ComponentV2
export struct Configurations {
    @Local private subscriptionLink: string = 'http://127.0.0.1:8000/sub.txt';
    @Local private subscriptionContent: string[] = [];
    @Local private decoded: string[] = [];
    // 解析失败的原因与"字段被折叠/丢弃"的说明：这些信息必须能让用户看到，
    // 只写日志等于没说（解析器已经把 notes 结构化交回来了）。
    @Local private messages: string[] = [];
    @Local private useProxy: boolean = false;

    aboutToAppear(): void {

    }

    private async doGetSubscriptionData(): Promise<void> {
        const body = await fetchSubscriptionBody(this.subscriptionLink);
        if (body === undefined) {
            // 原因（超时、DNS、HTTP 状态）在 SubscriptionFetcher 里落日志，这里只给一句能看懂的话。
            this.messages = [this.textOf($r('app.string.err_sub_fetch_failed'))];
            this.subscriptionContent = [];
            return;
        }
        // 只存原文。正文是 base64 还是明文逐行、每行是什么链接，都归 SubscriptionModel 判——
        // 那个判定要能用例覆盖，留在页面里就只能真机点一遍了。
        this.subscriptionContent = body.trim().split('\n');
        this.messages = [];
    }

    private textOf(name: Resource): string {
        return textOfResource(TAG, this.getUIContext(), name);
    }

    private async decode(): Promise<void> {
        this.decoded = [];
        this.messages = [];

        const parsed = parseSubscriptionBody(this.subscriptionContent.join('\n'), new ArkTsBase64Codec(), decodeShareLink);
        for (const note of parsed.notes) {
            this.messages.push(note);
        }
        for (const entry of parsed.entries) {
            this.decoded.push(entry.name);
        }
        parsed.groups.forEach((entries: IImportedConnection[], groupName: string): void => {
            for (const entry of entries) {
                this.decoded.push(`${groupName} / ${entry.name}`);
            }
        });

        // 这份地址就是"这个组的订阅"，存下来；不存的话这个页面上的操作就是无凭据的一次性导入，
        // 分组管理页也看不到"上次更新"。
        const link = this.subscriptionLink.trim();
        if (link.length > 0) {
            await ConfigManager.setGroupSubscription(SUBSCRIPTION_GROUP_ID, link);
        }

        // 一次导入而不是逐条写：逐条会把同一个 groups.json 重写 N 次，而且重复点按就重复入库。
        if (parsed.entries.length > 0) {
            const summary = await ConfigManager.importConnections(parsed.entries, SUBSCRIPTION_GROUP_ID);
            this.messages.push(`${this.textOf($r('app.string.msg_sub_imported'))} ${summary.created}, ` +
                `${this.textOf($r('app.string.msg_sub_updated'))} ${summary.updated}`);
        }
        // 带名字的整包（ssd:// 机场包）各自开一个组。这里按序 await：原先是 forEach + void (async ()…)
        // 的 fire-and-forget，decode() 返回时这些写入还没完成，退出时机不确定。
        for (const groupName of Array.from(parsed.groups.keys())) {
            const entries = parsed.groups.get(groupName);
            if (entries === undefined) {
                continue;
            }
            const created = await ConfigManager.createGroup(groupName);
            if (created.id.length === 0 || !created.persisted) {
                this.messages.push(`${this.textOf($r('app.string.msg_save_failed'))} ${groupName}`);
                continue;
            }
            const summary = await ConfigManager.importConnections(entries, created.id);
            this.messages.push(`${this.textOf($r('app.string.msg_group_imported'))} ${groupName}, ` +
                `${this.textOf($r('app.string.msg_sub_imported'))} ${summary.created}, ` +
                `${this.textOf($r('app.string.msg_sub_updated'))} ${summary.updated}`);
        }
    }


    @Builder
    useProxyCheckbox() {
        Row() {
            Checkbox()
                .select(this.useProxy!!)
            Text($r('app.string.cfg_use_proxy'))
        }
    }

    @Builder
    messageList() {
        Column({ space: 8 }) {
            Text($r('app.string.cfg_messages'))
            List({ space: 8 }) {
                ForEach(this.messages, (message: string) => {
                    ListItem() {
                        Text(message)
                            .maxLines(3)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                            .wordBreak(WordBreak.BREAK_ALL)
                    }
                    .border({ color: Color.Orange, width: 1 })
                    .backgroundColor($r('sys.color.gray_03'))
                }, (item: string, index: number): string => `${index}_${item}`)
            }
            .width('100%')
            .layoutWeight(1)
            .backgroundColor($r('sys.color.gray_02'))
        }
        .width('100%')
    }

    build() {
        Column({ space: 16 }) {
            // 以本容器宽度为参照划分断点：窄屏输入框与操作分行，宽屏一行排完。
            // columns 必须显式写 12，否则 API 20 起默认按 {xs:2,sm:4,md:8,lg:12} 夹取 span。
            GridRow({
                gutter: { x: 8, y: 8 },
                columns: 12,
                breakpoints: { reference: BreakpointsReference.ComponentSize }
            }) {
                GridCol({ span: { xs: 12, sm: 12, md: 6, lg: 8 } }) {
                    TextInput({ placeholder: $r('app.string.cfg_sub_link_hint'), text: this.subscriptionLink!! })
                        .width('100%')
                }

                GridCol({ span: { xs: 6, sm: 6, md: 3, lg: 2 } }) {
                    this.useProxyCheckbox();
                }

                GridCol({ span: { xs: 6, sm: 6, md: 3, lg: 2 } }) {
                    Button($r('app.string.cfg_btn_get'))
                        .width('100%')
                        .onClick(async () => {
                            Logger.Warn(TAG, `GET using proxy: ${this.useProxy}`)
                            await this.doGetSubscriptionData();
                        })
                }
            }
            .alignItems(ItemAlign.Center)
            .width('100%')

            Column({ space: 8 }) {
                Text($r('app.string.cfg_sub_content'))
                List({ space: 8 }) {
                    ForEach(this.subscriptionContent, (item: string) => {
                        ListItem() {
                            Text(item)
                                .maxLines(2)
                                .textOverflow({ overflow: TextOverflow.Ellipsis })
                                .wordBreak(WordBreak.BREAK_ALL)
                        }
                        .border({ color: Color.Red, width: 1 })
                        .backgroundColor($r('sys.color.gray_03'))
                    }, (item: string, index: number): string => `${index}_${item}`)
                }
                .width('100%')
                .layoutWeight(1)
                .backgroundColor($r('sys.color.gray_02'))
            }
            .layoutWeight(1)
            .width('100%')

            Button($r('app.string.cfg_btn_decode'))
                .margin(16)
                .onClick(async () => {
                    await this.decode();
                })

            Column({ space: 8 }) {
                Text($r('app.string.cfg_decoded_content'))
                List({ space: 8 }) {
                    ForEach(this.decoded, (item: string) => {
                        ListItem() {
                            Text(item)
                                .maxLines(2)
                                .textOverflow({ overflow: TextOverflow.Ellipsis })
                                .wordBreak(WordBreak.BREAK_ALL)
                        }
                        .border({ color: Color.Green, width: 1 })
                        .backgroundColor($r('sys.color.gray_03'))
                    }, (item: string, index: number): string => `${index}_${item}`)
                }
                .width('100%')
                .layoutWeight(1)
                .backgroundColor($r('sys.color.gray_02'))
            }
            .layoutWeight(1)
            .width('100%')

            // 失败原因与"字段被折叠"的说明：没有这一段，导入就是"要么全成要么静默失败"
            Column() {
                this.messageList();
            }
            .layoutWeight(1)
            .width('100%')
        }
        .width('100%')
        .height('100%')
        .padding(8)
    }
}