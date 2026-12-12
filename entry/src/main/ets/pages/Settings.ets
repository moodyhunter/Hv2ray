import Logger from '../utils/Logging';
import { Utils } from '../utils/Common';
import { ConfigManager } from '../core/config/ConfigManager';
import { WireGuardSettings } from '../core/config/WgSettings';
import { parseCidr } from '../core/config/WgParams';
import { TUN_INTERFACE_MTU } from '../core/config/Generation';
import { StartupSettings } from '../core/config/StartupSettings';
import { AutoConnectPolicy, StartupModePreference } from '../core/vpnlaunch/LaunchModel';
import { FilterListDemo } from './FilterListDemo';
import { DEBUG } from 'BuildProfile';
import { picker } from '@kit.CoreFileKit';
import common from '@ohos.app.ability.common';
import {
    BACKUP_FILE_SUFFIX,
    BackupIssueCode,
    suggestBackupFileName
} from '../core/backup/BackupModel';
import { exportBackupToUri, IBackupRunResult, importBackupFromUri } from '../core/backup/BackupStore';
import { GeoStore, IGeoAssetRunResult, IGeoAssetState, IGeoPresetMeta } from '../core/geo/GeoStore';
import { formatEpochMs, prettyPrintBytes, textOfResource } from './PageCommon';

const TAG = "Hv2ray-Settings"

interface WgFormFailure {
    reason: string;
    message: ResourceStr;
}

/**
 * 连接下拉里的一项。id 与显示名必须成对带着走：Select 的回调只给 index，而存进
 * startup.fixedConnectionId 的是 id、显示给人看的是 name——只留 name 的话，
 * 改一次名就对不上存的那一份了。
 */
interface NamedConnection {
    id: string;
    name: string;
}

/**
 * 下面四个 @Extend 是五个分区共用的样式：分区外壳、分区标题、note 说明与卡片外壳。
 * @Extend 只能全局定义、不能带参数（样式约定），所以尺寸与颜色全部收在这里，
 * build() 里只留结构；原先每个分区各写一份的字号（18/24 加粗标题）与裸 Divider
 * 分区在这一处统一，改一处全页生效。不用组件内 @Styles 的原因：它的链式类型是
 * CommonAttribute，实测放不下 alignItems / fontSize（编译错 10505001）。
 */

/** 分区外壳：标题与卡片成组，间距 8，分区之间由外层 Column 的 space 拉开。 */
@Extend(Column)
function settingsSection() {
    .alignItems(HorizontalAlign.Start)
    .width('100%')
}

/**
 * 分区标题：14vp 中等字重 + 次级文字色，HarmonyOS 设置页的 subheader 风格。
 * 颜色用 HDS 语义色 token，深浅色自动跟随系统（同 HomeListRow 副标题那一路的做法），
 * 不写死颜色值、不往 color.json 里加值。
 */
@Extend(Text)
function settingsSectionTitle() {
    .fontSize(14)
    .fontWeight(FontWeight.Medium)
    .fontColor($r('sys.color.ohos_id_color_text_secondary'))
}

/** note 说明：小号 + 三级文字色。与标题同一套 HDS 语义色族（原来是 font_tertiary）。 */
@Extend(Text)
function settingsNote() {
    .fontSize(13)
    .fontColor($r('sys.color.ohos_id_color_text_tertiary'))
}

/**
 * 分组卡片外壳：HDS 列表卡语义色（与 HomeListRow 的 cardBackgroundColor 同源）+ 圆角 + 内边距。
 * 取代原先的裸 Divider 分区：分区之间的层级改由卡片底色承载，不再画分隔线。
 */
@Extend(Column)
function settingsCard() {
    .alignItems(HorizontalAlign.Start)
    .width('100%')
    .backgroundColor($r('sys.color.comp_background_list_card'))
    .borderRadius(16)
    .padding(16)
}

@ComponentV2
export struct Settings {
    @Local private wgPrivateKey: string = '';
    @Local private wgPeerPublicKey: string = '';
    @Local private wgPeerEndpoint: string = '';
    @Local private wgLocalIp: string = '';
    @Local private wgMtu: string = '';
    @Local private wgKeepalive: string = '';
    @Local private wgRoutes: string = '';
    /** 备份/还原要走文件选择器，期间禁用按钮，避免并发跑两次。 */
    @Local private isBackupBusy: boolean = false;
    /**
     * geo 那一栏的 busy。**刻意不复用 isBackupBusy**：两件事并发没有意义，但共用一个标志会让语义混掉
     * ——替换数据跑到一半时把导出/还原也灰掉，用户看到的是"整页都在忙"，而实际忙的是另一件事。
     */
    @Local private isGeoBusy: boolean = false;
    /** 本机两份 .dat 的现状，进页面读一次、替换之后重读一次。 */
    @Local private geoStates: IGeoAssetState[] = [];
    /**
     * "启动行为"那三个下拉的 busy（F7）。**刻意不复用 isBackupBusy / isGeoBusy**：与那两个
     * 分开是同一个理由——共用一个标志会让"整页都在忙"盖掉"其实忙的是另一件事"。
     *
     * 要挡的是**连着选两次**：settings.json 是一整份 TRUNC 重写（.tmp → fsync → rename），
     * 两次重叠的写入谁最后 rename 是不确定的，于是最后落盘的未必是最后一次 setStartup——
     * 表现为"我先选 A 再选 B，重启之后变回了 A"，而这一页显示的是 B。
     * 三个 Select 在忙时 .enabled(false)，与 isBackupBusy 那两个按钮同一条做法。
     */
    @Local private isStartupBusy: boolean = false;
    /**
     * 包里预置那一份是哪一版、是谁的。默认值就是"读不出来"的样子，刷新失败时那一整栏都不显示。
     * 走 GeoStore.emptyPresetMeta() 而不是在这儿手拼一份字面量：IGeoPresetEntry 有九个字段、要两份，
     * 手拼的话 sidecar 每加一个字段这里都要跟着改，而漏改的表现是编译错误而不是"默认值不对"。
     */
    @Local private geoPresetMeta: IGeoPresetMeta = GeoStore.emptyPresetMeta();
    /**
     * "启动行为"那一段的三项当前值。它们只是 ConfigManager.startup 的界面镜像：
     * 每次改动都立刻落盘（见 onAutoConnectPicked 一组），所以界面不该成为第二个真相——
     * 落盘失败时按 ConfigManager.startup 退回（见 saveStartup）。
     * lastConnectionId / lastMode 不在这里：那两项由 VpnLauncher 在每次成功启动时推进，
     * 这一页只读不写。
     */
    @Local private autoConnectPolicy: AutoConnectPolicy = AutoConnectPolicy.None;
    @Local private fixedConnectionId: string = '';
    @Local private startupMode: StartupModePreference = StartupModePreference.FollowLast;

