import fs from '@ohos.file.fs';
import Logger from '../../utils/Logging';
import { util } from '@kit.ArkTS';

const TAG = 'config/ConfigCommon';

// IGroup / IImportedConnection / IImportSummary 在 ConfigRecords.ets：那份不 import 系统 API
// 与 native，纯类型待在那里，决策层才不会被这个 import fs 的文件拖进文件系统。
// 文本 → 记录对象、记录对象 → 文本的解析与渲染在 ConfigModel.ets（那里是格式的唯一来源）；
// 这个文件只搬运字节。

function decodeText(arrayBufer: ArrayBuffer): string {
    const decoder = new util.TextDecoder();
    return decoder.decodeToString(new Uint8Array(arrayBufer));
}

export async function readFullFile(filePath: string): Promise<string | undefined> {
    let buffer: ArrayBuffer;
    try {
        const file = await fs.open(filePath, fs.OpenMode.READ_ONLY);
        const bufferSize = (await fs.stat(file.fd)).size;
        buffer = new ArrayBuffer(bufferSize)
        const readSize = await fs.read(file.fd, buffer);
        await fs.close(file)
            .catch((e: BusinessError) => {
                Logger.Error(TAG, `failed to close file: ${JSON.stringify(e)}`);
            })
        if (readSize !== bufferSize) {
            Logger.Error(TAG, `read from file failed, expect ${bufferSize}, actural read size ${readSize}`);
            return undefined;
        }
    } catch (error) {
        Logger.Error(TAG, `failed to read from file '${filePath}': ${JSON.stringify(error)}`);
        return undefined;
    }

    const strContent = decodeText(buffer);
    return strContent;
}

export async function writeTextFile(content: string, filePath: string): Promise<boolean> {
    try {
        const file = await fs.open(filePath, fs.OpenMode.WRITE_ONLY | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
        await fs.write(file.fd, content);
        await fs.close(file)
            .catch((e: BusinessError) => {
                Logger.Error(TAG, `failed to close file: ${JSON.stringify(e)}`);
            });
    } catch (error) {
        Logger.Error(TAG, `failed to write to file: ${JSON.stringify(error)}`);
        return false;
    }
    return true;
}