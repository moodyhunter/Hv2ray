// SPDX-License-Identifier: GPL-3.0-or-later

/**
 * 配置记录的纯类型。单独成一个文件的理由和 WgParams 一样：这些形状原先在
 * ConfigCommon.ets，而那个文件 import fs——决策层（ConfigModel.ets）只要 import 就会把
 * 文件系统拖进来，用例就得先准备沙箱文件才跑得动。这一层的界线是"不 import 系统 API"，
 * 与后缀无关。
 *
 * IGroup 就是 groups.json 里 groups 数组的元素；连接索引（id/name/metadata）在
 * Connection.ets，内核配置正文在 connections/<id>.json，两者都由 BackupModel 定义路径。
 *
 * subscription 是**必填**而不是可选的：普通组带一个 address 为空串的订阅槽。理由有两条。
 * 一是 Qv2ray 把 isSubscription 与 address 分开存，两者会各自漂（磁盘上真的存在
 * "isSubscription=true 但地址为空"的组）；这里让"是不是订阅组"只剩一个判据。
 * 二是本仓的渲染器无条件写整条记录（对照 docs/qv2ray-group-subscription.md 里 Qv2ray
 * "等于默认值就不写"的序列化语义），groups.json 因此始终自描述、可读可手改。
 */

import type { ConfigRoot } from './Config';

/**
 * 订阅正文的解码方式。枚举值**就是磁盘上的小写串**（groups.json 里 `subscription.type` 的取值），
 * 所以不需要 StartupSettings.ets 那种"枚举 ↔ 磁盘串"的第二张映射表——枚举本身即磁盘值，
 * 读写共用一份，改串就是改磁盘格式。
 * Auto 走启发式（含 "://" 按明文、否则先 base64），也是缺值与认不出时的默认——与
 * settings.json 那支"认不出的枚举退回默认"同一个 philosophy：人手改坏的值不该让整份订阅失效。
 */
export enum SubscriptionType {
    Auto = 'auto',
    Base64 = 'base64',
    Plain = 'plain'
}

/** 组上的订阅信息。没有独立文件，只内联在 groups.json 的组记录里。 */
export interface IGroupSubscription {
    /** 订阅正文的地址；空串 = 这个组不是订阅组。 */
    address: string;
    /** 上次成功导入这份订阅的时间（epoch 毫秒）；0 = 从未。本期不做自动刷新，所以只有界面在读它。 */
    updatedAt: number;
    /** 正文按哪种方式解码；Auto = 按内容猜。缺值与认不出的值一律是 Auto（见 readGroupSubscription）。 */
    type: SubscriptionType;
}

/** 兜底组的固定 id：配置里没有它们时 ConfigModel.seedDefaultGroups 会补上，界面不给删。 */
export const DEFAULT_GROUP_ID = 'default';
export const SUBSCRIPTION_GROUP_ID = 'subscription';

export function emptyGroupSubscription(): IGroupSubscription {
    return { address: '', updatedAt: 0, type: SubscriptionType.Auto };
}

/**
 * 从任意一份组记录里读出一个可用的订阅槽；读不出完整的就是没有（返回 undefined）。
 *
 * 配置读盘（ConfigModel.normalizeGroupSubscription）和备份快照（BackupModel.parseSnapshotParts）
 * 都要做这件事，规则必须同源——两处各写一遍就是"快照里带着、读回来没了"的入口。
 * 判定只看 address：非空字符串才算订阅组。updatedAt 不参与判定，取不出正数就当 0（从没更新过）；
 * type 同理——缺失、不是字符串、认不出的值一律退回 Auto（与 settings.json 那支的枚举读法同一个
 * philosophy：人手改坏的枚举退回默认，而不是让整份订阅读不出来）。
 * 写法照 BackupModel 的 asField：动态字段先 typeof 再转型，不让 undefined 往下传。
 */
export function readGroupSubscription(raw: object): IGroupSubscription | undefined {
    const fields = raw as Record<string, Object | undefined>;
    const subscription = fields['subscription'];
    // typeof null === 'object'，所以 null 要单独挡掉：JSON 里写一个 "subscription": null 是完全可能的，
    // 漏了它下一行就会在 null 上取字段——这条路在 ConfigModel.ingestRecords 上，
    // 而它由 EntryAbility.onCreate 直接 await，崩掉就是启动时不再保存配置、也不申请长时任务。
    if (typeof subscription !== 'object' || subscription === null) {
        return undefined;
    }
    const subFields = subscription as Record<string, Object | undefined>;
    const address = subFields['address'];
    if (typeof address !== 'string' || address.trim().length === 0) {
        return undefined;
    }
    const updatedAt = subFields['updatedAt'];
    const type = subscriptionTypeOf(subFields['type']);
    return {
        address: address.trim(),
        updatedAt: (typeof updatedAt === 'number' && updatedAt > 0) ? updatedAt : 0,
        type: type
    };
}

/**
 * 磁盘串 → 枚举。枚举值即磁盘值，这里只做"认不认"：只认这两个显式取值，
 * 其余（缺失、不是字符串、认不出的串）一律回 Auto——不抛、也不把坏值往下传。
 */
function subscriptionTypeOf(raw: Object | undefined): SubscriptionType {
    if (typeof raw !== 'string') {
        return SubscriptionType.Auto;
    }
    if (raw === SubscriptionType.Base64) {
        return SubscriptionType.Base64;
    }
    if (raw === SubscriptionType.Plain) {
        return SubscriptionType.Plain;
    }
    return SubscriptionType.Auto;
}

export interface IGroup {
    id: string;
    name: string;
    connections: string[]; // connection id
    subscription: IGroupSubscription;
}

/** 一条待导入的连接：名字 + 完整内核配置。 */
export interface IImportedConnection {
    name: string;
    content: ConfigRoot;
}

/** 批量导入的结果。逐条调用导入接口算不出这个数，也省不下同一次写盘。 */
export interface IImportSummary {
    created: number;
    updated: number;
    skipped: number;
}