    aboutToAppear(): void {
        Logger.Info(TAG, `aboutToAppear`);
        this.loadFromManager();
        // 不 await：这一栏是展示，不该拖住首屏。刷新自身不抛（见 refreshGeoInfo）。
        void this.refreshGeoInfo();
    }

    private loadFromManager(): void {
        const wg: WireGuardSettings = ConfigManager.wireGuard;
        this.wgPrivateKey = wg.privateKey;
        this.wgPeerPublicKey = wg.peerPublicKey;
        this.wgPeerEndpoint = wg.peerEndpoint;
        this.wgLocalIp = wg.localIp;
        this.wgMtu = `${wg.mtu}`;
        this.wgKeepalive = `${wg.keepaliveInterval}`;
        this.wgRoutes = wg.routes.join('\n');
        this.loadStartupFromManager();
    }

    /**
     * 把"启动行为"那三项从 ConfigManager.startup 回填到界面镜像上。
     * 三处调用都是同一个意思——"磁盘/内存现在是什么，界面就显示什么"：进页面（aboutToAppear）、
     * 按"重载"、还原备份之后（doRestore 走的 loadFromManager）。
     */
    private loadStartupFromManager(): void {
        const startup: StartupSettings = ConfigManager.startup;
        this.autoConnectPolicy = startup.autoConnect;
        this.fixedConnectionId = startup.fixedConnectionId;
        this.startupMode = startup.mode;
    }

    /**
     * 以**当前内存里那一份**为底造一份新的 StartupSettings，调用方只改自己要改的那一个字段。
     * 不 new 一份空的再填三项：lastConnectionId / lastMode 是 VpnLauncher 每次成功启动时推进的
     * （见 core/vpnlaunch/VpnLauncher.ets 的 launchAndRemember），界面手上那份可能已经旧了，
     * 少带一个字段就等于把"上次连的是谁"抹掉，而这只能在下一次自动连错人时才发现。
     */
    private startupCopy(): StartupSettings {
        const current: StartupSettings = ConfigManager.startup;
        const next = new StartupSettings();
        next.autoConnect = current.autoConnect;
        next.fixedConnectionId = current.fixedConnectionId;
        next.mode = current.mode;
        next.lastConnectionId = current.lastConnectionId;
        next.lastMode = current.lastMode;
        return next;
    }

    /**
     * 改动即保存，这一页没有"保存"按钮：三个下拉都是"选完就生效"的东西，
     * 而 WG 那一段的 doSave() 不能复用——它自己 new 一份整份重建，语义与这里不同。
     * 返回 false 时把界面镜像退回 ConfigManager.startup 的真实值：Select 的按钮文字在
     * 用户选中那一刻就已经变了，不回退就会显示一个其实没存上的档位。
     *
     * **in-flight 保护在 saveStartup 这一层，不在三个 onSelect 里**：那三个回调是
     * `void this.saveStartup(next)`（不 await），谁先谁后由 ConfigManager 那一次
     * applyChanges 决定，所以只有这里能看见"上一次还没写完"。三个 Select 同时在忙时
     * 被 .enabled(false) 挡掉是第一道，这里是第二道——挡不住的场景是界面还没来得及重画
     * （@Local 的变更要走一次渲染），而那一瞬间足够点出第二次。
     *
     * **丢弃这一条留下的残状态要说清楚**：调用方在调它之前已经把界面镜像推进到新档位了，
     * 所以被丢掉的那一次会让界面显示"用户最后选的"、而磁盘上是"上一次写进去的"。
     * 这里**不**在丢弃时立刻 loadStartupFromManager()：那一刻在飞的那一次还没落盘，
     * 内存里的值既不是被丢弃的那个、也不是最终的那个，退回它只是把不一致换个方向。
     * 残状态自己会好——下一次进这一页 aboutToAppear 会重读 ConfigManager.startup。
     */
    private async saveStartup(next: StartupSettings): Promise<void> {
        if (this.isStartupBusy) {
            Logger.Warn(TAG, 'a startup settings write is still in flight, dropping this one');
            return;
        }
        this.isStartupBusy = true;
        try {
            const saved = await ConfigManager.saveStartupSettings(next);
            if (!saved) {
                Logger.Error(TAG, 'failed to persist the startup settings');
                await this.showFormError($r('app.string.msg_save_failed'));
                this.loadStartupFromManager();
                return;
            }
            Logger.Info(TAG, `startup settings saved, autoConnect=${next.autoConnect}, mode=${next.mode}`);
        } finally {
            this.isStartupBusy = false;
        }
    }

    /**
     * "自动连接"的三个档位。**这份顺序就是下拉的索引**：Select 的回调只给 index，
     * 而 autoConnectPolicyAt() 与它必须同序，改一处要改两处。
     */
    private autoConnectOptions(): SelectOption[] {
        const options: SelectOption[] = [];
        const none: SelectOption = { value: $r('app.string.startup_auto_connect_none') };
        const last: SelectOption = { value: $r('app.string.startup_auto_connect_last') };
        const fixed: SelectOption = { value: $r('app.string.startup_auto_connect_fixed') };
        options.push(none, last, fixed);
        return options;
    }

    /** 与 autoConnectOptions() 同序；越界回 undefined（下拉被系统重排之类的意外情况）。 */
    private autoConnectPolicyAt(index: number): AutoConnectPolicy | undefined {
        if (index === 0) {
            return AutoConnectPolicy.None;
        }
        if (index === 1) {
            return AutoConnectPolicy.Last;
        }
        if (index === 2) {
            return AutoConnectPolicy.Fixed;
        }
        Logger.Error(TAG, `auto connect option index out of range: ${index}`);
        return undefined;
    }

