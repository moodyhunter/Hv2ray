import Logger from '../utils/Logging';
import { Utils } from '../utils/Common';
import { ConfigManager } from '../core/config/ConfigManager';
import { WireGuardSettings } from '../core/config/WgSettings';
import { parseCidr } from '../core/config/WgParams';
import { TUN_INTERFACE_MTU } from '../core/config/Generation';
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
     * 包里预置那一份是哪一版、是谁的。默认值就是"读不出来"的样子，刷新失败时那一整栏都不显示。
     * 走 GeoStore.emptyPresetMeta() 而不是在这儿手拼一份字面量：IGeoPresetEntry 有九个字段、要两份，
     * 手拼的话 sidecar 每加一个字段这里都要跟着改，而漏改的表现是编译错误而不是"默认值不对"。
     */
    @Local private geoPresetMeta: IGeoPresetMeta = GeoStore.emptyPresetMeta();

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
            Column({ space: 16 }) {
                Text('WireGuard')
                    .fontSize(24)
                    .fontWeight(FontWeight.Bold)

                Text($r('app.string.wg_note'))
                    .fontSize(13)
                    .fontColor($r('sys.color.font_tertiary'))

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
                        Button($r('app.string.btn_save'))
                            .width('100%')
                            .onClick(async () => {
                                await this.doSave();
                            })
                    }
                    GridCol({ span: { xs: 6, sm: 6, md: 4, lg: 4 } }) {
                        Button($r('app.string.btn_reload'))
                            .width('100%')
                            .onClick(() => {
                                this.loadFromManager();
                            })
                    }
                }
                .alignItems(ItemAlign.Center)
                .width('100%')

                Divider()
                Text($r('app.string.backup_section_title'))
                    .fontSize(18)
                    .fontWeight(FontWeight.Bold)

                Text($r('app.string.backup_note'))
                    .fontSize(13)
                    .fontColor($r('sys.color.font_tertiary'))

                // 文件选择器和写文件都是异步的，busy 期间禁用按钮，避免同时跑两份。
                GridRow({
                    gutter: { x: 8, y: 8 },
                    columns: 12,
                    breakpoints: { reference: BreakpointsReference.ComponentSize }
                }) {
                    GridCol({ span: { xs: 6, sm: 6, md: 4, lg: 4 } }) {
                        Button($r('app.string.btn_backup'))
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

                Divider()
                Text($r('app.string.geo_section_title'))
                    .fontSize(18)
                    .fontWeight(FontWeight.Bold)

                Text($r('app.string.geo_note'))
                    .fontSize(13)
                    .fontColor($r('sys.color.font_tertiary'))

                // 内置那一份是哪一版 + 它是谁写的 + 本机两份文件各自的落盘时间与体积。
                // 三者必须并排：本地 mtime 证明的是"这份文件何时落到这台机器上"，不是"数据是哪一版"，
                // 只给它的话用户无从判断该不该点下面那个按钮；而署名解释的是"这份数据能拿来干什么"。
                Column({ space: 4 }) {
                    Text(this.geoPresetLine())
                        .fontSize(13)
                        .fontColor($r('sys.color.font_secondary'))

                    // sidecar 整份读不出时 geoSourceLine() 回空串，这里就整行不建：
                    // 建一个空 Text 会在 space: 4 的 Column 里多留一条空档，看上去像"有一栏是空的"。
                    // 代价是这一行算两次——它只是几个字符串拼接，不值得为它加一个 @Local。
                    if (this.geoSourceLine().length > 0) {
                        Text(this.geoSourceLine())
                            .fontSize(13)
                            .fontColor($r('sys.color.font_secondary'))
                    }

                    // 键值里带上会变的三个字段：ForEach 只按 key 判断某一项要不要重建，而文件名在
                    // 替换前后不变——只拿 name 当键的话，替换完那一行不会重画
                    // （同 AGENTS.md §8 那条"只有换新实例才重画"的事实）。
                    ForEach(this.geoStates, (state: IGeoAssetState) => {
                        Text(this.geoAssetLine(state))
                            .fontSize(13)
                            .fontColor($r('sys.color.font_secondary'))
                    }, (state: IGeoAssetState): string =>
                    `${state.name}:${state.targetExists}:${state.targetSize}:${state.targetMtimeMs}`)
                }
                .alignItems(HorizontalAlign.Start)
                .width('100%')

                // 拷贝是异步的，busy 期间禁用；包里那两份 .dat 有任意一份不在时也不给按——
                // 那种情况下按下去一个字节都写不进去（见 geoPresetReady 的注释）。
                // sidecar 读不出来只让上面两行不显示，**不禁用按钮**。
                GridRow({
                    gutter: { x: 8, y: 8 },
                    columns: 12,
                    breakpoints: { reference: BreakpointsReference.ComponentSize }
                }) {
                    GridCol({ span: { xs: 6, sm: 6, md: 4, lg: 4 } }) {
                        Button(this.geoButtonLabel())
                            .width('100%')
                            .enabled(!this.isGeoBusy && this.geoPresetReady())
                            .onClick(() => {
                                this.confirmGeoReplace();
                            })
                    }
                }
                .width('100%')

                // The vendored module_filter_list showcase is demo content, kept out of
                // the configuration list and only reachable from debug builds.
                if (DEBUG) {
                    Divider()
                    Text($r('app.string.demo_section_title'))
                        .fontSize(18)
                        .fontWeight(FontWeight.Bold)

                    FilterListDemo()
                        .width('100%')
                        .height(320)
                }
            }
            .alignItems(HorizontalAlign.Start)
            .width('100%')
            .constraintSize({ maxWidth: 900 })
            .padding(16)
        }
        .width('100%')
        .height('100%')
    }
}
