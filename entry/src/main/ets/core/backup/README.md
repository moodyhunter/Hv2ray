# 备份还原（core/backup）

这里放 Hv2ray 全部备份/还原的格式定义与逻辑。两条入口共用同一套规则：

| 入口 | 触发方式 | 落点 |
| --- | --- | --- |
| 应用内导出/导入 | Settings 页「备份与还原」，文件选择器选一个 `.json` | 用户选的备份文件 |
| 系统级备份还原 | 换机克隆、云备份、应用迁移时由系统调用 `EntryBackupAbility` | 配置目录内的 `backup.json` |

## 1. 分层

| 文件 | 职责 |
| --- | --- |
| `BackupModel.ets` | 格式定义、解析、校验、数据修复、快照 ↔ 配置文件的互相转换、还原决策。**纯逻辑**。 |
| `BackupStore.ets` | 唯一读写文件系统的地方：列目录、读文本、写文本、调用 `ConfigManager`。 |
| `../../entrybackupability/EntryBackupAbility.ets` | 系统备份还原的生命周期钩子，只做日志和调用上面两个文件。 |

`BackupModel.ets` 刻意不 import 任何系统 API（`fs` / `hilog` / `application` / `BuildProfile`）。原因有两个：

- 用例（`../../../../ohosTest/ets/test/BackupModel.test.ets`）不用建 context、也不用准备沙箱文件，
  它只调用这里的函数；系统 API 都在 `BackupStore.ets` 那一侧；
- 应用内导出导入和系统级备份必须走同一份格式与决策，不能有第二套实现。

`BuildProfile` 的 `VERSION_CODE` / `VERSION_NAME` 只在 `BackupStore.currentAppVersion()` 一处读取。

## 2. 运行期数据

配置目录来自 `ConfigManager.configDirPath`：

```
<filesDir>/config/            # debug 构建下这个目录名是 config-debug/
├── groups.json               # 分组（含该组的 subscription 槽）；顶层只有 groups 这一段
├── connections.json          # 连接索引（id、name、tags、metadata）——从 groups.json 拆出来的那一份
├── settings.json             # 两段设置：`wireguard`（那 7 个字段）+ `startup`（自动连接与启动模式）
├── connections/<connId>.json # 每个连接一份完整 v2ray 配置
└── backup.json               # 本模块写的合并快照（见第 4.2 节）
```

注意 `connections.json`（顶层的索引文件）与 `connections/`（装正文的目录）只差一个字符：`connectionIdOfConfigPath`
按 `'connections/'`（带斜杠）判定，不会把索引误当成正文；改任一个名字都要确认另一个的判定还成立。

`backup.json` 不参与收集：`listConfigFiles()` 只取 `groups.json`、`connections.json`、`settings.json` 和
`connections/*.json`，否则快照会被当成一份配置反复套娃。顶层这三份都是白名单点名要的：连接索引拆出来单独放一份
文件之后，白名单漏掉它就是"备份里没有索引、还原后连接全成孤儿"。

## 3. 物理格式

### 3.1 备份文件（信封 envelope）

一个 UTF-8、两空格缩进的 JSON 文档。以下示例由实际代码（`createBackupEnvelope` + `encodeBackupEnvelope`）生成：

```json
{
  "format": "hv2ray-backup",
  "version": 1,
  "createdAt": 1749892323000,
  "appVersion": {
    "code": 1000000,
    "name": "1.0.0"
  },
  "snapshot": {
    "groups": [
      {
        "id": "default",
        "name": "Default",
        "connections": [
          "aB3xK9qL"
        ]
      },
      {
        "id": "subscription",
        "name": "Subscription",
        "connections": []
      }
    ],
    "connections": [
      {
        "id": "aB3xK9qL",
        "name": "HK-01",
        "metadata": {
          "generated": false
        },
        "tags": [
          {
            "type": "AddressFamily",
            "value": "4"
          }
        ],
        "config": {
          "remarks": "HK-01",
          "server": "203.0.113.9",
          "port": 443
        }
      }
    ],
    "settings": {
      "wireguard": {
        "privateKey": "kW8...",
        "peerPublicKey": "cJ9...",
        "peerEndpoint": "198.51.100.7:51820",
        "localIp": "100.64.0.2/32",
        "mtu": 1420,
        "keepaliveInterval": 25,
        "routes": [
          "100.64.0.0/10"
        ]
      },
      "startup": {
        "autoConnect": "last",
        "fixedConnectionId": "",
        "mode": "followLast",
        "lastConnectionId": "aB3xK9qL",
        "lastMode": "wgOnly"
      }
    }
  }
}
```