    /** 下拉按钮上显示的当前档位。用 $r 而不是拼字符串：文案的取法不在这一层。 */
    private autoConnectLabel(): ResourceStr {
        if (this.autoConnectPolicy === AutoConnectPolicy.Last) {
            return $r('app.string.startup_auto_connect_last');
        }
        if (this.autoConnectPolicy === AutoConnectPolicy.Fixed) {
            return $r('app.string.startup_auto_connect_fixed');
        }
        return $r('app.string.startup_auto_connect_none');
    }

    /**
     * "要自动连接的配置"的候选，顺序唯一定义在这里（下拉选项与按下标反查 id 都走它）。
     *
     * ConfigManager 公开的是 allGroups，那份连接索引（allConnections）没有对外的访问器，
     * 所以从分组里收集成员 id 再取实例。代价说清楚：索引里**没有任何分组引用**的孤儿条目
     * 不会出现在下拉里——而那正是首页列表上也看不到的那些条目，两边一致反而是想要的。
     */
    private namedConnections(): NamedConnection[] {
        const entries: NamedConnection[] = [];
        const seen: Set<string> = new Set<string>();
        for (const group of Array.from(ConfigManager.allGroups.values())) {
            for (const connId of group.connections) {
                // 一条连接可以被几个分组同时引用，下拉里只该出现一次。
                if (seen.has(connId)) {
                    continue;
                }
                const connection = ConfigManager.getConnection(connId);
                if (connection === undefined) {
                    continue;
                }
                seen.add(connId);
                const entry: NamedConnection = { id: connection.id, name: connection.name };
                entries.push(entry);
            }
        }
        return entries;
    }

    private fixedConnectionOptions(): SelectOption[] {
        const options: SelectOption[] = [];
        for (const entry of this.namedConnections()) {
            const option: SelectOption = { value: entry.name };
            options.push(option);
        }
        return options;
    }

    /**
     * 下拉按钮上显示的当前值。存的那一条不在索引里就说"已不存在"：留着上一条的名字
     * 会让用户以为还连着它，而实际上下拉里根本没有这一项可选。
     * 还没选过（空串）用现成的 none_selected，不另造一个"未设置"文案。
     */
    private fixedConnectionLabel(): ResourceStr {
        if (this.fixedConnectionId.length === 0) {
            return $r('app.string.none_selected');
        }
        const connection = ConfigManager.getConnection(this.fixedConnectionId);
        if (connection === undefined) {
            return $r('app.string.startup_fixed_connection_missing');
        }
        return connection.name;
    }

    /** 三个启动模式的档位。顺序与 startupModeAt() 同序（同 autoConnectOptions 那条）。 */
    private startupModeOptions(): SelectOption[] {
        const options: SelectOption[] = [];
        const follow: SelectOption = { value: $r('app.string.startup_mode_follow_last') };
        const wgOnly: SelectOption = { value: $r('app.string.startup_mode_wg_only') };
        const full: SelectOption = { value: $r('app.string.startup_mode_full') };
        options.push(follow, wgOnly, full);
        return options;
    }

    /** 与 startupModeOptions() 同序。 */
    private startupModeAt(index: number): StartupModePreference | undefined {
        if (index === 0) {
            return StartupModePreference.FollowLast;
        }
        if (index === 1) {
            return StartupModePreference.WgOnly;
        }
        if (index === 2) {
            return StartupModePreference.Full;
        }
        Logger.Error(TAG, `startup mode option index out of range: ${index}`);
        return undefined;
    }

    private startupModeLabel(): ResourceStr {
        if (this.startupMode === StartupModePreference.WgOnly) {
            return $r('app.string.startup_mode_wg_only');
        }
        if (this.startupMode === StartupModePreference.Full) {
            return $r('app.string.startup_mode_full');
        }
        return $r('app.string.startup_mode_follow_last');
    }

    private onAutoConnectPicked(index: number): void {
        const policy = this.autoConnectPolicyAt(index);
        if (policy === undefined) {
            return;
        }
        // 先推进界面镜像再落盘：与 Select 自己"选中即改显示"的行为一致，
        // 落盘失败时由 saveStartup 统一退回。
        this.autoConnectPolicy = policy;
        const next = this.startupCopy();
        next.autoConnect = policy;
        void this.saveStartup(next);
    }

    private onFixedConnectionPicked(index: number): void {
        const entries = this.namedConnections();
        if (index < 0 || index >= entries.length) {
            Logger.Error(TAG, `connection option index out of range: ${index}`);
            return;
        }
        this.fixedConnectionId = entries[index].id;
        const next = this.startupCopy();
        next.fixedConnectionId = entries[index].id;
        void this.saveStartup(next);
    }

    private onStartupModePicked(index: number): void {
        const mode = this.startupModeAt(index);
        if (mode === undefined) {
            return;
        }
        this.startupMode = mode;
        const next = this.startupCopy();
        next.mode = mode;
        void this.saveStartup(next);
    }

    private textOf(name: Resource): string {
        return textOfResource(TAG, this.getUIContext(), name);
    }

    /**
     * 重读 geo 那一栏（进页面一次、替换之后一次）。异步且**不抛**：这一栏只是展示，
     * 读不到就让行停在"未知"，不该把整个设置页带崩。
     */
    private async refreshGeoInfo(): Promise<void> {
        // 复用 pickerContext()：要的就是宿主上下文里的 resourceManager 与沙箱路径，
        // 与文件选择器要的是同一个东西，不值得再写一份取法。
        const context = this.pickerContext();
        if (context === undefined) {
            Logger.Error(TAG, 'no host context, cannot read the geo asset states');
            return;
        }
        try {
            const states = await GeoStore.readGeoAssetStates(context);
            const meta = await GeoStore.readPresetMeta(context);
            // @Local 只在**整体重新赋值**时才驱动刷新，原地改字段不会让已经建好的行重画，
            // 所以两份结果都取完再一次换掉（同 AGENTS.md §8 关于派生视图那一条）。
            this.geoStates = states;
            this.geoPresetMeta = meta;
        } catch (error) {
            Logger.Error(TAG, `failed to read the geo asset states: ${JSON.stringify(error)}`);
        }
    }

