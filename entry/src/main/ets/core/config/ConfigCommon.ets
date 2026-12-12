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

/** 删一个文件。清理路径上的失败只记日志——它不该盖掉真正的原因（同 GeoStore.removeQuiet）。 */
function removeQuiet(path: string): void {
    try {
        fs.unlinkSync(path);
    } catch (error) {
        Logger.Warn(TAG, `failed to remove '${path}': ${JSON.stringify(error)}`);
    }
}

export async function readFullFile(filePath: string): Promise<string | undefined> {
    try {
        const file = fs.openSync(filePath, fs.OpenMode.READ_ONLY);
        let buffer: ArrayBuffer;
        try {
            const bufferSize = fs.statSync(file.fd).size;
            buffer = new ArrayBuffer(bufferSize);
            // 循环读满为止：单次读允许**短读**（返回已读字节数，可能小于剩余量），
            // 原先的实现 readSize !== bufferSize 就把整份判失败——一份明明读得出来的文件
            // 因为一次系统调用没读满而整份作废，表现与"文件坏了"相同，很难归因。
            // 返回 0 视为失败退出，避免 0 字节推进造成死循环。offset/length 指到 buffer
            // 里还没读满的那一段；文件的读位置由 fd 自带游标推进，不用传 position。
            // （真机上实测：异步 fs.read 收 TypedArray 的 subarray 视图会被拒——
            // "Invalid arraybuffer or options"，所以这里连同同步 API 一起换掉。）
            let offset = 0;
            while (offset < bufferSize) {
                const readSize = fs.readSync(file.fd, buffer, { offset: offset, length: bufferSize - offset });
                if (readSize === 0) {
                    break;
                }
                offset += readSize;
            }
            if (offset !== bufferSize) {
                Logger.Error(TAG, `read from file failed, expect ${bufferSize}, actural read size ${offset}`);
                return undefined;
            }
        } finally {
            fs.closeSync(file);
        }
        return decodeText(buffer);
    } catch (error) {
        Logger.Error(TAG, `failed to read from file '${filePath}': ${JSON.stringify(error)}`);
        return undefined;
    }
}

/**
 * 文本 → 恰好装得下它的 ArrayBuffer。fs.writeSync 收 ArrayBuffer；按编码后的**字节数**比短写，
 * 不按 content.length——组名等字符串可以是非 ASCII，字符数不等于 UTF-8 字节数。
 */
function encodeToBuffer(content: string): ArrayBuffer {
    const encoded = new util.TextEncoder().encodeInto(content);
    const buffer = new ArrayBuffer(encoded.byteLength);
    new Uint8Array(buffer).set(encoded);
    return buffer;
}