字段含义：

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| `format` | string | 固定 `hv2ray-backup`（`BACKUP_FORMAT`）。不是这个值的 JSON 直接判为 `not_backup`，不会去猜它的内容。 |
| `version` | number | 格式版本，写出的是 `BACKUP_FORMAT_VERSION`；读取接受 `[BACKUP_MIN_SUPPORTED_VERSION, BACKUP_FORMAT_VERSION]`。 |
| `createdAt` | number | 生成时刻，epoch 毫秒。只用于展示与排查，不参与任何判断。 |
| `appVersion` | object | 生成这份备份的应用版本（`code` = versionCode，`name` = versionName）。用于还原决策，见第 5 节。 |
| `snapshot.groups[]` | array | `{ id, name, connections: string[] }`，与运行期 `IGroup` 同构。 |
| `snapshot.connections[]` | array | `{ id, name, metadata, tags, config? }` —— 就是连接索引那一层加上一份正文。`metadata` 是 `connections.json`（老配置里是 `groups.json` 内联的那段索引）里那份元数据原样搬运；`tags` 是索引条目上那组 `{ type, value }`，本层当**不透明结构**原样搬运、不做归一化（去重、排序、空值丢弃都归配置层的 `ConnectionTags.normalizeTags`），读不到就当空数组——**必须显式读出来**，`parseSnapshotParts` 是重建对象，不读的字段还原时就没了；`config` 是 `connections/<id>.json` 的内容，缺文件时该字段缺失（而不是写空对象）。 |
| `snapshot.settings` | object | `settings.json` **原样搬运**：整个顶层对象照抄进去、照抄回来，本层不看里面有任何一个键。当前它是 `{ wireguard: {…}, startup: {…} }` 两段（"启动行为"那一支改的），而**本层一个字没改**——形状怎么变都不影响这里，见本节末尾那段。 |

**没有 schema 迁移层，因为不做有损反序列化**：`metadata` / `config` / `settings` 都按 `object` 搬运，`tags` 按 `object[]` 原样搬运，Hv2ray 不认识的字段也照样带回来。所以新增字段不需要升版本；只有**结构本身**变了才需要升 `version` 并在这里加读取分支。
这一版就按这条规则处理：连接索引从 `groups.json` 拆到独立的 `connections.json`，**信封里 `snapshot` 的字段一个字没变**，变的只是它在磁盘上摊成几个文件——所以 `BACKUP_FORMAT_VERSION` 没有升，新老备份文件之间不需要任何转换。
再下一版（连接 tag 那一支）按的是同一条规则：它给 `snapshot.connections[]` 的条目加了一个 `tags` 字段——读不到给空数组、写侧始终以数组落盘，所以是**加字段**而不是改结构，`BACKUP_FORMAT_VERSION` 仍然是 1（`BackupModel.ets:23-25`：写 1，接受区间 `[1, 1]`）。

**settings.json 换了形状，而备份层因此什么都没做**——这条要专门说清楚，免得下一个人以为改形状就得动这里。
`snapshot.settings` 的类型是 `object`，`collectBackupSnapshot` 把 `settings.json` 的正文整份读进来当它、
`renderBackupConfigFiles` 再把它整份写回去，中间没有任何按键取值的代码。所以 settings.json 从"顶层直接是 7 个 WireGuard 字段"
改成 `{ wireguard: {…}, startup: {…} }` 两段之后：老备份文件（扁平的那一份）与新备份文件（嵌套的那一份）**都能原样进出**，
`BACKUP_FORMAT_VERSION` 不用升，`BackupModel` / `BackupStore` 一行都没改。形状的判定全在配置层
（`ConfigModel` 的 `SettingsRecordRoot`：顶层有没有 `wireguard` 这个键就是"这一份是老形状"的唯一判据，
冷启动 load 紧接 save 把老形状写成新形状）。**连带的一条**：还原是覆盖语义，所以拿一份老备份还原会把 settings.json
换回老形状，而**还原这一步不迁它**——`importBackupFromUri` 收尾调的是 `ConfigManager.reloadConfigurations()`，
那只 clear + load + 通知，不写盘。文件会一直停在老形状直到下一次冷启动的 `saveConfigurations()`；期间读侧照常认它
（`SettingsRecordRoot` 的回退通道），所以不会卡住，但别在这中间去比对文件的字节形状。
上面那份示例刻意写成**嵌套的**新形状：备份侧任何"按顶层字段名取值"的写法都会在往返之后露出来。老形状据理也原样进出，
但那一句是读代码得出的结论、**没有夹具钉着**（`BackupModel.test.ets` 的 `sampleSettings()` 只有新形状那一份）。

