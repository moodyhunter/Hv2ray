// SPDX-License-Identifier: GPL-3.0-or-later

/**
 * 配置记录的纯类型。单独成一个 .ts 文件的理由和 WgParams.ts 一样：这些形状原先在
 * ConfigCommon.ets，而那个文件 import fs——决策层（ConfigModel.ets）只要 import 就会把
 * 文件系统拖进来，用例就得先准备沙箱文件才跑得动。
 *
 * IGroup 就是 groups.json 里 groups 数组的元素；连接索引（id/name/metadata）在
 * Connection.ets，内核配置正文在 connections/<id>.json，两者都由 BackupModel 定义路径。
 */

import { ConfigRoot } from './Config';

export interface IGroup {
    id: string;
    name: string;
    connections: string[]; // connection id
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