/** 旧版直写实现：TRUNC → write → close。只服务 :// 路径（picker URI），理由见 writeTextFile。 */
async function writeDirectly(content: string, filePath: string): Promise<boolean> {
    const buffer = encodeToBuffer(content);
    try {
        const file = fs.openSync(filePath, fs.OpenMode.WRITE_ONLY | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
        try {
            const written = fs.writeSync(file.fd, buffer);
            if (written !== buffer.byteLength) {
                throw new Error(`short write to '${filePath}': ${written} of ${buffer.byteLength} bytes`);
            }
        } finally {
            fs.closeSync(file);
        }
        return true;
    } catch (error) {
        Logger.Error(TAG, `failed to write '${filePath}': ${JSON.stringify(error)}`);
        return false;
    }
}

/**
 * 每一次写要一个**自己专用**的中间文件名。
 *
 * 固定名 `<目标>.tmp` 在"同一时刻只有一个写入者"的前提下够用，而那个前提已经不成立了：
 * 迁移那一次冷启动上，`ConfigManager.saveConfigurations()`（写 settings.json）与自动连接
 * 尾部的 `rememberLastLaunch()`（**也**写 settings.json）可能并发，两者共用同一个 tmp 就会
 * 出两种坏法，而且都是静默的：
 * - A 先 rename 之后 tmp 已经不在目标旁边了，B 的 `renameSync` 拿到 ENOENT → 回 false，
 *   调用方只看到一行日志（"记住上次失败"/"启动设置没存上"），而用户看到的是一次莫名失败；
 * - 更坏的一种是 B 的 open(TRUNC) 落在 A 写完、rename 之前：B 把 A 的内容截掉重写，
 *   于是 **A 的 rename 成功、但换上去的是 B 的正文**；两份长度不同时还可能拼出混合正文。
 * 加序号让两次写各用各的 inode，上面两条都不成立。序号是进程内单调递增的，
 * 同一个文件的两次并发写一定拿到不同的名字。
 *
 * **代价要说清楚**：进程在 open 与 rename 之间被杀时留下的残件从此不会自愈——固定名下一个
 * 进程会用 TRUNC 把它覆盖掉，而带序号的残件谁也不认，只能留在配置目录里。
 * 这是刻意接受的：顶层白名单（BackupStore.listConfigFiles）不看它们，读侧按名字取文件也不看，
 * 而"为残件加一段清理"会把一个纯写入函数变成还要管目录形状的东西。
 */
let tmpSerial = 0;

function nextTmpPath(filePath: string): string {
    tmpSerial += 1;
    return `${filePath}.tmp.${tmpSerial}`;
}

/**
 * 原子替换写：<目标>.tmp.<序号> → 写 → fsync → close → rename 原子换名（照 core/geo/GeoStore.ets 的
 * writePresetToTarget）。为什么必须换掉原先的 open(WRITE_ONLY|CREATE|TRUNC) → write：
 * 这里是两份索引（connections.json / groups.json）与 settings.json 唯一的落盘点，而冷启动的
 * EntryAbility **每次启动都无条件回写一次**（那一步同时是老格式 → 新格式的迁移执行点）。
 * TRUNC 到 close 之间是一个非原子的截断窗口，进程在窗口期被杀（系统回收、用户划掉任务）
 * 就留下一份截断或空的 JSON；下一次启动整份被 parseRecordText 吞成 undefined，兜底组补上、
 * 空配置又被写回磁盘——"偶尔启动配置列表为空"就是这么来的。rename 是 POSIX 原子换名，
 * 读者永远只看到完整的一份；fsync 保证 rename 之前内容已落盘（rename 保证的只是换名原子，
 * 不是持久化——少了它，断电可能在 rename 之后留下一份短了一截的目标）。
 * 契约不变：失败只记日志回 false。
 *
 * **中间名带序号**（见 nextTmpPath）：同一个目标可以被并发写，固定名会让其中一次静默失败、
 * 甚至让另一次把对方的正文换上去。**同一次调用里写 → fsync → rename 三步用的必须是同一个名字**
 * ——它是下面那个局部 const，不要在任何一步重新拼。
 *
 * **:// 开头的路径退回直写**（writeDirectly）：DocumentViewPicker.save() 给的是
 * file://docs/... 这类 URI，全仓唯一把非沙箱路径交给这里的调用方是 BackupStore 的
 * exportBackupToUri。SDK 对 rename/renameSync 的路径参数只承诺"应用沙箱路径"，
 * URI 上能不能 rename、能不能在 URI 旁边建中间文件都没有承诺——与其赌，不如
 * 退回旧行为。这里的代价说得清：导出是**单文件、一次写成、随后交给系统**，没有并发
 * 读者依赖原子性，截断窗口最坏也就是一次导出失败（有 toast、不丢配置）。钉住这条
 * 分支选择的用例在 ConfigManager.test.ets（writes_a_picker_uri_shape_path_...）——
 * 注意那条用例的判别器与中间名的**具体形状**有关，改命名规则要连它一起看。
 */
export async function writeTextFile(content: string, filePath: string): Promise<boolean> {
    if (filePath.includes('://')) {
        return writeDirectly(content, filePath);
    }

    const tmp = nextTmpPath(filePath);
    const buffer = encodeToBuffer(content);

    try {
        const file = fs.openSync(tmp, fs.OpenMode.WRITE_ONLY | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
        try {
            const written = fs.writeSync(file.fd, buffer);
            if (written !== buffer.byteLength) {
                // 短写会把一份**截断的** JSON rename 到目标上，下次启动照样整份读不出。
                throw new Error(`short write to '${tmp}': ${written} of ${buffer.byteLength} bytes`);
            }
            // 必须在 close 之前：fd 一关就没得刷了。fsync 自己的失败也落进下面那个 catch，
            // 与写失败走同一条"清 tmp + 回 false"的路。
            fs.fsyncSync(file.fd);
        } finally {
            fs.closeSync(file);
        }
    } catch (error) {
        Logger.Error(TAG, `failed to write '${tmp}': ${JSON.stringify(error)}`);
        // 半份的 tmp 不留：它挂在目标旁边，下一次读目录还会看见它。
        removeQuiet(tmp);
        return false;
    }

    try {
        fs.renameSync(tmp, filePath);
        return true;
    } catch (error) {
        Logger.Error(TAG, `failed to rename '${tmp}' onto '${filePath}': ${JSON.stringify(error)}`);
        removeQuiet(tmp);
        return false;
    }
}