`decodeBackupEnvelope()` 的判定顺序（任一不通过就返回 fatal issue，不给半成品）：

1. 空串 / `null` / 不是合法 JSON → `not_json`
2. `format` 不匹配 → `not_backup`
3. `version` 不是数字 → `not_backup`；大于当前 → `format_too_new`；小于下限 → `format_too_old`
4. `snapshot` 不是对象 → `no_groups_file`；内部读不动 → `not_backup`

### 3.2 快照 ↔ 配置目录

`renderBackupConfigFiles(snapshot)` 摊平成一组相对路径 + 文本；`collectBackupSnapshot(files)` 是反向。两者共用同一份 `snapshot` 形状，但**读盘要接两份文件**：`groups.json` 的顶层现在只有 `{ groups }`，连接索引在 `connections.json`（顶层 `{ connections }`）；信封里的 `snapshot` 则把两者内联在同一个对象里。所以解析函数仍然只有一个（`parseSnapshotParts`），只是签名变成 `parseSnapshotParts(groupsRaw, connectionsRaw | undefined, issues)`：两个入参就是索引的两个来源，后一份读不到时传 `undefined`。

索引的**来源顺序只有一处定义**——`indexSourcesOf(groupsRaw, connectionsRaw)`：第一个数组来自 `connections.json`，第二个是 `groups.json` 里那段 legacy 索引；按顺序读，前面的赢，后面的只补前面没有的 id（半迁移状态也稳）。只有 legacy 那一份时（老配置、老备份摊出来的文件）就只有一个来源，没有特殊分支。备份信封走的正是这一条：`decodeBackupEnvelope` 的第二个入参传 `undefined`。

`ConfigModel.ingestRecords(groupsText, settingsText, connectionsText)` 读配置目录时用的是**同一条规则**。`BackupModel` 刻意不 import `ConfigModel`（不把自己的用例拖进 `@ObservedV2` 的活状态里），所以"同源"只能靠注释互指 + 两侧各自的用例钉住：规则写得不一样，就是"界面上有这条连接、导出里没有"（或反过来），还原后 `groups.json` 引用着一份索引里没有的连接。

连接配置（正文）有**两个存放位置**，采信规则按来源区分，这点必须记牢：

| 来源 | 连接配置从哪读 |
| --- | --- |
| 备份文件（信封） | `snapshot.connections[].config` 内联。`decodeBackupEnvelope` 会把它读出来，还原时 `renderBackupConfigFiles` 据此写回 `connections/<id>.json`。**这一步漏了，还原后就只剩 groups.json + connections.json + settings.json，所有连接都读不到配置。** |
| 配置目录 | 以 `connections/<id>.json` 独立文件为准。索引里上一次还原残留的内联 `config` 不采信：找不到独立文件时清空它并报 `missing_connection_config`。 |

连接索引同样有两个存放位置，规则也一样是"新文件为准 + legacy 回退"：

| 来源 | 连接索引从哪读 |
| --- | --- |
| 配置目录（新格式） | `connections.json`。`groups.json` 里那段 legacy `connections` 只补它没有的 id；下次写盘写的是合并后的那一份，legacy 就此消失（**双读单写**，这条回退就是迁移通道，没有独立的迁移器）。 |
| 配置目录（老格式） | 只有 `groups.json` 里那段内联索引——`connections.json` **不存在不是错误**，不产生任何 issue。它读不出（空文件 / 坏 JSON）才提醒一句，并且照样回落到 legacy：坏的 `connections.json` 绝不能把 `groups.json` 一起废掉。 |
| 备份文件（信封） | `snapshot.connections` 内联，没有第二层文件；`parseSnapshotParts` 的第二个入参传 `undefined`。 |

