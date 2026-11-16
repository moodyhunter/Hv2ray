import { http } from "@kit.NetworkKit";
import Logger from "../utils/Logging";
import { decodeBase64, decodeShareLink } from "../core/sharelink/ShareLinkSupport";
import { ConfigManager, IImportedConnection } from "../core/config/ConfigManager";
import { ConfigRoot, Outbound } from "../core/config/Config";

const TAG = 'Pages/Configuration';

// 一条内核配置 = 主出站 + 本工程自己的默认路由骨架（inbounds/router 由 Generation 在启动时补全）。
function configRootOf(outbound: Outbound): ConfigRoot {
    return {
        inbounds: [],
        outbounds: [outbound],
        router: {
            domainStrategy: 'IpIfNonMatch',
            rule: []
        }
    };
}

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
        try {
            const req = http.createHttp();
            let options: http.HttpRequestOptions = {
                // usingProxy: {
                // host: '127.0.0.1',
                // port: 12345,
                // exclusionList: []
                // }
            };
            let response = await req.request(this.subscriptionLink, options);
            // 对照 Qv2ray 的 SimpleBase64Decoder：正文里已经有 "://" 就按纯文本逐行拆，
            // 否则先做 base64（含 base64url 与缺 padding）解码。无条件解码会把明文列表解成乱码。
            const body = (response.result as string).trim();
            const content = body.includes('://') ? body : (decodeBase64(body) ?? body);
            this.subscriptionContent = content.split('\n');
            this.messages = [];
        } catch (e) {
            Logger.Error(TAG, `error: ${JSON.stringify(e)}`);
            this.messages = [`订阅拉取失败：${JSON.stringify(e)}`];
        }
    }

    private async decode(): Promise<void> {
        this.decoded = [];
        this.messages = [];

        // 普通链接进"Subscription"组；带 groupName 的（ssd:// 机场包）各自开一个组。
        const plain: IImportedConnection[] = [];
        const byGroup: Map<string, IImportedConnection[]> = new Map();

        for (const rawLine of this.subscriptionContent) {
            // 对照 Qv2ray 的批量导入：跳过空行与注释行，并提醒"订阅链接当成分享链接"这个常见错误。
            const line = rawLine.trim();
            if (line.length === 0 || line.startsWith('#') || line.startsWith('//')) {
                continue;
            }
            if (line.startsWith('https://')) {
                this.messages.push('跳过一行：它看起来是订阅地址，不是分享链接');
                continue;
            }

            const result = decodeShareLink(line);
            if (!result.ok) {
                this.messages.push(`跳过一行：${result.reason}`);
                continue;
            }
            for (const note of result.notes) {
                this.messages.push(`已导入，但有说明：${note}`);
            }

            for (const connection of result.connections) {
                const entry: IImportedConnection = { name: connection.name, content: configRootOf(connection.outbound) };
                if (result.groupName.length > 0) {
                    const bucket = byGroup.get(result.groupName);
                    if (bucket === undefined) {
                        byGroup.set(result.groupName, [entry]);
                    } else {
                        bucket.push(entry);
                    }
                } else {
                    plain.push(entry);
                }
                this.decoded.push(JSON.stringify({ name: connection.name, outbound: connection.outbound }));
            }
        }

        // 一次导入而不是逐条写：逐条会把同一个 groups.json 重写 N 次，而且重复点按就重复入库。
        if (plain.length > 0) {
            const summary = await ConfigManager.importConnections(plain, 'subscription');
            this.messages.push(`导入完成：新增 ${summary.created}，更新 ${summary.updated}`);
        }
        byGroup.forEach((entries: IImportedConnection[], groupName: string): void => {
            void (async (): Promise<void> => {
                const created = await ConfigManager.createGroup(groupName);
                if (created.id.length === 0) {
                    this.messages.push(`建组失败：${groupName}`);
                    return;
                }
                const summary = await ConfigManager.importConnections(entries, created.id);
                this.messages.push(`分组 ${groupName}：新增 ${summary.created}，更新 ${summary.updated}`);
            })();
        });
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