    /**
     * "内置数据：2026-12-12 · geosite 20261210040053 · geoip 202612050636"。
     * sidecar 整份读不出（available=false）或某个字段缺失都只让那一项变"未知"——
     * 它是手工换数据时写的说明书，少一项不该让整栏塌掉。
     */
    private geoPresetLine(): string {
        const label = this.textOf($r('app.string.geo_preset_label'));
        const unknown = this.textOf($r('app.string.geo_unknown'));
        if (!this.geoPresetMeta.available) {
            return `${label}${unknown}`;
        }
        const date = this.geoPresetMeta.generatedAt.length > 0 ? this.geoPresetMeta.generatedAt : unknown;
        const geosite = this.geoPresetMeta.geosite.tag.length > 0 ? this.geoPresetMeta.geosite.tag : unknown;
        const geoip = this.geoPresetMeta.geoip.tag.length > 0 ? this.geoPresetMeta.geoip.tag : unknown;
        return `${label}${date} · geosite ${geosite} · geoip ${geoip}`;
    }

    /**
     * 一段署名：`<主语> <出处>（<许可证>）`。主语、出处、许可证三个值一起交给带参数的文案，
     * **那对括号不在代码里拼**——中文用全角、英文用半角，仓库里两种都已经这么分（"保活间隔（秒）"
     * 对 "Keepalive (s)"）。
     * 出处、许可证、主语任缺一个就整段回空串：不输出空括号，也不输出半截的"（MIT）"——
     * 用户分不清那是"没有许可证"还是"许可证就叫这个"。主语缺失（文案取不到）同理。
     */
    private geoAttributionSegment(subject: string, source: string, license: string): string {
        if (subject.length === 0 || source.length === 0 || license.length === 0) {
            return '';
        }
        return this.formatText($r('app.string.geo_attr_segment'), subject, source, license);
    }

    /**
     * "数据来源：geosite v2fly/domain-list-community（MIT）· geoip v2fly/geoip（CC-BY-SA-4.0）· …"。
     *
     * 仓库名与许可证名**全部来自 sidecar**（GeoAssets.IGeoPresetEntry），代码里一个都不写死：
     * 换数据时署名要跟着 source.json 走，写死的话换了上游还在显示旧值，而且看不出来。
     *
     * 三段各自取舍，因为 sidecar 是手工维护的说明书：
     * - `available === false`（整份读不出）→ **整行不显示**。这里不学上面那行显示"未知"：
     *   连数据是哪一版都不知道的时候，"署名未知"没有信息量。
     * - 某一段缺字段 → 跳过那一段（见 geoAttributionSegment）。
     * - `underlying_data_*` 只有 geoip 有（v2fly 的 geoip 底下那份 IP 数据是另一份许可），
     *   缺了就不出现最后那一段。
     * 三段全空时同样整行不显示：只剩一个"数据来源："是噪音。
     */
    private geoSourceLine(): string {
        const meta = this.geoPresetMeta;
        if (!meta.available) {
            return '';
        }
        const segments: string[] = [];
        const geosite = this.geoAttributionSegment('geosite', meta.geosite.sourceRepo, meta.geosite.license);
        if (geosite.length > 0) {
            segments.push(geosite);
        }
        const geoip = this.geoAttributionSegment('geoip', meta.geoip.sourceRepo, meta.geoip.license);
        if (geoip.length > 0) {
            segments.push(geoip);
        }
        const underlying = this.geoAttributionSegment(
            this.textOf($r('app.string.geo_underlying_label')),
            meta.geoip.underlyingDataSource,
            meta.geoip.underlyingDataLicense);
        if (underlying.length > 0) {
            segments.push(underlying);
        }
        if (segments.length === 0) {
            return '';
        }
        return `${this.textOf($r('app.string.geo_source_label'))}${segments.join(' · ')}`;
    }

    /**
     * 一份本地文件的现状。`targetExists=false` 时**不显示时间与体积**：直接拼会得到
     * "geosite.dat 本地：，0 B"（formatEpochMs(0) 回空串），而单位喂错（秒当毫秒）又会显示 1970 年——
     * 两种错法都看不出来是错的，所以"未预置"单独说清楚。
     */
    private geoAssetLine(state: IGeoAssetState): string {
        if (!state.targetExists) {
            return `${state.name} ${this.textOf($r('app.string.geo_not_preset'))}`;
        }
        const label = this.textOf($r('app.string.geo_local_label'));
        return `${state.name} ${label}${formatEpochMs(state.targetMtimeMs)} · ${prettyPrintBytes(state.targetSize)}`;
    }

    /**
     * 包里那两份 .dat 是不是都在。**门禁挂在这一条上，不挂在 sidecar 上**：
     * `geo/source.json` 只是说明书，它在不在不代表 .dat 在不在，反过来也一样。
     * 挂在说明书上的话，"说明书好的、数据缺的"会让按钮可点而按下去什么都没写（照样报成功），
     * "说明书坏的、数据好的"又会把唯一的更新出口锁死。
     *
     * 这一条的判据是"包里有没有"（列一次目录），比写入要的"读出来是完整的且非空"松：
     * 两者不一致（文件在包里但读坏了）时门禁放行、写入失败，由 runGeoReplace 那个弹窗把
     * failures 报出来。刻意不统一成一个判据，理由写在 GeoStore.IGeoAssetState.presetAvailable 上。
     */
    private geoPresetReady(): boolean {
        return this.geoStates.length > 0 &&
            this.geoStates.every((state: IGeoAssetState): boolean => state.presetAvailable);
    }

    /**
     * 目标全部就位才说"替换"，任意一份缺失就说"安装"：这两个动词决定用户对结果的预期。
     * 列表为空（第一次刷新之前）按"安装"——这时还不知道目标在不在，说"替换"是在猜。
     */
    private geoButtonLabel(): Resource {
        if (this.geoStates.length > 0 &&
            this.geoStates.every((state: IGeoAssetState): boolean => state.targetExists)) {
            return $r('app.string.btn_geo_replace');
        }
        return $r('app.string.btn_geo_install');
    }

    /** 替换会覆盖本机那两份数据，确认之后再动手。 */
    private confirmGeoReplace(): void {
        this.getUIContext()
            .showAlertDialog({
                title: $r('app.string.geo_replace_confirm_title'),
                message: $r('app.string.geo_replace_confirm_message'),
                primaryButton: {
                    value: $r('app.string.btn_cancel'),
                    action: (): void => {
                    }
                },
                secondaryButton: {
                    value: $r('app.string.btn_replace'),
                    action: (): void => {
                        this.runGeoReplace();
                    }
                }
            });
    }