上面那份快照渲染出的文件（就是 `renderBackupConfigFiles` 的返回顺序）：

```
settings.json                    # 谁也不引用它，放最前
connections/aB3xK9qL.json        # 连接正文
connections.json                 # 连接索引（引用正文文件）
groups.json                      # 分组（引用索引里的 id）——引用方永远最后写
```

写序和 `ConfigModel` 那条不变量是同一条：`connections/<id>.json` → `connections.json` → `groups.json`。
中途被杀掉最多留下一份没人引用的正文（报 `orphan_connection_config`），不会留下一份引用了不存在东西的索引。

`groups.json` 的内容：

```json
{
  "groups": [
    {
      "id": "default",
      "name": "Default",
      "connections": [
        "aB3xK9qL"
      ]
    },
    {
      "id": "subscription",
      "name": "Subscription",
      "connections": []
    }
  ]
}
```

`connections.json` 的内容（`groups.connections` 里那些 id 的定义处）：

```json
{
  "connections": [
    {
      "id": "aB3xK9qL",
      "name": "HK-01",
      "metadata": {
        "generated": false
      },
      "tags": [
        {
          "type": "AddressFamily",
          "value": "4"
        }
      ],
      "config": {
        "remarks": "HK-01",
        "server": "203.0.113.9",
        "port": 443
      }
    }
  ]
}
```

四点需要知道：

- 写回的 `connections.json` 里每个连接会**多带一份 `config`**（`IBackupConnection` 的完整形状）。这不影响正确性：`Connection.Fill()` 只按索引那四个字段的形状取值（`id` / `name` / `tags` / `metadata`），运行期正文始终从 `connections/<id>.json` 读。`collectBackupSnapshot()` 也只把它当缓存：独立文件在就用独立文件覆盖，独立文件不在就清空它并报 `missing_connection_config`，所以两个方向都稳定。保留完整形状是为了不在这里再造一遍索引的字段表。
- `tags` 在这一层是**不透明结构**：`readConnectionTags` 只做形状判定（不是数组 → 空数组；项不是对象、或 `type` / `value` 不是字符串 → 丢掉那一项），**不归一化**——排序、去重、"哪个 type 能重复"全在配置层的 `ConnectionTags.normalizeTags`。合法项是**原样**带过去的，项上多出来的字段也不丢（与 `metadata` 同一条理由）；这一点与配置层不一样：`Connection.ets` 的 `readTags` 只重建 `{ type, value }` 两个字段，人手加进去的键读回来就没了。上面两份示例里只画了 `AddressFamily` 一条是示意：真实情况下一条端点是 IPv4 的派生连接还会带 `Protocol`（值就是正文主出站的协议名），用户手加的 `Manual` 可以有多条。
- 键的顺序两个写入者不一样：本模块写 `connections.json` 用的是 `IBackupConnection` 的 `id` / `name` / `metadata` / `tags` / `config`，而 `ConfigModel.renderConnectionsIndexRecord`（冷启动那次 save）用的是 `Connection.doSerialize` 的 `id` / `name` / `tags` / `metadata`。JSON 对象的键序没有语义、读侧按键取值，所以两份读回来一样——但别拿 `diff` 去比这两次写出的文件。
- `config` 缺失的连接不会生成 `connections/*.json`，只留一条 `missing_connection_config` 提醒；但它在 `connections.json` 里的那条索引照常写。

### 3.3 备份文件名

`hv2ray-backup-YYYYMMDD-HHMM.json`（`suggestBackupFileName`），在文件管理器里按时间自然排序。后缀由 `BACKUP_FILE_SUFFIX` 定义，Settings 页的选择器过滤项也用它，不会写两份。

## 4. 两条入口的时序

### 4.1 应用内导出

`exportBackupToUri(uri)`：读配置目录 → `collectBackupSnapshot` → 有 fatal 就拒绝导出（不写半个文件出来）→ 否则用当前版本和时间戳包成信封写入目标文件（picker 授权后的 URI 直接走 `fs.open`）。

