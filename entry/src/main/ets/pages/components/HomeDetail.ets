import { KernelEventType } from '../../utils/Common';
import {
    GlobalKernelStatus,
    GlobalStat,
    kernelStatusColor,
    kernelStatusLabel,
    prettyPrintBytes
} from '../PageCommon';
import { ConfigManager, ConfigChangeListener } from '../../core/config/ConfigManager';
import { ConfigRoot } from '../../core/config/Config';
import { LaunchFailure, LaunchMode } from '../../core/vpnlaunch/LaunchModel';
import { VpnLauncher } from '../../core/vpnlaunch/VpnLauncher';
import Logger from '../../utils/Logging';

const TAG = 'Hv2ray-HomePage';

@ComponentV2
struct SpeedStatsRow {
    @Require @Param message: ResourceStr;
    @Require @Param value: number;
    @Param suffix: string = '';

    build() {
        Row({ space: 8 }) {
            Text(this.message)
                .fontSize(16)
                .fontWeight(FontWeight.Bold)
                .layoutWeight(1)

            Text(prettyPrintBytes(this.value) + this.suffix)
                .fontSize(16)
                .fontWeight(FontWeight.Bold)
                .textAlign(TextAlign.End)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .justifyContent(FlexAlign.SpaceBetween)
        .width('100%')
    }
}

@ObservedV2
class ConnectionInfo {
    @Trace connectionName: string;
    @Trace remoteHost: string = 'Unknown';
    @Trace remotePort: number = 0;
    @Trace protocol: string = 'unknown';
    @Trace transport: string = 'unknown';

    constructor(connId: string, root: ConfigRoot) {
        this.connectionName = ConfigManager.getConnection(connId)?.name ?? "<invalid>";
        if (root.outbounds && root.outbounds.length > 0) {
            const outbound = root.outbounds[0];
            const settings = outbound.settings;
            if (settings) {
                this.remoteHost = settings['address'] as string;
                this.remotePort = settings['port'] as number;
            }
            this.protocol = outbound.protocol;
            this.transport = outbound.streamSettings?.transport ?? '<unknown>';
        }
    }

    static async getConnectionInfo(connId: string): Promise<ConnectionInfo | undefined> {
        // 先认索引再看文件：还原备份不会删掉 connections/ 下的旧文件（core/backup/README.md 4.2），
        // 只读文件就会把一份不再被任何分组引用的配置当成当前连接的信息。
        if (ConfigManager.getConnection(connId) === undefined) {
            Logger.Warn(TAG, `connection ${connId} is not in the configuration index`);
            return undefined;
        }
        // 连接文件可能在别处被删掉或写坏，这里不能假定它一定读得出来：
        // 直接把 undefined 传进构造函数会在 root.outbounds 上抛异常，
        // 结果是详情区静默地没有连接信息，启动时又把空配置交给内核。
        const root = await ConfigManager.loadConnectionFromFile(connId);
        if (!root) {
            Logger.Error(TAG, `connection ${connId} has no readable configuration file`);
            return undefined;
        }
        return new ConnectionInfo(connId, root);
    }
}

@ComponentV2
export struct HomeConnectionDetail {
    @Require @Param connectionIdValue: string;
    /**
     * Full VPN 开关不能由详情实例持有：切换连接时 NavDestination 会被重建，
     * 实例内状态会复位并静默改变下次启动时生成的路由模式。状态由宿主持有。
     */
    @Param isFullVpnValue: boolean = false;
    @Param isSplitMode: boolean = false;
    @Event onFullVpnChange: (isFullVpn: boolean) => void = (_isFullVpn: boolean): void => {
    };
    @Local connectionInfo: ConnectionInfo | undefined = undefined;
    /**
     * 还原备份换掉的是内存里的连接实例，id 不变，所以 @Monitor('connectionIdValue') 不会触发。
     * 只让左列表跟着配置变更走的话，右侧会停在上一次读到的 host/协议上，这里同样订阅。
     */
    private configListener: ConfigChangeListener = (): void => {
        // 不能把这次通知卡在异步重载上；失败只在日志里留痕，界面退回"未选择连接"。
        this.reloadConnectionInfo().catch((): void => {
            Logger.Error(TAG, `failed to reload the detail of ${this.connectionIdValue}`);
        });
    };