    private async runGeoReplace(): Promise<void> {
        if (this.isGeoBusy) {
            return;
        }
        this.isGeoBusy = true;

        try {
            const context = this.pickerContext();
            if (context === undefined) {
                Logger.Error(TAG, 'no host context, cannot replace the geo assets');
                await this.showFormError($r('app.string.msg_geo_replace_failed'));
                return;
            }

            const result = await GeoStore.replaceGeoAssets(context);
            for (const failure of result.failures) {
                Logger.Error(TAG, `geo replace failed: ${failure}`);
            }
            // 部分成功也要重读：这一栏说的是磁盘现状，停在点按之前的值就是假信息。
            await this.refreshGeoInfo();

            if (!result.ok) {
                // 与冷启动那条"只落日志"的路径不同：这一栏是用户点出来的，失败必须有反馈。
                await this.showFormError(this.geoFailureMessage(result));
                return;
            }
            Logger.Info(TAG, `geo assets replaced, ${result.copiedCount} file(s)`);
            this.showToast($r('app.string.msg_geo_replace_done'));
        } catch (error) {
            Logger.Error(TAG, `geo replace failed: ${JSON.stringify(error)}`);
            await this.showFormError($r('app.string.msg_geo_replace_failed'));
        } finally {
            this.isGeoBusy = false;
        }
    }

    /** 失败弹窗带上逐条原因：只说一句"失败"，用户无从判断是包坏了还是沙箱写不进去。 */
    private geoFailureMessage(result: IGeoAssetRunResult): ResourceStr {
        if (result.failures.length === 0) {
            return $r('app.string.msg_geo_replace_failed');
        }
        return `${this.textOf($r('app.string.msg_geo_replace_failed'))}\n${result.failures.join('\n')}`;
    }

    private parseRoutes(input: string): string[] {
        const result: string[] = [];
        for (const line of input.split('\n')) {
            for (const part of line.split(',')) {
                const route = part.trim();
                if (route.length > 0) {
                    result.push(route);
                }
            }
        }
        return result;
    }

    private parsePositiveInt(input: string): number {
        const text = input.trim();
        if (!Utils.isUnsignedDecimal(text)) {
            return -1;
        }
        const value = parseInt(text);
        if (value <= 0) {
            return -1;
        }
        return value;
    }

    /**
     * 取一条带参数的文案。占位符的个数按文案走，所以收可变参数：下面两条校验文案各用一个，
     * 署名那一段（geo_attr_segment）要三个。取不到就回空串——文案取不到不该让调用方崩，
     * 也不该顶着一句与内容无关的话。
     */
    private formatText(name: Resource, ...args: Array<string | number>): string {
        try {
            return this.getUIContext()
                .getHostContext()!
                .resourceManager
                .getStringSync(name.id, ...args);
        } catch (error) {
            Logger.Error(TAG, `failed to format resource ${name.id}: ${JSON.stringify(error)}`);
            return '';
        }
    }

    /**
     * Returns the reason why the form cannot be saved, or undefined when
     * every field looks usable.
     */
    private getValidationFailure(): WgFormFailure | undefined {
        if (this.wgPrivateKey.trim().length === 0) {
            return { reason: 'private_key_empty', message: $r('app.string.err_wg_private_key') };
        }
        if (this.wgPeerPublicKey.trim().length === 0) {
            return { reason: 'peer_public_key_empty', message: $r('app.string.err_wg_peer_public_key') };
        }
        if (this.wgPeerEndpoint.trim().length === 0) {
            return { reason: 'peer_endpoint_empty', message: $r('app.string.err_wg_peer_endpoint') };
        }
        if (this.wgLocalIp.trim().length === 0) {
            return { reason: 'local_ip_empty', message: $r('app.string.err_wg_local_ip') };
        }
        const mtu = this.parsePositiveInt(this.wgMtu);
        if (mtu < 0) {
            return { reason: 'mtu_not_positive', message: $r('app.string.err_wg_mtu_positive') };
        }
        if (mtu > TUN_INTERFACE_MTU) {
            return {
                reason: 'mtu_too_large',
                message: this.formatText($r('app.string.err_wg_mtu_max'), TUN_INTERFACE_MTU)
            };
        }
        if (this.parsePositiveInt(this.wgKeepalive) < 0) {
            return { reason: 'keepalive_not_positive', message: $r('app.string.err_wg_keepalive') };
        }
        const routes = this.parseRoutes(this.wgRoutes);
        if (routes.length === 0) {
            return { reason: 'no_routes', message: $r('app.string.err_wg_routes_required') };
        }
        for (const route of routes) {
            if (parseCidr(route) === undefined) {
                return {
                    reason: 'invalid_cidr',
                    message: this.formatText($r('app.string.err_wg_cidr_invalid'), route)
                };
            }
        }
        return undefined;
    }

    private async showFormError(message: ResourceStr): Promise<void> {
        await this.getUIContext()
            .getPromptAction()
            .showDialog({ message: message })
            .catch(() => {
                Logger.Error(TAG, `show dialog failed!`);
            });
    }

    private notifySaved(): void {
        try {
            this.getUIContext()
                .getPromptAction()
                .showToast({ message: $r('app.string.msg_wg_saved') });
        } catch (error) {
            Logger.Error(TAG, `failed to show saved toast: ${JSON.stringify(error)}`);
        }
    }

    private async doSave(): Promise<void> {
        const failure = this.getValidationFailure();
        if (failure !== undefined) {
            Logger.Error(TAG, `refusing to save: ${failure.reason}`);
            await this.showFormError(failure.message);
            return;
        }

        const wg = new WireGuardSettings();
        wg.privateKey = this.wgPrivateKey.trim();
        wg.peerPublicKey = this.wgPeerPublicKey.trim();
        wg.peerEndpoint = this.wgPeerEndpoint.trim();
        wg.localIp = this.wgLocalIp.trim();
        wg.mtu = this.parsePositiveInt(this.wgMtu);
        wg.keepaliveInterval = this.parsePositiveInt(this.wgKeepalive);
        wg.routes = this.parseRoutes(this.wgRoutes);

        const saved = await ConfigManager.saveWireGuardSettings(wg);
        if (!saved) {
            await this.showFormError($r('app.string.msg_wg_save_failed'));
            return;
        }
        Logger.Info(TAG, `wireguard settings saved, ${wg.routes.length} route(s)`);
        this.loadFromManager();
        this.notifySaved();
    }