### 4.2 应用内导入

`importBackupFromUri(uri)`：读文件 → `decodeBackupEnvelope`（不可用直接失败，本机数据不动）→ `renderBackupConfigFiles` 写回配置目录（写失败即中止，已写出的文件不回滚）→ 刷新 `backup.json` → `ConfigManager.reloadConfigurations()` 把新数据推进内存并通知界面重建。

导入是**覆盖**语义，不是合并：备份里没有的分组会从 `groups.json` 中消失，备份里没有的连接会从
`connections.json` 中消失（两份索引都是整体重写）。磁盘上遗留的 `connections/*.json` 不会被删除，
但它们不再被任何索引引用，因此不可见。正在运行的内核不会自动重启，新配置在下次启动 VPN 时生效。

### 4.3 系统级

- `onBackup()`：`writeConsolidatedBackup(configDir)` 在配置目录里写一份 `backup.json`。备份框架搬运的是整个目录（`backup_config.json` 未配 `includes` 时，框架默认已覆盖 `data/storage/el2/base/files/`），这份自描述快照的作用是：让还原端能判断数据来自哪个版本，并在文件被部分搬运/损坏时提供一份可重建的依据。读不出可用数据时会**删掉**旧的 `backup.json`，避免用坏快照去盖掉还好的数据。
- `onRestore(bundleVersion)`：`restoreSystemBackup(configDir, sourceVersion)` 按第 5 节的决策处理，然后把结论写日志（`repair` / `keep` / `reset` + reason）。

这里不重写业务数据的搬运：`backup_config.json` 里未配置 `fullBackupOnly`（默认 false），框架仍以 `/` 为根把文件解压回原路径。

## 5. 还原决策

`planBackupRestore(input)` 只看三件事：数据来自哪个版本、快照能不能用、`groups.json` 能不能用。原则是**能修就修，拿不准就不动用户的数据，只有确实不可用才推倒重来**。

| 条件 | 结果 |
| --- | --- |
| `sourceVersion.code > 当前 versionCode` | `keep` —— 数据来自更新的版本，不能用旧版本的序列化器去重写它 |
| 快照不可用（缺 `backup.json` 或其中有 fatal），但 `groups.json` 可用 | `keep` —— 保留框架已经恢复好的文件 |
| 快照不可用，且 `groups.json` 也不可用 | `reset` —— 删掉 `groups.json`、`connections.json` 和 `backup.json`，应用下次启动时按默认分组重建。**连接索引必须一起删**：它是 groups.json 的下一跳（groups 引用索引、索引引用正文），留着它，"推倒重来"就会把旧索引读回来。正文不删：没有索引引用它们，它们只是孤儿——与既有约定一致。 |
| 快照可用且无 fatal | `repair` —— 用快照重写 `settings.json` / `connections/*.json` / `connections.json` / `groups.json`（就是上面那份清单与写序） |

判定 `groups.json` 是否「可用」= 能解析出至少一个分组（`isGroupsFileUsable`）。这条判定的语义没有随索引拆分变化，
而且它**只问 `groups.json` 那一份文件**（调 `parseSnapshotParts` 时第二个入参传 `undefined`）：新格式的
groups.json 里本来就没有 `connections` 段，那才是常态，必须判可用；连接索引缺失或坏掉，同样不构成
"groups.json 不可用"的理由——否则一次正常的还原会被无端推倒重来。

## 6. 问题码

所有检查返回 `IBackupIssue { code, detail, fatal }`，不抛异常、不静默丢数据。UI 按 `code` 取本地文案（`Settings.backupFailureText`），`detail` 只进日志。