    @Monitor('connectionIdValue')
    async onConnectionIdChanged() {
        await this.reloadConnectionInfo();
    }

    async aboutToAppear(): Promise<void> {
        ConfigManager.onChanged(this.configListener);
        await this.reloadConnectionInfo();
    }

    aboutToDisappear(): void {
        ConfigManager.offChanged(this.configListener);
    }

    private async reloadConnectionInfo(): Promise<void> {
        if (this.connectionIdValue.length === 0) {
            this.connectionInfo = undefined;
            return;
        }
        this.connectionInfo = await ConnectionInfo.getConnectionInfo(this.connectionIdValue);
    }

    private get kernelStatus(): KernelEventType {
        return GlobalKernelStatus.status;
    }

    /** 这次点击要的生成模式。开关本身归宿主（见 isFullVpnValue 上的注释）。 */
    private get launchMode(): LaunchMode {
        return this.isFullVpnValue ? LaunchMode.FullVpn : LaunchMode.WgOnly;
    }

    private async startKernel(): Promise<void> {
        const outcome = await VpnLauncher.start(this.connectionIdValue, this.launchMode,
            this.kernelStatus === KernelEventType.Started);
        if (outcome.failure === undefined) {
            return;
        }
        // 装配失败与"起扩展的请求没发出去"都不会触发任何内核事件，必须在这里说明；
        // 缺的是哪一种要分开讲，光说"启动失败"用户不知道该选连接还是该修配置。
        // **内核自己崩了不在这条路上**：那一条走 KernelEventType.Crashed 的监听（pages/Home.ets），
        // 每个 Crashed 事件对应一个弹窗，这里不要抢着再弹一个。
        await this.showNotice(this.startFailureMessage(outcome.failure));
    }

    /**
     * LaunchFailure → 文案。**逐成员判定，不写"X ? A : B"的三元**：三元把"其余"折成一种，
     * 于是新加的成员会静默落到那条兜底文案上——ExtensionStartFailed 掉进
     * `err_no_connection_selected` 就是这个坏法（用户明明已经选中了这条，弹"请先选择一个连接"
     * 只会让人去找那个下拉框）。枚举没有穷尽性检查，加成员时编译器不会报错，
     * 所以这里写成 switch 并且**每个成员都显式出现**：漏一个会掉进 default，
     * 而 default 给的是"说不出来"那一条（err_kernel_start_failed），不是猜一个具体原因。
     */
    private startFailureMessage(failure: LaunchFailure): ResourceStr {
        switch (failure) {
            case LaunchFailure.NoConnectionSelected:
                return $r('app.string.err_no_connection_selected');
            case LaunchFailure.ConfigUnreadable:
                return $r('app.string.err_config_unreadable');
            case LaunchFailure.ExtensionStartFailed:
                return $r('app.string.err_kernel_start_failed');
            default:
                return $r('app.string.err_kernel_start_failed');
        }
    }

    private async showNotice(message: ResourceStr): Promise<void> {
        await this.getUIContext()
            .getPromptAction()
            .showDialog({ message: message })
            .catch(() => {
                Logger.Error(TAG, `show dialog failed!`);
            });
    }

    @Builder
    speedStats() {
        Column({ space: 10 }) {
            SpeedStatsRow({ message: $r('app.string.stat_proxy_up'), value: GlobalStat.proxyUpRate, suffix: '/s' })
            SpeedStatsRow({ message: $r('app.string.stat_proxy_down'), value: GlobalStat.proxyDownRate, suffix: '/s' })

            SpeedStatsRow({ message: $r('app.string.stat_direct_up'), value: GlobalStat.directUpRate, suffix: '/s' })
            SpeedStatsRow({ message: $r('app.string.stat_direct_down'), value: GlobalStat.directDownRate, suffix: '/s' })

            SpeedStatsRow({ message: $r('app.string.stat_total_up'), value: GlobalStat.proxyUpTotal })
            SpeedStatsRow({ message: $r('app.string.stat_total_down'), value: GlobalStat.proxyDownTotal })
        }
        .width('100%')
    }