    /** 失败时按问题码取本地文案，detail 只进日志。 */
    private backupFailureText(result: IBackupRunResult): ResourceStr {
        for (const issue of result.issues) {
            if (!issue.fatal) {
                continue;
            }
            switch (issue.code) {
                case BackupIssueCode.NotJson:
                    return $r('app.string.err_backup_not_json');
                case BackupIssueCode.NotABackup:
                    return $r('app.string.err_backup_not_ours');
                case BackupIssueCode.FormatTooNew:
                    return $r('app.string.err_backup_too_new');
                case BackupIssueCode.FormatTooOld:
                    return $r('app.string.err_backup_too_old');
                case BackupIssueCode.NoGroupsFile:
                    return $r('app.string.err_backup_no_groups');
                default:
                    return $r('app.string.msg_backup_failed');
            }
        }
        return $r('app.string.msg_backup_failed');
    }

    private logBackupIssues(result: IBackupRunResult): void {
        for (const issue of result.issues) {
            Logger.Warn(TAG, `backup ${issue.code}: ${issue.detail}`);
        }
    }

    private showToast(message: ResourceStr): void {
        try {
            this.getUIContext()
                .getPromptAction()
                .showToast({ message: message });
        } catch (error) {
            Logger.Error(TAG, `failed to show toast: ${JSON.stringify(error)}`);
        }
    }

    /** 文件选择器需要宿主上下文，拿不到时按失败处理。 */
    private pickerContext(): common.Context | undefined {
        return this.getUIContext()
            .getHostContext();
    }

    private async doBackup(): Promise<void> {
        const context = this.pickerContext();
        if (context === undefined) {
            Logger.Error(TAG, 'no host context, cannot open the document picker');
            await this.showFormError($r('app.string.msg_backup_failed'));
            return;
        }

        try {
            const saveOptions = new picker.DocumentSaveOptions();
            saveOptions.newFileNames = [suggestBackupFileName(Date.now())];
            saveOptions.fileSuffixChoices = [BACKUP_FILE_SUFFIX];
            const uris = await new picker.DocumentViewPicker(context)
                .save(saveOptions);
            if (uris.length === 0) {
                return;
            }

            const result = await exportBackupToUri(uris[0]);
            this.logBackupIssues(result);
            if (!result.ok) {
                Logger.Error(TAG, `backup failed: ${result.reason}`);
                await this.showFormError(this.backupFailureText(result));
                return;
            }
            Logger.Info(TAG, `backup done, ${result.groupCount} group(s), ${result.connectionCount} connection(s)`);
            this.showToast($r('app.string.msg_backup_done'));
        } catch (error) {
            Logger.Error(TAG, `backup failed: ${JSON.stringify(error)}`);
            await this.showFormError($r('app.string.msg_backup_failed'));
        }
    }

    private async doRestore(): Promise<void> {
        const context = this.pickerContext();
        if (context === undefined) {
            Logger.Error(TAG, 'no host context, cannot open the document picker');
            await this.showFormError($r('app.string.msg_backup_failed'));
            return;
        }

        try {
            const selectOptions = new picker.DocumentSelectOptions();
            selectOptions.maxSelectNumber = 1;
            selectOptions.fileSuffixFilters = [BACKUP_FILE_SUFFIX];
            const uris = await new picker.DocumentViewPicker(context)
                .select(selectOptions);
            if (uris.length === 0) {
                return;
            }
            this.confirmRestore(uris[0]);
        } catch (error) {
            Logger.Error(TAG, `restore failed: ${JSON.stringify(error)}`);
            await this.showFormError($r('app.string.msg_backup_failed'));
        }
    }

    /** 还原会覆盖本机配置，确认之后再动手。 */
    private confirmRestore(uri: string): void {
        this.getUIContext()
            .showAlertDialog({
                title: $r('app.string.restore_confirm_title'),
                message: $r('app.string.restore_confirm_message'),
                primaryButton: {
                    value: $r('app.string.btn_cancel'),
                    action: (): void => {
                    }
                },
                secondaryButton: {
                    value: $r('app.string.btn_replace'),
                    action: (): void => {
                        this.runRestore(uri);
                    }
                }
            });
    }

    private async runRestore(uri: string): Promise<void> {
        if (this.isBackupBusy) {
            return;
        }
        this.isBackupBusy = true;

        try {
            const result = await importBackupFromUri(uri);
            this.logBackupIssues(result);
            if (!result.ok) {
                Logger.Error(TAG, `restore failed: ${result.reason}`);
                await this.showFormError(this.backupFailureText(result));
                return;
            }
            Logger.Info(TAG, `restore done, ${result.groupCount} group(s), ${result.connectionCount} connection(s)`);
            this.loadFromManager();
            this.showToast(result.issues.length > 0
                ? $r('app.string.msg_restore_partial')
                : $r('app.string.msg_restore_done'));
        } catch (error) {
            Logger.Error(TAG, `restore failed: ${JSON.stringify(error)}`);
            await this.showFormError($r('app.string.msg_backup_failed'));
        } finally {
            this.isBackupBusy = false;
        }
    }

