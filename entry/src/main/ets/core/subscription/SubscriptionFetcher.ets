// SPDX-License-Identifier: GPL-3.0-or-later

/**
 * 订阅正文的抓取。这里只有网络：解析在 SubscriptionModel.ets，落盘在 ConfigManager。
 *
 * 失败只返回 undefined，不返回原因文本——说什么由界面决定，和 VpnLauncher.start() 只回
 * LaunchFailure 是同一个理由（一份信息只在一个地方措辞）。原因落日志，事后排查用。
 */

import { http } from '@kit.NetworkKit';
import Logger from '../../utils/Logging';

const TAG = 'core/subscription/fetch';
const CONNECT_TIMEOUT_MS = 10000;
const READ_TIMEOUT_MS = 20000;

export async function fetchSubscriptionBody(address: string): Promise<string | undefined> {
    const trimmed = address.trim();
    if (trimmed.length === 0) {
        Logger.Warn(TAG, 'refusing to fetch an empty subscription address');
        return undefined;
    }

    const request = http.createHttp();
    try {
        // expectDataType 必须显式给 STRING：订阅源常按 application/octet-stream 回，
        // 那时不指定类型的 result 是 ArrayBuffer，直接当字符串用就是乱码。
        const options: http.HttpRequestOptions = {
            expectDataType: http.HttpDataType.STRING,
            connectTimeout: CONNECT_TIMEOUT_MS,
            readTimeout: READ_TIMEOUT_MS
        };
        const response = await request.request(trimmed, options);
        if (response.responseCode < 200 || response.responseCode >= 300) {
            Logger.Error(TAG, `GET '${trimmed}' -> HTTP ${response.responseCode}`);
            return undefined;
        }
        if (typeof response.result !== 'string') {
            Logger.Error(TAG, `GET '${trimmed}' returned a non-text body`);
            return undefined;
        }
        return response.result;
    } catch (error) {
        Logger.Error(TAG, `GET '${trimmed}' failed: ${JSON.stringify(error)}`);
        return undefined;
    } finally {
        // 官方文档写得很明确：请求用完必须 destroy，否则内存泄漏。
        request.destroy();
    }
}