    @Builder
    statusComponent() {
        Row({ space: 16 }) {
            Circle()
                .width(48)
                .height(48)
                .foregroundColor(kernelStatusColor(this.kernelStatus))
            Text(kernelStatusLabel(this.kernelStatus))
                .fontSize(28)
                .fontWeight(FontWeight.Bold)
        }
        .width('100%')
        .justifyContent(FlexAlign.Center)
    }

    @Builder
    controlButtons() {
        // API 20 起 GridRow 不设 columns 时默认列数为 {xs:2,sm:4,md:8,lg:12}，
        // 这里显式固定 12 列，span 才按下面的比例生效。
        // 断点以本容器宽度为参照：详情区在双栏下可能只有 360vp，
        // 若沿用默认的窗口参照会把按钮压到不可读的尺寸。
        GridRow({
            gutter: { x: 12, y: 12 },
            columns: 12,
            breakpoints: { reference: BreakpointsReference.ComponentSize }
        }) {
            GridCol({ span: { xs: 12, sm: 6, md: 4, lg: 4 } }) {
                Button(this.isFullVpnValue ? $r('app.string.btn_full_vpn') : $r('app.string.btn_wg_only'))
                    .fontSize(18)
                    .fontWeight(FontWeight.Bold)
                    .backgroundColor(this.isFullVpnValue ? $r('sys.color.brand') : $r('sys.color.comp_background_secondary'))
                    .fontColor(this.isFullVpnValue ? $r('sys.color.font_on_primary') : $r('sys.color.font_primary'))
                    .padding(16)
                    .width('100%')
                    .onClick(async () => {
                        this.onFullVpnChange(!this.isFullVpnValue);
                    })
            }

            GridCol({ span: { xs: 12, sm: 6, md: 4, lg: 4 } }) {
                Button(this.kernelStatus === KernelEventType.Started ? $r('app.string.btn_restart') : $r('app.string.btn_start'))
                    .fontSize(18)
                    .fontWeight(FontWeight.Bold)
                    .backgroundColor($r('sys.color.brand'))
                    .fontColor($r('sys.color.font_on_primary'))
                    .padding(16)
                    .width('100%')
                    .onClick(async () => {
                        Logger.Info(TAG, `onStart`);
                        // 装配、空配置的拦截、先停再起都在 VpnLauncher 里；这里只负责
                        // 把"没起来"说清楚。
                        await this.startKernel();
                    })
            }

            if (this.kernelStatus === KernelEventType.Started) {
                GridCol({ span: { xs: 12, sm: 6, md: 4, lg: 4 } }) {
                    Button($r('app.string.btn_stop'))
                        .fontSize(18)
                        .fontWeight(FontWeight.Bold)
                        .backgroundColor($r('sys.color.alert'))
                        .fontColor($r('sys.color.font_on_primary'))
                        .padding(16)
                        .width('100%')
                        .onClick(async () => {
                            await VpnLauncher.stop();
                        })
                }
            }
        }
        .width('100%')
    }

    @Builder
    selectedConnectionInfo() {
        Column({ space: 8 }) {
            if (this.connectionInfo) {
                Text(this.connectionInfo.remoteHost + ':' + this.connectionInfo.remotePort)
                    .fontWeight(FontWeight.Bold)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    // 主机名里的点也是断行点，按词断会只留下前半段；和左列表一样按字符截。
                    .wordBreak(WordBreak.BREAK_ALL)
                Text(this.connectionInfo.protocol + '/' + this.connectionInfo.transport)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .wordBreak(WordBreak.BREAK_ALL)
            } else {
                Text($r('app.string.none_selected'))
            }
        }
        .width('100%')
    }

    build() {
        NavDestination() {
            Scroll() {
                Column({ space: 24 }) {
                    this.selectedConnectionInfo();
                    this.statusComponent();
                    this.speedStats();
                    this.controlButtons();
                }
                .width('100%')
                .constraintSize({ maxWidth: 800 })
                .padding(16)
            }
            .width('100%')
            .height('100%')
            .align(Alignment.Top)
        }
        .title(this.connectionInfo ? this.connectionInfo.connectionName : $r('app.string.tab_home'))
        .onBackPressed((): boolean => {
            // 双栏下导航栏本来就在旁边，弹出详情只会让内容区留白，直接消费返回事件。
            return this.isSplitMode;
        })
    }
}