    build() {
        Scroll() {
            Column({ space: 20 }) {
                Column({ space: 8 }) {
                    Text($r('app.string.startup_section_title'))
                        .settingsSectionTitle()

                    Column({ space: 12 }) {
                        Text($r('app.string.startup_note'))
                            .settingsNote()

                        // 改动即保存：这三个下拉没有"保存"按钮，也没有可校验的输入，所以整段没有
                        // getValidationFailure 那一套——每一项要么是一个枚举档位，要么是一个下标。
                        GridRow({
                            gutter: { x: 8, y: 8 },
                            columns: 12,
                            breakpoints: { reference: BreakpointsReference.ComponentSize }
                        }) {
                            GridCol({ span: { xs: 12, sm: 12, md: 4, lg: 4 } }) {
                                Text($r('app.string.startup_auto_connect'))
                            }
                            GridCol({ span: { xs: 12, sm: 12, md: 8, lg: 8 } }) {
                                Select(this.autoConnectOptions())
                                    .value(this.autoConnectLabel())
                                    .enabled(!this.isStartupBusy)
                                    .width('100%')
                                    .onSelect((index: number, value: string): void => {
                                        this.onAutoConnectPicked(index);
                                    })
                            }

                            GridCol({ span: { xs: 12, sm: 12, md: 4, lg: 4 } }) {
                                Text($r('app.string.startup_fixed_connection'))
                            }
                            GridCol({ span: { xs: 12, sm: 12, md: 8, lg: 8 } }) {
                                // 只有"固定连接"这一档用得上它（照 Qv2ray：那两个下拉只在 Fixed 下可编辑）。
                                // 用 enabled(false) 而不是 visibility 隐藏：藏起来的话用户看不见
                                // "已经选定了一条"这件事，下次打开这一页会以为它还是空的。
                                // 两个条件是**且**：档位不是 Fixed 时本来就不该点，正在写盘时也不该点。
                                Select(this.fixedConnectionOptions())
                                    .value(this.fixedConnectionLabel())
                                    .enabled(this.autoConnectPolicy === AutoConnectPolicy.Fixed && !this.isStartupBusy)
                                    .width('100%')
                                    .onSelect((index: number, value: string): void => {
                                        this.onFixedConnectionPicked(index);
                                    })
                            }

                            GridCol({ span: { xs: 12, sm: 12, md: 4, lg: 4 } }) {
                                Text($r('app.string.startup_mode'))
                            }
                            GridCol({ span: { xs: 12, sm: 12, md: 8, lg: 8 } }) {
                                Select(this.startupModeOptions())
                                    .value(this.startupModeLabel())
                                    .enabled(!this.isStartupBusy)
                                    .width('100%')
                                    .onSelect((index: number, value: string): void => {
                                        this.onStartupModePicked(index);
                                    })
                            }
                        }
                        .alignItems(ItemAlign.Center)
                        .width('100%')
                    }
                    .settingsCard()
                }
                .settingsSection()

                Column({ space: 8 }) {
                    Text('WireGuard')
                        .settingsSectionTitle()

                    Column({ space: 12 }) {
                        Text($r('app.string.wg_note'))
                            .settingsNote()

                        // 以本容器宽度为参照划分断点：窄屏标签在输入框上方，宽屏一行两列。
                        // columns 必须显式写 12，否则 API 20 起默认按 {xs:2,sm:4,md:8,lg:12} 夹取 span。
                        GridRow({
                            gutter: { x: 8, y: 8 },
                            columns: 12,
                            breakpoints: { reference: BreakpointsReference.ComponentSize }
                        }) {
                            GridCol({ span: { xs: 12, sm: 12, md: 4, lg: 4 } }) {
                                Text($r('app.string.wg_private_key'))
                            }
                            GridCol({ span: { xs: 12, sm: 12, md: 8, lg: 8 } }) {
                                TextInput({ placeholder: $r('app.string.wg_private_key_hint'), text: this.wgPrivateKey!! })
                                    .width('100%')
                            }

                            GridCol({ span: { xs: 12, sm: 12, md: 4, lg: 4 } }) {
                                Text($r('app.string.wg_peer_public_key'))
                            }
                            GridCol({ span: { xs: 12, sm: 12, md: 8, lg: 8 } }) {
                                TextInput({ placeholder: $r('app.string.wg_peer_public_key_hint'), text: this.wgPeerPublicKey!! })
                                    .width('100%')
                            }

                            GridCol({ span: { xs: 12, sm: 12, md: 4, lg: 4 } }) {
                                Text($r('app.string.wg_peer_endpoint'))
                            }
                            GridCol({ span: { xs: 12, sm: 12, md: 8, lg: 8 } }) {
                                TextInput({ placeholder: 'host:port', text: this.wgPeerEndpoint!! })
                                    .width('100%')
                            }

                            GridCol({ span: { xs: 12, sm: 12, md: 4, lg: 4 } }) {
                                Text($r('app.string.wg_local_ip'))
                            }
                            GridCol({ span: { xs: 12, sm: 12, md: 8, lg: 8 } }) {
                                TextInput({ placeholder: $r('app.string.wg_local_ip_hint'), text: this.wgLocalIp!! })
                                    .width('100%')
                            }

                            GridCol({ span: { xs: 12, sm: 12, md: 4, lg: 4 } }) {
                                Text('MTU')
                            }
                            GridCol({ span: { xs: 12, sm: 12, md: 8, lg: 8 } }) {
                                TextInput({ placeholder: '1420', text: this.wgMtu!! })
                                    .type(InputType.Number)
                                    .width('100%')
                            }

                            GridCol({ span: { xs: 12, sm: 12, md: 4, lg: 4 } }) {
                                Text($r('app.string.wg_keepalive'))
                            }
                            GridCol({ span: { xs: 12, sm: 12, md: 8, lg: 8 } }) {
                                TextInput({ placeholder: '25', text: this.wgKeepalive!! })
                                    .type(InputType.Number)
                                    .width('100%')
                            }

                            GridCol({ span: { xs: 12, sm: 12, md: 12, lg: 12 } }) {
                                Column({ space: 4 }) {
                                    Text($r('app.string.wg_routes'))
                                    TextArea({ placeholder: $r('app.string.wg_routes_hint'), text: this.wgRoutes!! })
                                        .constraintSize({ minHeight: 100 })
                                        .width('100%')
                                }
                                .width('100%')
                            }

                            GridCol({ span: { xs: 6, sm: 6, md: 4, lg: 4 } }) {
                                // 主副按钮用 buttonStyle 区分（ButtonStyleMode 是 API 11+ 的正式样式枚举）：
                                // 保存是本分区的主动作走 EMPHASIZED，重载降为 NORMAL 次级样式。
                                // 只改样式，.enabled 守卫与 onClick 行为不动。
                                Button($r('app.string.btn_save'))
                                    .buttonStyle(ButtonStyleMode.EMPHASIZED)
                                    .width('100%')
                                    .onClick(async () => {
                                        await this.doSave();
                                    })
                            }
                            GridCol({ span: { xs: 6, sm: 6, md: 4, lg: 4 } }) {
                                Button($r('app.string.btn_reload'))
                                    .buttonStyle(ButtonStyleMode.NORMAL)
                                    .width('100%')
                                    .onClick(() => {
                                        this.loadFromManager();
                                    })
                            }
                        }
                        .alignItems(ItemAlign.Center)
                        .width('100%')
                    }
                    .settingsCard()
                }
                .settingsSection()

                Column({ space: 8 }) {
                    Text($r('app.string.backup_section_title'))
                        .settingsSectionTitle()

                    Column({ space: 12 }) {
                        Text($r('app.string.backup_note'))
                            .settingsNote()

                        // 文件选择器和写文件都是异步的，busy 期间禁用按钮，避免同时跑两份。
                        // 备份/还原都是次级动作，buttonStyle 用 NORMAL；守卫与 busy 时序不动。
                        GridRow({
                            gutter: { x: 8, y: 8 },
                            columns: 12,
                            breakpoints: { reference: BreakpointsReference.ComponentSize }
                        }) {
                            GridCol({ span: { xs: 6, sm: 6, md: 4, lg: 4 } }) {
                                Button($r('app.string.btn_backup'))
                                    .buttonStyle(ButtonStyleMode.NORMAL)
                                    .width('100%')
                                    .enabled(!this.isBackupBusy)
                                    .onClick(async () => {
                                        this.isBackupBusy = true;
                                        await this.doBackup();
                                        this.isBackupBusy = false;
                                    })
                            }
                            GridCol({ span: { xs: 6, sm: 6, md: 4, lg: 4 } }) {
                                Button($r('app.string.btn_restore'))
                                    .buttonStyle(ButtonStyleMode.NORMAL)
                                    .width('100%')
                                    .enabled(!this.isBackupBusy)
                                    .onClick(async () => {
                                        this.isBackupBusy = true;
                                        await this.doRestore();
                                        this.isBackupBusy = false;
                                    })
                            }
                        }
                        .width('100%')
                    }
                    .settingsCard()
                }
                .settingsSection()

                Column({ space: 8 }) {
                    Text($r('app.string.geo_section_title'))
                        .settingsSectionTitle()

                    Column({ space: 12 }) {
                        Text($r('app.string.geo_note'))
                            .settingsNote()

                        // 内置那一份是哪一版 + 它是谁写的 + 本机两份文件各自的落盘时间与体积。
                        // 三者必须并排：本地 mtime 证明的是"这份文件何时落到这台机器上"，不是"数据是哪一版"，
                        // 只给它的话用户无从判断该不该点下面那个按钮；而署名解释的是"这份数据能拿来干什么"。
                        // 文字色换成与分区标题同一套 HDS 语义色（ohos_id_color_text_secondary）。
                        Column({ space: 4 }) {
                            Text(this.geoPresetLine())
                                .fontSize(13)
                                .fontColor($r('sys.color.ohos_id_color_text_secondary'))

                            // sidecar 整份读不出时 geoSourceLine() 回空串，这里就整行不建：
                            // 建一个空 Text 会在 space: 4 的 Column 里多留一条空档，看上去像"有一栏是空的"。
                            // 代价是这一行算两次——它只是几个字符串拼接，不值得为它加一个 @Local。
                            if (this.geoSourceLine().length > 0) {
                                Text(this.geoSourceLine())
                                    .fontSize(13)
                                    .fontColor($r('sys.color.ohos_id_color_text_secondary'))
                            }

                            // 键值里带上会变的三个字段：ForEach 只按 key 判断某一项要不要重建，而文件名在
                            // 替换前后不变——只拿 name 当键的话，替换完那一行不会重画
                            // （同 AGENTS.md §8 那条"只有换新实例才重画"的事实）。
                            ForEach(this.geoStates, (state: IGeoAssetState) => {
                                Text(this.geoAssetLine(state))
                                    .fontSize(13)
                                    .fontColor($r('sys.color.ohos_id_color_text_secondary'))
                            }, (state: IGeoAssetState): string =>
                            `${state.name}:${state.targetExists}:${state.targetSize}:${state.targetMtimeMs}`)
                        }
                        .alignItems(HorizontalAlign.Start)
                        .width('100%')

                        // 拷贝是异步的，busy 期间禁用；包里那两份 .dat 有任意一份不在时也不给按——
                        // 那种情况下按下去一个字节都写不进去（见 geoPresetReady 的注释）。
                        // sidecar 读不出来只让上面两行不显示，**不禁用按钮**。
                        // geo 替换是次级动作，buttonStyle 用 NORMAL；两条守卫不动。
                        GridRow({
                            gutter: { x: 8, y: 8 },
                            columns: 12,
                            breakpoints: { reference: BreakpointsReference.ComponentSize }
                        }) {
                            GridCol({ span: { xs: 6, sm: 6, md: 4, lg: 4 } }) {
                                Button(this.geoButtonLabel())
                                    .buttonStyle(ButtonStyleMode.NORMAL)
                                    .width('100%')
                                    .enabled(!this.isGeoBusy && this.geoPresetReady())
                                    .onClick(() => {
                                        this.confirmGeoReplace();
                                    })
                            }
                        }
                        .width('100%')
                    }
                    .settingsCard()
                }
                .settingsSection()

                // The vendored module_filter_list showcase is demo content, kept out of
                // the configuration list and only reachable from debug builds.
                // demo 不进卡片：它自带列表外观，套卡片只是多一圈底色；标题样式与其余分区统一。
                if (DEBUG) {
                    Column({ space: 8 }) {
                        Text($r('app.string.demo_section_title'))
                            .settingsSectionTitle()

                        FilterListDemo()
                            .width('100%')
                            .height(320)
                    }
                    .settingsSection()
                }
            }
            .alignItems(HorizontalAlign.Start)
            .width('100%')
            .constraintSize({ maxWidth: 900 })
            .padding(16)
        }
        .width('100%')
        .height('100%')
        // 页面底色压一档，卡片层次才成立：浅色下 comp_background_list_card 解析为纯白
        // （255,255,255），而页面默认底色也是白——白上白，卡片边界完全消失（真机浅色实测）。
        // 修复方向是把页面底色压下去、卡片保持白卡（HarmonyOS 分组设置页的标准做法），
        // 而不是换卡片色。落点选 Scroll 而不是内层 Column：宽屏（tablet/2in1）上内容列被
        // maxWidth 收窄到 900，只染 Column 的话两侧留白仍是纯白；且 Scroll 只覆盖设置页
        // 这一个 tab 的内容区，不影响其它 tab。
        // token 取舍：ohos_id_color_page_background 在本机 SDK 的 sysResource 表里**不存在**；
        // ohos_id_color_background（主背景色）浅色下同样是白，压不下去；
        // ohos_id_color_sub_background（次背景色）是比主背景深一档的语义 token——
        // 浅色下浅灰、深色下深灰，两个主题都与白卡/亮卡拉开层次。
        .backgroundColor($r('sys.color.ohos_id_color_sub_background'))
    }
}
