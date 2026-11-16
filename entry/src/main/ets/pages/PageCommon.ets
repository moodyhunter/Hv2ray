import { KernelEvent, KernelEventType, Stat } from "../utils/Common";
import { CommonEventUtils } from "../utils/CommonEventUtils";
import Logger from "../utils/Logging";

export function prettyPrintBytes(bytes: number): string {
    if (bytes === 0) {
        return "0 B";
    }

    const k = 1024;
    const dm = 2;
    const units = ["B", "KB", "MB", "GB", "TB", "PB", "EB", "ZB", "YB"];
    for (let i = 0; i < units.length; i++) {
        if (bytes < k) {
            return bytes.toFixed(dm) + " " + units[i];
        }
        bytes /= k;
    }

    return bytes.toFixed(dm) + " " + units[units.length - 1];
}

@ObservedV2
export class GuiStatObject {
    @Trace proxyUpRate: number = 0;
    @Trace proxyDownRate: number = 0;
    @Trace directUpRate: number = 0;
    @Trace directDownRate: number = 0;

    @Trace proxyUpTotal: number = 0;
    @Trace proxyDownTotal: number = 0;
    @Trace directUpTotal: number = 0;
    @Trace directDownTotal: number = 0;

    constructor() {
        CommonEventUtils.subscribeStatsEvent((stat: Stat) => {
            this.proxyUpRate = stat.proxyUp;
            this.proxyDownRate = stat.proxyDown;
            this.proxyUpTotal += stat.proxyUp;
            this.proxyDownTotal += stat.proxyDown;

            this.directUpRate = stat.directUp;
            this.directDownRate = stat.directDown;
            this.directUpTotal += stat.directUp;
            this.directDownTotal += stat.directDown;
        });
    }

    public get rxRateString() {
        return prettyPrintBytes(this.proxyDownRate) + '/s';
    }

    public get txRateString() {
        return prettyPrintBytes(this.proxyUpRate) + '/s';
    }
}

let statObject = new GuiStatObject();
export { statObject as GlobalStat };

@ObservedV2
export class GuiKernelStatusObject {
    @Trace status: KernelEventType = KernelEventType.Stopped;

    constructor() {
        CommonEventUtils.subscribeKernelEvent((event: KernelEvent) => {
            this.status = event.type;
        });
    }
}

let kernelStatusObject = new GuiKernelStatusObject();
export { kernelStatusObject as GlobalKernelStatus };

/**
 * 取资源里的文案，用于"标签 + 值"这种拼出来的字符串（列表里的一行、弹窗标题）。
 * 直接给 $r 拼不上变量。Home、分组管理页、订阅页都要这一步，所以放页面共用件这里一份，
 * 三处各写一遍的话连"取不到时返回空串"这个行为都会漂。
 */
export function textOfResource(tag: string, uiContext: UIContext, name: Resource): string {
    try {
        return uiContext
            .getHostContext()!
            .resourceManager
            .getStringSync(name.id);
    } catch (error) {
        Logger.Error(tag, `failed to load resource ${name.id}: ${JSON.stringify(error)}`);
        return '';
    }
}

/**
 * 时间戳 → 可排序、不依赖区域设置的短文本。不用 toLocaleString：它在不同语言下形状不同，
 * 用户没法据此判断先后，也没法在报告里对着看。0 或负数返回空串（"从没发生过"不显示日期）。
 */
export function formatEpochMs(millis: number): string {
    if (millis <= 0) {
        return '';
    }
    const at = new Date(millis);
    const pad = (value: number): string => (value < 10 ? `0${value}` : `${value}`);
    return `${at.getFullYear()}-${pad(at.getMonth() + 1)}-${pad(at.getDate())} ` +
        `${pad(at.getHours())}:${pad(at.getMinutes())}`;
}

export function kernelStatusColor(status: KernelEventType): ResourceColor {
    switch (status) {
        case KernelEventType.Starting: return $r('sys.color.warning');
        case KernelEventType.Started: return $r('sys.color.confirm');
        case KernelEventType.Crashed: return $r('sys.color.alert');
        case KernelEventType.Stopped: return $r('sys.color.icon_tertiary');
    }
}

export function kernelStatusLabel(status: KernelEventType): Resource {
    switch (status) {
        case KernelEventType.Starting: return $r('app.string.status_starting');
        case KernelEventType.Started: return $r('app.string.status_started');
        case KernelEventType.Crashed: return $r('app.string.status_crashed');
        case KernelEventType.Stopped: return $r('app.string.status_stopped');
    }
}