| code | fatal | 含义与处理 |
| --- | --- | --- |
| `not_json` | 读备份文件时是；配置目录里 `settings.json` 或 `connections.json` 坏掉时否 | 空文件或不是合法 JSON。`connections.json` 读不出时 detail 会写明回落到 `groups.json` 里那段 legacy 索引，并且不影响 `groups.json` 那一份的解析 |
| `not_backup` | 是 | 不是 Hv2ray 的备份：`format` 不对、没有 `version`、或 payload 读不动 |
| `format_too_new` | 是 | 备份格式比当前构建新 |
| `format_too_old` | 是 | 低于 `BACKUP_MIN_SUPPORTED_VERSION` |
| `no_groups_file` | 是 | 没有 `groups.json`，或信封里没有 `snapshot` |
| `invalid_group` | 否 | 条目没有 `id`，跳过该条目 |
| `duplicated_group` / `duplicated_connection` | 否 | 同一个 id 在**同一份来源里**出现多次，只保留第一个。跨来源的同 id 不算重复——半迁移状态本来就有两份（`connections.json` 与 legacy 段），按"前面的赢"合并，不报 issue |
| `unknown_connection` | 否 | 分组引用了索引里没有的 id，去掉这个引用，其余数据保留 |
| `missing_connection_config` | 否 | 索引里的连接没有配置文件，或该文件不是合法 JSON |
| `orphan_connection_config` | 否 | `connections/` 下有文件不被**连接索引**引用，不纳入备份。detail 里的措辞就是 `… is not referenced by connections.json`（索引只来自老格式的 legacy 段时这句仍然这么写，指的是那一份合并后的索引）；code 与 fatal 都没变 |

## 7. 用例位置

| 位置 | 覆盖 | 要不要设备状态 |
| --- | --- | --- |
| `../../../../ohosTest/ets/test/BackupModel.test.ets` | 格式、修复、映射、还原决策等纯逻辑；索引的两个来源（只读 legacy、只读 `connections.json`、两份都在时以新文件为准、两份都缺就是空索引）、渲染出的那份清单与写序、坏掉的 `connections.json` 不连带废掉 `groups.json`、缺这个文件不算 issue、**settings.json 新形状（两段嵌套）在信封里原样进出、`renderBackupConfigFiles` 照抄它、groups.json 里没有 settings 段时快照的 settings 是空的** | 不要：只调用 `BackupModel` 的函数 |
| `../../../../ohosTest/ets/test/BackupStore.test.ets` | 真实沙箱文件的收集（白名单收得到 `connections.json`）、快照写入、修复/保留/重置（reset 删 `groups.json` + `connections.json` + `backup.json`）、`isGroupsFileUsable` 对没有 connections 段的 groups.json 仍判可用、以及经过 `ConfigManager` 的端到端导出导入 | 要 |

两个文件都在测试模块里，跑法一样：`devecocli build --modules entry@ohosTest` 编译，
`hdc shell aa test -b me.moody.hv2ray -m entry_test -s unittest OpenHarmonyTestRunner` 执行
（`hdc` 用 `/data/app/bin/hdc`，PATH 上那个不回显）。都要注册进
`entry/src/ohosTest/ets/test/List.test.ets`，否则不会被执行。

经过 `ConfigManager` 的那条端到端用例不许写用户真实的配置目录：它先 `setConfigDirForTest(<filesDir>/backup-it/config)`
把单例指到用例自建的那份，再 `reloadConfigurations()`（换目录之后必须 reload，否则内存里还是真实目录那一套数据），
`afterAll` 里删掉临时目录、把单例指回原路径并再 reload 一次。最后那条 `leaves_the_users_real_config_dir_untouched`
比较真实目录跑前跑后的快照，钉住这个保证。`exportBackupToUri` / `importBackupFromUri`
读的就是 `ConfigManager.configDirPath`，换目录对它们自动生效。

改格式时两边都要过：新增 `version` 分支就补一条「过新/过旧」的用例，改修复规则就补对应的 `planBackupRestore` 用例。
**连接索引的来源规则横跨四个用例文件**：动 `indexSourcesOf` / `parseSnapshotParts` 的签名 /
`renderBackupConfigFiles` / `listConfigFiles` 的顶层白名单 / reset 分支里删哪些文件，除了上面这两个文件，
还要 `../../../../ohosTest/ets/test/ConfigModel.test.ets`（纯层里那条同源的规则：双读、优先新文件、
坏一份不带崩另一份、两份索引各只写一次）与 `../../../../ohosTest/ets/test/ConfigManager.test.ets`
（真实目录上 `loadConfigurations()` → `saveConfigurations()` 那两步就是迁移执行点，加落盘顺序）一起过。
这四个文件是成对的：纯层钉规则本身，沙箱层钉这条规则真的落到磁盘上（AGENTS.md §7.4 是同一条要求）。
