# Hv2ray — 仓库工作指南

Hv2ray 是一个 HarmonyOS（Stage model）VPN 客户端：ArkTS/ArkUI 界面 + `VpnExtensionAbility` + C++ NAPI 桥，
底下是**预编译**的 V2Ray/Xray 内核（`libHvCore.a` / `libHvStats.so`），本仓库不构建内核源码。

- bundleName：`me.moody.hv2ray`（`AppScope/app.json5`，versionName 1.0.0）
- SDK：`compatibleSdkVersion: "26.0.0"`，`runtimeOS: HarmonyOS`，ABI 只有 **arm64-v8a**
- 设备：`phone` / `tablet` / `2in1`；上游：https://github.com/moodyhunter/Hv2ray
- 构建走 `devecocli`（`@deveco-test/hmos-deveco-cli`），本仓库**没有 `hvigorw` wrapper**

## 0. 最省时间的四条事实

1. **`build-profile.json5` 与 `entry/src/main/cpp/core/` 下的二进制都不在版本库里。** `core/` 里 tracked 的只有三个
   文件：`product.tar.gz`、该目录自己的 `.gitignore`、`.gitkeep`；忽略规则来自那份**嵌套** `.gitignore`（`*.so` /
   `*.a` / `*.h`），不是根 `.gitignore`——解包还会写出两个同样被忽略的 `.h`。新克隆不补 §1 的两步，任何构建都会失败。
2. **ArkTS ↔ C++ 的接口不是"三处"，加一个参数要同时动这六处**（少一处的表现是"参数读不到"或 C++ 侧字段错位，而不是编译错误）；
   `pages/` 里没有 native 调用，所以"不用再动界面"成立，不成立的是"改这一处就够了"：
   ① `entry/src/main/cpp/types/libnative/Index.d.ts` — `startVCore` 收**四个位置参数** `config, statsPort, directTag, proxyTag`；还有 `stopVCore`、`onStatisticsEvent`、`interface Statistics`。
   ② `entry/src/main/cpp/src/entry.cpp` — `napi_property_descriptor desc[]` 注册；取参照 `NapiArgs<napi_string, napi_number, napi_string, napi_string>::Get`，再**逐字段**映射到结构体。
   ③ `entry/src/main/ets/vpn/VCoreManager.ets` — 按 ① 的顺序传实参；它的 `StartVCoreParams` 只是 ⑤ 那份的别名。
   ④ `entry/src/main/cpp/include/VCoreManager.hpp` — C++ 自己那份 `StartVCoreParams`，字段顺序是 `configuration / proxyTag / directTag / statsPort`，**与 ① 不一样**，靠 ② 的具名映射对齐。
   ⑤ `entry/src/main/ets/core/vpnlaunch/LaunchModel.ets` — `ILaunchPayload`（载荷字段的唯一定义处）、`LAUNCH_PAYLOAD_PARAM`（want 里那个键）、`parseLaunchPayload()`。
   ⑥ 事件 payload 有**两份定义**：① 的 `Statistics` 与 `entry/src/main/ets/utils/Common.ets` 的 `Stat`（字段同名，编译期没有任何约束）；注册这条回调的是 `vpn/VpnAbility.ets`——它自己 `import native from 'libnative.so'` 调 `native.onStatisticsEvent`，不经 `VCoreManager`。
3. **改配置模型 = 改磁盘格式。** `groups.json`、`connections.json`、`connections/<id>.json`、`settings.json` 的**解析与
   渲染只在 `core/config/ConfigModel.ets` 一处**（`parseRecordText` / `renderRecordText` / `renderGroupsRecord` /
   `renderConnectionsIndexRecord` / `renderSettingsRecord` / `renderConnectionRecord`）；**文件名与相对路径的词汇只在
   `core/backup/BackupModel.ets`**（`GROUPS_FILE` / `CONNECTIONS_INDEX_FILE` / `SETTINGS_FILE` / `CONNECTIONS_DIR` /
   `connectionConfigPath`），备份侧的 `renderBackupConfigFiles` 是同一形状的第二个写入者，两处必须同源；**落盘只在
   `core/config/ConfigManager.ets`**。组上的 `subscription`（只内联在 groups.json 的组记录里）是第二个现场：**读它有三处**
   ——`ConfigRecords.ets` 的 `readGroupSubscription`（唯一判定）、`ConfigModel` 的 private `normalizeGroupSubscription`（读盘）、
   `BackupModel.parseSnapshotParts`（快照）；后者是**重建对象**，不显式读出来的字段会在还原时静默丢掉。
4. **连接索引从 groups.json 拆到了独立的 `connections.json`，读侧双读、写侧单写、写序固定。** 以 `connections.json` 为准，
   groups.json 里那段 legacy `connections` 只补前者没有的 id；两份解析彼此独立，坏一份不带崩另一份。这条来源规则只有两个
   实现但必须同一条：`ConfigModel.ingestRecords` 读配置目录，`BackupModel.parseSnapshotParts` 经 `indexSourcesOf()` 读快照
   摊出来的同一批文件；两者刻意不互相 import，"同源"靠注释互指 + 两侧各自的用例钉住。写序是**正文 → `connections.json`
   → `groups.json`**（引用方永远最后写），唯一定义处是 `renderIndexRecords()` 与 `appendIndexRecords()`，落点清单见 §3 的
   ConfigModel 那行——少一处就是"索引与组不同批写"，真机上只表现成"下次启动少了几条连接"，很难归因。没有独立迁移器：
   EntryAbility 冷启动是 load 紧接 save，**那一步就是老格式 → 新格式的执行点**，读侧的回退通道本身就是迁移通道。
5. **内核路由规则要的两个 geo 文件是预置的，而"更新"只有一个出口。** `ConfigTags.ets` 的 `GEOSITE_PATH` / `GEOIP_PATH`
   指向 `<filesDir>/geosite.dat` 与 `geoip.dat`，数据本身在 `entry/src/main/resources/rawfile/geo/`（`geosite.dat` = v2fly
   `dlc.dat`、`geoip.dat` = v2fly `cn.dat`，两份都是 **cn 专用**变体，因为 `Generation.addRules()` 只用 `code: 'cn'`；
   旁边的 `source.json` 是手工换数据时的说明书，设置页读它显示"内置数据是哪一版"）。语义分两条，别混：
   **冷启动 `ensureGeoAssets()`（force=false）是"目标不存在才创建"**，已存在就完全不碰——不比对版本、不随应用升级重拷、
   不自愈坏文件；**设置页"分流数据"那一栏的按钮（force=true）才是唯一的更新出口**。判定只有
   `GeoAssets.shouldCopyGeoAsset()` 一处，写入只有 `GeoStore` 一处（`<目标>.tmp` → 写 → `rename`，所以正在跑的会话
   握着旧 inode，**替换后必须重启 VPN 才生效**）。这三件都容易记错：① geo 文件**不在 `configDirPath` 之下，因此不进备份**
   （`BackupStore` 只扫配置目录，这是对的，几 MB 的二进制不该进 `backup.json`）；② 冷启动那一处在 `EntryAbility` 与
   `VpnAbility` **各调一次不是冗余**——用户可以直接在系统设置里开 VPN，那条路径不经过 `EntryAbility`；③ 本地 mtime
   证明的是"这份文件何时落到这台机器上"，**不是"数据是哪一版"**，清数据后重拷会把它刷新成今天。

## 1. 环境准备

依赖工具：`devecocli`、`hdc`、Node（DevEco Studio 或 command-line-tools-for-hmos / Harmonybrew 都提供）。首次克隆后两步：

```sh
# 1) 生成自己的构建配置（根 .gitignore 里有 /build-profile.json5，不要提交）
cp build-profile.json5.example build-profile.json5
# 2) 解出预编译内核（写出的 .so / .a / 两个 .h 都被 core/ 下那份嵌套 .gitignore 忽略）
tar -xzf entry/src/main/cpp/core/product.tar.gz -C entry/src/main/cpp/core
```

`build-profile.json5.example` 的 `signingConfigs` 是**一个空对象**（`[ { } ]`，连 name 都没有），那份里没有签名键可以"换成
自己的路径"；签名由 DevEco Studio 生成写进 `build-profile.json5`（工作区这份是 `name: "default"` + `type: "HarmonyOS"` +
一个 `material` 块：加密的 storePassword/keyPassword、keyAlias，和指向 `~/.ohos/config/default_Hv2ray*.p12|.cer|.p7b` 的三条
路径；`products[].signingConfig` 引用的就是 `default`）。`devecocli signature generate --force`（另有 `--team-id` /
`--product`）这条路存在但**本机未实测**：`devecocli auth status` 回 `Not logged in`，而它会改写那份唯一真的配置。照抄
example 还少三段配置：`modules` 里的 `{ name: "module_filter_list", srcPath: "./3rdparty/module_filter_list" }`、
`strictMode` 的三个开关（`noExternalImportByPath` / `harLocalDependencyCheck` / `duplicateDependencyCheck`）、release 的
`debuggable: false`——而 `pages/FilterListDemo.ets` 确实 import 那个模块：要么补那段模块，要么别碰 demo 页。

`CMakeLists.txt` 用 `add_component()` 把 `core/libHvCore.a`（STATIC）和 `core/libHvStats.so`（SHARED）接进 `native`，并把
`.so` 复制到 `entry/libs/arm64-v8a/`（那个目录的 `.gitignore` 就是 `*.so`）——构建产物，不要手工维护。增删依赖改
`oh-package.json5`，再用 `ohpm install` 重新生成 lockfile（两份都标了 `AUTOGENERATED ... DO NOT EDIT THIS FILE DIRECTLY`）。
`ohpm` 不在 PATH 上：本机 CLT 根是 `/data/service/hnp/hmos-clt.org/hmos-clt_1.0.0/`，可执行文件在它的 `ohpm/bin/ohpm`。

## 2. 常用命令与检查闸门

```sh
devecocli build                                  # 默认 product=default, build-mode=debug；加 --modules entry --build-mode release 或 build clean
devecocli check lint entry/src/main/ets          # 规则集见 code-linter.json5；一次只接一个路径
devecocli check lint entry/src/ohosTest          # No defects found. / Files checked: 0（用例目录被 ignore 排掉）
devecocli device list                            # 列设备；裸 `devecocli device` 只回 usage，rc=1
devecocli run --module entry                     # 构建 + 安装 + 启动（flag 是单数 --module）
devecocli log --bundle-name me.moody.hv2ray --crash --tail 200
```

`devecocli check lint`（devecocli 0.3.4）的覆盖面与报告怎么读：
- **用例不参与 lint**：`code-linter.json5` 的 `ignore` 含 `"**/src/ohosTest/**/*"`，跑那个目录回 `No defects found.` /
  `Files checked: 0`；用例的语法/类型闸门只有 `devecocli build --modules entry@ohosTest`（§7.3）与真机上那条 `aa test`。
  **纯层的 `.ts` 却在 lint 范围里**（`files` 是 `["**/*.ets", "**/*.ts"]`）；哪些文件仍留 `.ts`、为什么，写在 §5。
- **不带路径跑全仓是 7 条**（由带 §8 那支 WIP 实测的 8 条减掉它的 1 条推出，未切到 HEAD 复跑；全是 Warning，`Errors: 0`，`Files checked: 3`）：① `3rdparty/module_filter_list/Index.ets` 的
  `hp-arkts-no-use-any-export-current`；②–⑥ `SerializableTypes.ts` 的 `no-explicit-any` ×2 与 `no-unsafe-return` /
  `no-unsafe-call` / `no-unsafe-member-access`（**已知未修项，登记在 §8**）；⑦ `Generation.ets` 的 `bad-deep-clone-check`。
  只跑 `entry/src/main/ets` 是其中的 6 条、`Files checked: 2`；**带 §8 那支未提交改动跑会多 1 条 `consistent-type-imports`**（来自那支新增的文件）。**`Files checked` 只数"有 finding 的文件"**，不能用来判断扫过哪些文件——`entry/src/main/ets`
  下是 46 个 `.ets` + 4 个 `.ts`，跑它也只报 2 个；看扫了什么是看 `files` / `ignore`。
- **`--incremental` 在 help 里、实际不支持**（`error: unknown option '--incremental'`，rc=1）；路径参数一次只接一个
  （`error: too many arguments for 'lint'. Expected 1 argument but got 2.`）；`--fix` 是真的，但**会改源码**。

测试只有**一个层级**：全部用例都在 `entry/src/ohosTest/ets/test/`（11 个用例文件 + `List.test.ets`，**新增文件必须在这里注册**
否则不执行），编译走 `devecocli build --modules entry@ohosTest`，执行走 `hdc shell aa test -b me.moody.hv2ray -m entry_test
-s unittest OpenHarmonyTestRunner`。原先 `entry/src/test/` 的 Local Test 层级已删：那批用例要完整的 previewer 可执行文件，
而本机 CLT 与 Harmonybrew 的 `ohos-sdk-previewer` 里都只有元数据。

| 用例（都在 `entry/src/ohosTest/ets/test/`） | 覆盖的东西 | 要不要设备状态 |
| --- | --- | --- |
| `BackupModel.test.ets`、`ShareLink.test.ets`、`LaunchPlan.test.ets`、`ConfigModel.test.ets`、`SubscriptionModel.test.ets`、`RuntimeSupport.test.ets`、`GeoAssets.test.ets` | 备份格式与还原决策（含索引来源的 `connectionIndexSourceTest` / `configFileMappingTest`）、分享链接解析与 V5 映射、启动装配（生成配置每一项的字段值与 notes）、配置模型的记录格式与增删改 / 导入匹配 / 族属判定（端点 → IPv4/IPv6）、订阅正文的解状与分桶、内核错误串拆段与界面用的格式化/谓词、geo 资产的 `shouldCopyGeoAsset` 真值表 / mtime 秒→毫秒 / sidecar 解析 / **预置清单与 `ConfigTags` 那两条常量同源** | 不要：不碰 fs、不建 context。`RuntimeSupport.test.ets` 的"不纯"只在 import（`utils/Common`、`pages/PageCommon`、`vpn/KernelFault`），用例本身不给任何设备状态 |
| `BackupStore.test.ets`、`ShareLinkDecode.test.ets`、`ConfigManager.test.ets`、`GeoStore.test.ets` | 真实沙箱文件读写（那份配置目录是用例自建的，不是用户现有的）、`@kit.ArkTS` 的 base64 行为、落盘层的先删后写 / 写失败只回布尔 / 两条通知时序 / settings.json 成功才推进内存、族属的进程内缓存（`ensureFamilies` 读正文把缓存取到最新、`familyOf` 只查表；它只保证取值，"哪些行重画"归界面判定）、geo 资产从 rawfile 拷进沙箱（缺失才拷 / 强制替换 / `.tmp` 残留 / 失败只回报不抛） | 要：这几类只能在沙箱里验 |

真机用例不许盖掉设备上现有的数据：走 `ConfigManager` 单例的那几步先 `ConfigManager.setConfigDirForTest(<filesDir>/…-it/config)`
指到用例自建的临时目录，再 `reloadConfigurations()` 之后才跑；`afterAll` 删掉临时目录、把单例指回原路径**并且再 reload 一次**
——只指路径不 reload，内存里留的就是临时目录那一套数据。两个文件末尾的 `leaves_the_users_real_config_dir_untouched` 钉这个保证。

### 真机与远程 shell：设备可见性由调用方进程的补充组决定

这台开发机本身就是 HUAWEI MateBook Pro（HarmonyOS 2in1），设备**一直在**，serial 是 `127.0.0.1:42507`（本机 hdc 回环）；
变的是**你在哪个进程里执行命令**。机制一句话：能不能操作真机，看调用方进程有没有 `7111(hdc)` 这个补充组——DevEco Studio
自带终端里的进程带它（顺带 `1007(log)`），BitFun 这类外部上下文不带。这不是二进制的性质、也不是文件权限：同一个
`~/.harmonybrew/bin/hdc`（3.2.0f）在没有那个组的一侧连 `list targets` 都不回显（rc=0、无输出），在有的一侧正常回显
`127.0.0.1:42507`；外部上下文这一类 shell 里要用 `/data/app/bin/hdc`（3.1.0e，没设备时给 `[Empty]`）。所以 **`devecocli
device list` 回 `No active devices.` 不等于这台机器没有设备**——先换通道确认再下结论；判"设备真的在"用 `devecocli device view
-t 127.0.0.1:42507`（回 `OS Version: API 26 (Release)`）或 `hdc -t 127.0.0.1:42507 shell id`。还有三条别归错：几个上下文的
`/data/app` 是**不同的挂载视图**，host 侧那两个都没有 `el2`，应用沙箱 `/data/app/el2/100/base/me.moody.hv2ray/files/...`
只有走设备侧（`hdc -t <serial> shell ...`）才看得见；**回环共享、进程视图不共享**——跨上下文连 127.0.0.1 没问题（自建代理就靠它成立），但别指望用 `kill` 停对面的
进程，pid 只在起它的那个视图里有意义；`ui window list` 只列活着的窗口，**不能拿它判断"应用在不在"**（进程可以靠 taskKeeping
或 VPN 扩展维持而没有窗口），判应用用 `hdc -t <serial> shell "ps -ef | grep me.moody"`——里面有 `me.moody.hv2ray:vpn` 就是
`VpnAbility` 被拉起了，但**那只证明扩展进程在**，不等于"内核正常"（§7.6 那三条仍未验）。

推荐通道 `tools/devshell.py`（自建代理，只听 127.0.0.1，只用 python3 标准库；这两个脚本**未跟踪**，见 §3）：服务端起在带 `7111(hdc)` 的那个上下文里，起错地方它自己退（rc=3）：

```sh
python3 tools/devshell.py serve --bg     # 服务端：粘进 DevEco Studio 自带终端跑；去掉 --bg 就是前台（打印自检三行）
# 客户端：在外部上下文这一侧跑同一份脚本（默认 127.0.0.1:47820，端口可省）
python3 tools/devshell.py ping                  # 先看对端 groups 里有没有 7111；没有，下面这些都不用试
python3 tools/devshell.py device-list           # 还有 id / files / window-list / screenshot / log / status
python3 tools/devshell.py start                 # aa start；停应用是 stop（aa force-stop）
python3 tools/devshell.py hdc shell "ls -l <设备路径>"     # 自动插 -t <serial>；--no-target 裸跑
python3 tools/devshell.py shell "ps -ef | grep hv2ray"     # 只包一层引号：管道在设备侧才展开
python3 tools/devshell.py stop-server           # 停代理走这条（`shutdown` 的别名；别用 kill，跨视图停不到）
```

规矩：服务端 `Popen(shell=False)`，**主机侧不展开管道/重定向**——要管道就交给设备侧（`shell "a | b"`）或 `run <argv…>`；退出码
原样透传（`run false` → rc=1），远端超时本地退 124；`--timeout` 与 `timeout_ms` **单位都是毫秒**；共享参数 `--host --port
--token --serial --no-target --timeout`（serial 走 `--serial` / `HOS_DEVICE`，默认 `127.0.0.1:42507`）。

兜底通道 `tools/ocsh.py`：借现成的 `opencode serve`（`http://127.0.0.1:4096`）的 `/api/shell`，不用自己起进程，但要吃它的
HTTP 形状与凭据；子命令 `info device-list id shell hdc start log window-list screenshot call`（`shell` 是**主机的** shell，
设备路径要用 `hdc` 包一层）；配置只从环境或 gitignored 的 `.bitfun/oc.env` 读（`OPENCODE_BASE_URL` / `OPENCODE_USER`（**必须
是 `opencode`**，否则 401）/ `OPENCODE_SERVER_PASSWORD` / `HOS_DEVICE`），脚本里没有真实密码。那台 serve 的坑：真实 API 只挂在
`/api/**`，别的路径被 SPA 连 200 一起吞成 `text/html`；`timeout` 单位是毫秒；输出走 `GET /api/shell/{id}/output`，`truncated` 按 `cursor` 续取；`status:"exited"` 有时不回报退出码——拿不到就按失败回报。

## 3. 目录地图

| 路径 | 职责 |
| --- | --- |
| `AppScope/app.json5` | 包名、版本、图标 |
| `build-profile.json5` | 签名、product、buildMode、模块列表（含 vendored 模块）；**gitignored**，见 §1 |
| `entry/src/main/module.json5` | Ability 声明：`EntryAbility`、`EntryBackupAbility`(backup)、`VpnAbility`(vpn)、权限 |
| `entry/src/main/ets/entryability/EntryAbility.ets` | 冷启动：`loadConfigurations()` → 紧接着 `saveConfigurations()`（§0.4）→ `ensureGeoAssets()`（§0.5，失败只落日志）→ `startBackgroundRunning`（taskKeeping + wantAgent 指向 `VPN_ABILITY_NAME`） |
| `entry/src/main/ets/entrybackupability/EntryBackupAbility.ets` | 系统级备份/还原（`BackupExtensionAbility`，`type: "backup"` + `$profile:backup_config`）：`onBackup()` 调 `writeConsolidatedBackup(ConfigManager.configDirPath)`，有 fatal issue 时不写快照、反而删掉旧的 `backup.json`（不拿坏快照盖还好的数据）；`onRestore(bundleVersion)` 调 `restoreSystemBackup(..., {code, name})` 并把 issues 逐条落日志。判断与处理全在 `core/backup/`，与 Settings 页共用同一份 |
| `entry/src/main/ets/pages/Index.ets`、`Settings.ets`、`Configurations.ets`、`FilterListDemo.ets`、`PageCommon.ets` | Tabs 外壳（`Home` / `Configurations` / `Settings`）；WG 参数与备份/还原入口；订阅页（取正文 → 看一眼 → 导进来，只调 `core/subscription/` 与 `ConfigManager`，自己不解正文，"建组 + 导入"按序 await）；`FilterListDemo` 是 demo 页（`Settings.ets` 里那段 `if (DEBUG)` 包着的 `module_filter_list` 展示同属 demo 残留），都不属于主功能；界面侧的派生状态与格式化（`GlobalStat` / `GlobalKernelStatus` 自订阅 events、`textOfResource`、`formatEpochMs`、`kernelStatusColor` / `kernelStatusLabel`），不含业务决策 |
| `entry/src/main/ets/pages/Home.ets` | 分组+连接列表、导航分栏（`DETAIL_ROUTE` / `GROUPS_ROUTE` 定义在这里，分发在 `detailPageMap`）、增删改与校验。族属标记的文字来自 core 的常量，页面不拼：`aboutToAppear` 先 `await refreshFamilies()` 再建第一版列表——代价是冷启动对每条连接各读一次正文；取值是全量收集成员 id（**不**按搜索关键字过滤：过滤只影响显示），`ConfigManager.ensureFamilies(ids)` 只把进程内缓存取到最新；`configListener` 里取族属排在 `refreshGroupRows()` **之后**、并且**不放进** `refreshGroupRows`——搜索框每个按键都会重算派生视图，那种改动不影响族属，每次按键去问一遍 core 是白付一次调用；**"哪些行旧了"由界面判定**：遍历 `connectionRowCache`，把 `row.family !== ConfigManager.familyOf(connId)` 的几条丢掉再走一遍 `refreshGroupRows`。这条判定为什么挪不给 core、又为什么要"换新实例 + 换键值"才重画，见 §8 最后一条 |
| `entry/src/main/ets/pages/components/` | Home 的拆分件：`HomeDetail`（选中连接的详情、启停入口与失败弹窗）、`HomeListRow`（一行连接：`@Param endpointFamily` 是族属标记，有值时走 HDS 的 `textItem.secondaryText` 并且**不设** `cardHeight`）、`HomeEditSheet`、`HomeGroupsPage`（分组管理页：组的增删改查与订阅，含手动"更新订阅"）、`HomeCommon`（列表派生视图与行尺寸；`HomeConnectionRow.family` 是 readonly 而不是 `@Trace`，行的 `.key()` 把 family 接在 connId 后面，例外写在类注释上） |
| `entry/src/main/ets/core/common/` | `ISerializable.ets`：抽象基类，`Serialize()` / `Fill()` 各包一个抽象的 `doSerialize()` / `doFill()`。`SerializableTypes.ts`：`Ctor` / `AbstractCtor` 与 `extendsBase()`（按原型链判子类）。`ConfigModel` 的两个记录类、`Connection`、`ConfigMetadata`、`WgSettings` 都是它的子类，`parseRecordText` 靠 `extendsBase` 决定走 `new + Fill` 还是直接 `JSON.parse`——所以 `ISerializable` 会把 `utils/Logging`（→ hilog）带进这些类，这就是"ConfigModel 保留 Logger"那条链路 |
| `entry/src/main/ets/core/config/ConfigModel.ets` | 配置的**全部决策与记录格式**，纯（边界见 §5）：`@ObservedV2` 的活状态（groups / connections / wgSettings）+ 组的 `planCreateGroup` / `planRenameGroup` / `planRemoveGroup` / `planSetGroupSubscription` + 连接的 `planImport` / `planRename` / `planMove` / `planRemove` / `planUpdateContent` / `planAddConnection`（返回要写的 `{path, content}` 与要删的相对路径）+ `ingestRecords(groupsText, settingsText, connectionsText)`（三个入参都是摊平的文件正文，读不到传 `undefined`；含订阅槽的归一化与索引的双读合并，规则见 §0.4）+ `parseRecordText` / `renderRecordText` / `endpointKeyOf` / `identityKeyOf`（认同一条连接用后者：端点 + uuid/password）+ 族属判定 `endpointFamilyOf`（复用 private `primaryEndpoint` / `addressFamily`；只有字面量 IP 才算，域名和读不出的写法是空串 = 不显示标记；标记文字 `FAMILY_IPV4` / `FAMILY_IPV6` 是这一层的未导出常量）。描述磁盘形状的是本文件内两个未导出的记录类：`GroupsRecordRoot`（`doSerialize` **只写 `groups`**；`doFill` 仍读 legacy `connections` 但必须容忍它缺失或不是数组——那里一抛的后果见 §4）与 `ConnectionsIndexRoot`（connections.json 的顶层）。要重写索引的落点共九处：`planCreateGroup` / `planRenameGroup` / `planSetGroupSubscription` / `planRemoveGroup` / `planRemove` / `planRename` / `planMove` 直接取 `renderIndexRecords()`，`planAddConnection` / `planImport` 经 `appendIndexRecords()`；第 10 处是 `ConfigManager.saveConfigurations()`。**`planUpdateContent` 是唯一的例外：它只写 `connections/<id>.json`，索引里没有它的份**（钉它的用例是 `plans_only_the_connection_file_for_a_content_update`）。用例在 `entry/src/ohosTest/ets/test/ConfigModel.test.ets` |
| `entry/src/main/ets/core/config/ConfigManager.ets` | 唯一碰 `fs` / `application` / `BuildProfile` 的**文件读写后端** + 单例 + 变更通知：`CONFIG_FILES_PATH_PREFIX = DEBUG ? 'config-debug' : 'config'`；`loadConfigurations()` 读**三份**（`groups.json` / `settings.json` / `connections.json`，最后那份读不到就交 `undefined` 由 model 回退——老配置就是没有这个文件，**不是错误**）、`saveConfigurations()` 写**两份索引**（`connections.json` 在前）、private `applyChanges()` **先删后写**、顺序照 writes 数组；还有 `reloadConfigurations()` / `setConfigDirForTest()` / `readGroupContents()` / `loadConnectionFromFile()` / `onChanged` / `offChanged`；族属走进程内缓存（`familyOf` 同步查表、`ensureFamilies` 读正文刷新、返回 `void`）。`Date.now()` 在这里取。各条时序的语义见 §4 |
| `entry/src/main/ets/core/config/ConfigRecords.ets`、`Connection.ets` | 前者：`IGroup`（groups.json 里 `groups` 数组的元素；`subscription` 是**必填**，普通组带一个 `address` 为空串的槽——"是不是订阅组"只有 address 一个判据，文件始终自描述）+ `IGroupSubscription` / `emptyGroupSubscription` + `readGroupSubscription`（只看 `address` 非空，`updatedAt` 不参与判定，`null` 单独挡掉）+ `DEFAULT_GROUP_ID='default'` / `SUBSCRIPTION_GROUP_ID='subscription'`（界面要藏掉删除入口的就是这两个常量）+ `IImportedConnection` / `IImportSummary`；它留在纯层的条件是不 import `fs` / `hilog` / `application` / `util` / `http` / native。后者是 **connections.json** 的活状态类：`@ObservedV2`，字段只有 `id` / `@Trace name` / `metadata`（正文在 `connections/<id>.json`），`doFill` / `doSerialize` 读写的就是这三个键；`insertConnection` 与 `ingestRecords` 造的、`connections` Map 存的、Home 行缓存按 id 复用的是**同一个实例**——改名之类的写法是**改实例的 `@Trace`**，不是换新对象（换新对象才重画，见 §8 最后一条） |
| `entry/src/main/ets/core/config/ConfigMetadata.ets`、`ConfigCommon.ets`、`ConfigTags.ets`、`Generation.ets`、`WgParams.ets`、`WgSettings.ets` | `ConfigMetadata`：`Connection.metadata` 的可序列化包装（内部是 `Map`，非字符串值丢掉并报错、白名单之外的 key **照样保留**只警告——磁盘上的未知字段不能在读回时消失；合法 key 目前只有 `'protocol'`）。`ConfigCommon`：只剩 `readFullFile` / `writeTextFile` 两个搬字节的函数（解析与渲染归 `ConfigModel`）。`ConfigTags`：**内核配置里**的出站/入站 tag（`PROXY_OUTBOUND_TAG='outbound'` / `DIRECT_OUTBOUND_TAG='direct'` / `WG_OUTBOUND_TAG='wg-outbound'` / `API_INBOUND_TAG` / `API_OUTBOUND_TAG` / `TUN_INBOUND_TAG='tun'` / `HTTP_INBOUND_TAG='http-in'`）、stats 端口（`STATS_PORT` / `STATS_PORT_VALUE=18888`）、geo 路径（`GEOSITE_PATH` / `GEOIP_PATH`）的单一来源——路由规则按 tag 指向出站，**这些值必须同源**，改一处没改另一处就是静默的路由错误（`'outbound'` 一度散在 6 处）。`Generation`：`ConfigurationBuilder` 在持久化配置上追加 stats API、TUN inbound、direct outbound、rules、WireGuard，**纯**——跳过了什么一律进 `builder.notes`，由调用方落日志。`WgParams`：`IWgParams`（WireGuard 出站的参数形状）+ `parseCidr`，另有一份 private `isUnsignedDecimal`（那一层不能 import `utils/Common.ets`）。`WgSettings`：`WireGuardSettings`（`extends ISerializable implements IWgParams`）就是 `settings.json` 的活状态类（`privateKey` / `peerPublicKey` / `peerEndpoint` / `localIp` / `mtu: 1420` / `keepaliveInterval: 25` / `routes: string[]`），字段默认空值是**刻意的**（§6）；`Generation` 侧只认那个接口，不被 `ISerializable → hilog` 拖住 |
| `entry/src/main/ets/core/config/ConfigDefs.ts`、`Config.ts`、`ConfigMetadataTypes.ts`、`core/common/SerializableTypes.ts` | 内核配置的 JSON 基元类型 / 内核配置的类与 init 形状（inbound、outbound、router、transport…）/ `ValidMetaDataKey` 白名单与 `MetaDataKey` / `Ctor` · `AbstractCtor` · `extendsBase()`。**这四个留 `.ts` 是因为各自的写法过不了 ArkTS 闸门，规则码逐条列在 §5**——不要"顺手改名" |
| `entry/src/main/ets/core/vpnlaunch/` | `LaunchModel.ets`：启动内核的**全部决策**，纯逻辑——`LaunchMode`（FullVpn / WgOnly）、`TUN_FD_PLACEHOLDER='<<FDXXX>>'`、`LAUNCH_PAYLOAD_PARAM='params'`、`VPN_ABILITY_NAME='VpnAbility'`、`ILaunchPayload`、`parseLaunchPayload()`（空串 / 解不开 / 顶层不是对象 / `config` 为空都回 `undefined`，任何输入不抛）、`LaunchFailure`、`ILaunchPlan`、`assemble()`（`statsPort` / `directTag` / `proxyTag` 全部取自 `ConfigTags.ets`）；用例在 `LaunchPlan.test.ets`。`VpnLauncher.ets`：起停内核的唯一副作用点——读连接文件、清 `access.log` / `error.log`、组 `Want`、调 `vpnExtension`、重启的 500ms 时序；`start()` 只回 `LaunchFailure`，弹窗归界面，`builder.notes` 只在这里落日志 |
| `entry/src/main/ets/core/backup/` | 备份/还原格式与决策（`BackupModel.ets` 纯逻辑 + `BackupStore.ets` 唯一落盘点），细节见其 `README.md`（见 §4 末那半句）。这一层还持有**配置文件名的唯一词汇**（§0.3）。注意 `connections.json`（顶层索引）与 `connections/`（正文目录）只差一个字符：`connectionIdOfConfigPath` 的前缀判定带斜杠所以不会混，改任一个都要确认另一个的判定还成立。索引拆分在这一层的三处落点：`parseSnapshotParts(groupsRaw, connectionsRaw | undefined, issues)` 的合并规则（本体在 `indexSourcesOf()`，与 `ingestRecords` 同一条）、`renderBackupConfigFiles` 写**四份**（`settings.json` 最前，因为谁也不引用它；然后正文 → `connections.json` → `groups.json`）、`BackupStore.listConfigFiles` 的顶层白名单（漏了就是"备份里没有索引、还原后连接全成孤儿"）。`BACKUP_FORMAT_VERSION = 1`、接受区间 `[1,1]`——**加字段不升版本，只有结构本身变了才升** |
| `entry/src/main/ets/core/sharelink/` | 分享链接导入：`ShareLinkIO.ets`（这一层的**类型与构造器**：`IShareLinkConnection`、三态结果 `IShareLinkDecodeResult`（`ok` / `reason` / `connections` / `notes` / `groupName`，三态必须分得开否则 UI 只能显示"导入失败"）、`rejectLink` / `acceptLink` / `acceptLinks`、注入点 `IBase64Codec` 与 `IShareLinkImporter`。**它不是内部文件**：`SubscriptionModel.ets` 也 import `IBase64Codec` + `IShareLinkDecodeResult`，改它就是同时改两层）、`LinkParsing.ets`（纯：分派判定 + 参数表 + **唯一的 jsonv5 映射** + 命名/端点/白名单公共函数）、各协议解析器 `VMess` / `VMessUrl` / `VLESS` / `Shadowsocks` / `SocksHttp` / `SSD`、`ShareLinkRegistry.ets`（注册表与三态分派）、`ShareLinkSupport.ets`（唯一碰 `util` / `hilog` 的边界，base64 由 `IBase64Codec` 注入；其中的 `ArkTsBase64Codec` 自己补 padding、自己转 base64url，和 `utils/Common.ets` 那个同名函数不是同一条码） |
| `entry/src/main/ets/core/subscription/` | 组的订阅，两层，切法和 sharelink 一样：`SubscriptionModel.ets` 纯——正文按哪种形状解（含 `://` 走明文逐行、否则先 base64）、跳过空行/注释、`https://` 行给一句人话、按 `groupName` 分桶、产出 `connectionRecordOf(outbound)` 那份"主出站 + 空路由骨架"的正文；base64 与"一行链接怎么解"都是注入的（`IBase64Codec` + `ShareLinkLineDecoder`），所以用例不建 context。`SubscriptionFetcher.ets` 是唯一碰 `@kit.NetworkKit` 的点，失败只返回 undefined，文案归界面。没有独立文件：订阅地址与上次时间在 groups.json 的组记录里。用例在 `SubscriptionModel.test.ets` |
| `entry/src/main/ets/core/geo/`、`entry/src/main/resources/rawfile/geo/` | 内核 geo 数据的预置与落盘，两层，切法同 vpnlaunch（§0.5）。`GeoAssets.ets` 纯——`GEO_ASSETS`（rawfile 路径 ↔ `ConfigTags` 那两条沙箱常量的**唯一对应表**）、`shouldCopyGeoAsset()`、`geoMtimeToEpochMs()`（`fs.Stat.mtime` 是秒、界面 `formatEpochMs` 收毫秒）、`parsePresetInfo()`（解 sidecar，任何输入不抛；**许可署名也从它渲染**，设置页那一行不在代码里写死许可证名，换数据时署名要跟着走）、`GEO_PRESET_DIR`。`GeoStore.ets` 是唯一 IO 点——`ensureGeoAssets` / `replaceGeoAssets` / `readGeoAssetStates` / `readPresetMeta`，外加 `setTargetDirForTest` / `resetTargetDirForTest` 给用例改落点（**与 `ConfigManager.setConfigDirForTest` 不同：这里空串是"清空覆盖"，不是拒绝**）。数据文件本身 tracked 在 `resources/rawfile/geo/`，来源、sha256 与**许可署名**记在同目录 `source.json` 里——**换数据要连它一起换**，否则设置页显示的版本与署名都是假的。**"预置可不可用"有两个判据、刻意的**：设置页的门禁问的是"包的清单里有没有这一份"（`getRawFileListSync`，便宜），写入问的是"这一份读出来是不是完整的"（整份读进来且非空，贵）——所以"文件在但读坏了"时门禁放行、由 `replaceGeoAssets` 的 `failures` 报出来，别试图统一成一个。写入是 `<目标>.tmp` → 写 → **`fsyncSync`** → `renameSync`：rename 保证的是原子换名，**不是内容已落盘**，fsync 那一行去掉就等于断电可能留下一份短一半的 `.dat`，而冷启动"存在就不动"永远不会去修它。用例在 `GeoAssets.test.ets`（纯）与 `GeoStore.test.ets`（沙箱） |
| `entry/src/main/ets/vpn/` | `VpnAbility.ets`：`VpnExtensionAbility`，建 TUN、把 `TUN_FD_PLACEHOLDER` 替换成 `fd:<n>`、`ensureGeoAssets()`（§0.5，起内核之前；**不是冗余调用**，系统设置里直接开 VPN 不经过 EntryAbility）、起停内核、发内核事件；自己 import `libnative.so` 注册 stats 回调（§0.2 ⑥），并用 `parseLaunchPayload()` 挡空配置。`VCoreManager.ets`：`libnative.so` 的 ArkTS 包装——**是它 import native，所以这一层用例进不去**；失败路径是 `catch` → `splitKernelFault(e.message)` → 广播 `KernelEventType.Crashed` → 回 `false`。`KernelFault.ets`：内核错误串按 `>` 拆段、去空白、丢空段，保证广播出去的一定是 `string[]`；它不 import 系统 API 与 native，所以这段判定有 `RuntimeSupport.test.ets` 兜 |
| `entry/src/ohosTest/ets/testrunner/OpenHarmonyTestRunner.ts` | 设备侧跑用例的 runner（`@ohos.application.testRunner` 实现）：注册 AbilityMonitor，再用 `executeShellCommand('aa start -b <bundle> -a TestAbility -m <module>')` 起 TestAbility。**它是 `.ts` 且不要改名**，理由见 §5 |
| `entry/src/main/ets/utils/` | `Common.ets`：`KernelEventType`、`KernelEvent`（`message: string[]`，就是 `splitKernelFault` 出来的那份）、`Stat`（native stats payload 的第二份定义，§0.2 ⑥）、`Constants`（两个进程内事件名）、`Utils.isUnsignedDecimal`（有调用点：Home 与 Settings 的端口/数值校验）、`Utils.base64Decode`（**没有调用点**，真正在用的是 sharelink 的 `ArkTsBase64Codec`，别改一个当两个）——带 `@kit.ArkTS`，所以不进纯层。`Logging.ets`：`Logger.Info/Warn/Error` + 组件级 TAG。`CommonEventUtils.ets`：进程内事件总线（内核状态、统计速率） |
| `entry/src/main/cpp/`、`3rdparty/module_filter_list/`、`docs/`、`tools/` | 前者是 `src/entry.cpp`（NAPI 注册）、`src/VCoreManager.cpp`、`include/`、`core/`（预编译产物，见 §0.1）、`types/libnative/`；后者是 vendored 本地 HAR 模块（**tracked**，27 个文件），不要顺手做全仓库风格改造。`docs/` 与 `tools/` **都未跟踪**（`git status` 回 `?? docs/`、`?? tools/`），新克隆没有——不要把里面的内容或那两个脚本当成共同前提；`tools/` 的用法在 §2 |

## 4. 关键流程（改之前先顺着走一遍）

### 启动 VPN
`pages/components/HomeDetail.ets` 的启动按钮 → `VpnLauncher.start(connId, LaunchMode, isRestarting)` → `ConfigManager.loadConnectionFromFile()`
→ `LaunchModel.assemble(root, ConfigManager.wireGuard, mode)` → `ConfigurationBuilder`（`addStatsApi` / `addHttpInbound` /
`addTunInbound(TUN_FD_PLACEHOLDER)` / `addFreedomOutbound(mode === WgOnly)` / `addRules` / `addWireguard`）→ `JSON.stringify` →
作为 `want.parameters[LAUNCH_PAYLOAD_PARAM]` → `vpnExtension.startVpnExtensionAbility()` → `VpnAbility.doCreateVpn()` 建 TUN 并替换 fd → `VCoreManager.StartVCore()` → `native.startVCore()`。

要点：
- 界面只剩按钮和弹窗：`VpnLauncher.start()` 用 `LaunchFailure` 说明缺了什么，`HomeDetail` 按它选
  `err_no_connection_selected` / `err_config_unreadable`。装配的决策部分有 `LaunchPlan.test.ets` 兜着，其余只有真机能验到底（§7.6）。
- 必须同源：`TUN_FD_PLACEHOLDER`（定义在 `LaunchModel.ets`，写侧 `assemble()` → `addTunInbound`，替换侧
  `VpnAbility.doCreateVpn`）、`LAUNCH_PAYLOAD_PARAM`（写侧 `VpnLauncher`、读侧 `VpnAbility.parseStartParams`）、
  `VPN_ABILITY_NAME`（起停两处 + EntryAbility 的 wantAgent + `module.json5`）——哪一处退回成字面量就是"参数读不到"。
  `VpnAbility` 也可能被系统按 wantAgent 重新拉起，那时 `want.parameters` 是空的：空配置必须直接报错
  （`parseLaunchPayload()`），不能交给内核（它只会回 `infra/conf/v5cfg: unable to load json > EOF`）。
- 装配步骤顺序不能重排：`addStatsApi` 与 `addWireguard` 往 `router.rule` 头部 `unshift`，`addRules` 的两条 geo 直连规则在
  尾部 `push`——规则顺序就是匹配优先级。内核错误通过 `KernelEventType.Crashed` 传给 Home 页弹窗，**每个 Crashed 事件对应
  一个弹窗**，失败路径上**不要补发多余的 Crashed**；Home 的监听先 `await VpnLauncher.stop()`，再把 `message` 里长度为 0 的段
  滤掉拼成正文，**一段都没有时用 `$r('app.string.err_kernel_start_failed')` 顶上**。`ConfigurationBuilder.notes` 只落日志。

### 配置持久化
`ConfigModel`（活状态与决策）+ `ConfigManager`（单例与文件读写后端）合起来持有 `<filesDir>/config/`（**debug 构建是
`config-debug/`**，由 `CONFIG_FILES_PATH_PREFIX` 决定）。相对路径只来自 `BackupModel` 的那几个常量：

```
groups.json                # 只有分组（含该组的 subscription 槽）；读侧仍认那段 legacy connections
connections.json           # 连接索引（id / name / metadata）——从 groups.json 拆出来的那一份
settings.json              # WireGuard 参数
connections/<connId>.json  # 每个连接一份完整内核配置
backup.json                # 备份模块写的自描述快照
```

写序、双读单写、"冷启动 load 紧接 save 就是迁移执行点"都在 §0.4。`connections.json` 不存在不是错误，坏 JSON 也只影响它自己，
绝不能把 groups.json 一起废掉——所以 `GroupsRecordRoot.doFill` 必须容忍那段缺失或不是数组：那里一抛，`parseRecordText` 就把它
吞成"整份 groups.json 读不出"，`seedDefaultGroups` 补两个空组，而紧接着的 `saveConfigurations()` 把空配置写回磁盘：用户的
分组在第二次启动时全没、正文全成孤儿。

界面靠 `ConfigManager.onChanged(listener)` 刷新；两条时序别混：`loadConfigurations()` 不通知、`reloadConfigurations()` 通知。
返回值布尔一律表示"落盘是否成功"，不是"内存改没改"；`saveWireGuardSettings()` 只在写成功后才推进内存（失败要留旧值）。
批量导入是"每组一次性读出正文（`readGroupContents`）→ `planImport` 匹配 → 一次写盘"：第一趟只按 `identityKeyOf` 做身份
认同、不改状态，第二趟按 身份 → 名字（本批一次性，`allowsNameReuse` 控制，所以同名的 IPv4/IPv6 两条各留一条）→
本批刚建的同身份 三级匹配；匹配只看内存里的 `planned`，与写盘调度无关，索引只写一次。时间戳由调用方传（`planImport`
的 `importedAt`），`ConfigModel` 自己不取时钟。

### 组与订阅
组的增删改查与订阅只有一个入口：`pages/components/HomeGroupsPage.ets`（在 Home 的 `Navigation` 里，和连接详情页同级）。改组名、
改订阅、删组都不碰连接正文，但都会重写**两份索引**（§0.4）。删组会连带删 `connections/<id>.json`，但**只删最后一个引用就在
本组的连接**（引用数由 `planRemoveGroup` 现场遍历 `groups` 得出，private `countGroupReferences`，不落计数器）。兜底组不给删：界面按 `ConfigRecords` 那两个常量先把菜单项藏掉，`planRemoveGroup` 再兜一层，`seedDefaultGroups` 会把它们补回来。

手动更新订阅：`ConfigManager.setGroupSubscription`（存地址）→ 点"更新订阅" → `fetchSubscriptionBody(address)` →
`parseSubscriptionBody(body, codec, decodeShareLink)` → `ConfigManager.importConnections(entries, groupId)` → 复用既有的
`planImport` → 该组 `subscription.address` 非空时把 `updatedAt` 推进到传进来的 `importedAt`。要点：**抓取失败不写任何东西**，
尤其不动 `updatedAt`（"上次成功更新于"必须是事实）；正文不单独存，下次更新是覆盖写；本期**没有**自动刷新、没有
`updateInterval`、没有关键词过滤器、没有 SIP008。`@Trace` 的 Map 不会把组的增删传到界面，只有 `notifyChanged()` 会。

### 备份与还原
两条入口（Settings 页的导出/导入、系统级 `EntryBackupAbility`）共用 `core/backup/` 的格式与决策：问题码、还原策略、
`collectBackupSnapshot` / `decodeBackupEnvelope` / `writeConsolidatedBackup` / `restoreSystemBackup` / `isGroupsFileUsable`
全在 `entry/src/main/ets/core/backup/README.md`——改这块之前必读，但那份 README 里讲连接 tag 的段落对应的是 §8 那支未提交的改动。

## 5. 代码约定

- **状态管理统一用 V2**：`@ComponentV2` / `@ObservedV2` / `@Trace` / `@Local` / `@Param`；不要在 V2 组件里混进 `@State` /
  `@Observed` + `@ObjectLink`（V1）。日志只走 `Logger`，每个文件一个 `const TAG`。注释解释**为什么**（含踩过的坑），中文；
  4 空格缩进。提交信息：小写祈使句、说明行为变化，例如 `refuse to hand the kernel an empty configuration`。
- SPDX 头（`// SPDX-License-Identifier: GPL-3.0-or-later`）**不是全仓约定**，它按目录分叉，操作规则只有一条：**跟随同目录
  邻居**。两个反例足够说明分叉：`core/backup/`、`core/subscription/`、`core/vpnlaunch/`、`entryability/`、
  `entrybackupability/` 全都带，而 `pages/`、`pages/components/`、`core/sharelink/`、`core/common/` 一个都不带；`core/config/`、
  `vpn/`、`utils/` 是一半一半——落在这种目录里先看邻居。C++ 侧同样分叉：`CMakeLists.txt` 与 `types/libnative/Index.d.ts`
  带，`entry/src/main/cpp/include/` 六个头里只有 `NapiCallback.hpp`、`NapiCallbackStorage.hpp` 带。
- **文件属不属于"纯"那一层，看 import，不看后缀**：纯层不 import `util` / `hilog` / `fs` / `application` / `http`，也**不
  import `libnative.so`**；这条切法的理由是**决策与副作用分开、用例不用建 context 或准备沙箱文件**。后缀不是界线：能进 ArkTS
  编译的纯文件一律 `.ets`（同时受 lint 与 `arkts-*` 语法闸门管；`.ts` 只受 lint 管，编译时按普通 TypeScript 处理）。新增
  纯层文件的默认动作就是 `.ets`；只有确实需要索引签名 / 工具类型 / 构造签名 / `as const` 这类 ArkTS 挡着的写法时才留 `.ts`。
  因自己的写法过不了闸门而留 `.ts` 的**只有四个**（规则码是编译器原话）：① `ConfigDefs.ts` — `arkts-no-indexed-signatures`
  （`JsonObject`）；② `Config.ts` — `arkts-no-obj-literals-as-types` / `arkts-no-utility-types`（`init?: Partial<XxxInit>`）/
  `arkts-no-definite-assignment`（`xxx!: T`）/ `arkts-no-untyped-obj-literals` / `arkts-no-noninferrable-arr-literals`；
  ③ `SerializableTypes.ts` — `arkts-no-ctor-signatures-funcs` / `arkts-no-any-unknown` / `arkts-no-is` /
  `arkts-no-intersection-types`；④ `ConfigMetadataTypes.ts` — `arkts-no-as-const` / `arkts-no-aliases-by-index` /
  `arkts-no-type-query`。这条界线**按文件生效**：定义挪到 `.ets`，规则就落到所有消费者头上——改后缀要看它的服务面。
  `testrunner/OpenHarmonyTestRunner.ts` 也是 `.ts`，那是另一回事：`aa test` 里那个类名是**按字符串**传给设备的，改名不会
  报错、只会让真机那条命令找不到 runner，它又在 lint 的 `ignore` 里，唯一闸门是 `build --modules entry@ohosTest`。
- 文案进资源：`entry/src/main/resources/base/element/string.json`（默认）与 `entry/src/main/resources/zh_CN/element/string.json`
  **两处都要补**；颜色同时考虑 `base/element/color.json` 与 `dark/element/color.json`（element 目录只有 `base` / `dark` /
  `zh_CN`，`string.json` 只有两份）。规则照旧，但**当前有一条违反是登记的事实**：base 比 zh_CN 多一个 `EntryAbility_label`，
  而它被 `module.json5` 的 `label: "$string:EntryAbility_label"` 引用；补不补、label 该不该本地化是单独一件事。
- 深拷贝只能用 JSON 往返（SDK 里没有 `structuredClone`），因此 `bad-deep-clone-check` 在 `Generation.ets` 里是已知且刻意保留
  的。C++ 保持 C++20、`-Wall -Wextra -pedantic`，遵守 `.clang-tidy` 里那几条 check；NAPI 参数取用走 `NapiUtils.hpp` 的 helper。

## 6. 硬约束

- **不要修改或替换 `entry/src/main/cpp/core/` 下的预编译产物**，除非任务明确就是内核/产物工作。
- **不要破坏 ArkTS/native 契约**：参数个数与顺序、返回形状、事件 payload 都要同步改，落点是 §0.2 那**六处**；少改一处的
  表现通常是"参数读不到"或 C++ 侧字段错位，而不是编译错误。
- **不要随手改 `entry/src/main/module.json5` 的 ability / extensionAbilities / 权限 / backgroundModes**，它们决定 VPN
  能否起来（`INTERNET`、`KEEP_BACKGROUND_RUNNING`、`WINDOW_TOPMOST`、`taskKeeping`）。
- `core/vpnlaunch/`、`core/config/Generation.ets`、`pages/components/HomeDetail.ets`、`pages/Home.ets` 直接决定 VPN 启动
  与路由行为，改动要按 §4 整条链验证，不要只看类型过没过。`3rdparty/module_filter_list/` 不要顺手做全仓库风格改造。
- 个人的 WireGuard 私钥/端点/地址不要写进源码：模型默认空值，真值在 Settings 页填入并持久化到 `settings.json`，
  机器相关文件保持 gitignored。

## 7. 验证（按改动面选最小的一层）

1. ArkTS：`devecocli check lint <改动的目录>` → `devecocli build`（编译期能抓到类型与资源引用问题）。先照 §2 那几条核对：给成
   `entry/src/ohosTest` 时**什么都没跑**；一次只接一个路径；`Files checked` 不是"扫过了"的证据。那四个留 `.ts` 的文件不受
   `devecocli build` 的 ArkTS 语法闸门管（那道闸只对 `.ets` 生效），改它们时兜你的是 lint 与用例。
2. native：同时检查 C++ 侧和 `Index.d.ts` 声明侧（六处落点见 §0.2）；`devecocli build` 会跑 CMake，缺 `core/` 产物时报的
   是环境问题。
3. 用例：改动落在任何一层，先 `devecocli build --modules entry@ohosTest`（唯一的编译闸门——用例不参与默认构建目标，`check
   lint` 又按 `ignore` 把它们排除），再 `hdc shell aa test -b me.moody.hv2ray -m entry_test -s unittest OpenHarmonyTestRunner`。
4. 配置模型：同时验证持久化（`ConfigModel` 的格式与决策 + `ConfigManager` 的读写）和运行期生成（`Generation`）两条路径。
   改格式时 `ConfigModel.test.ets`、`BackupModel.test.ets`、`BackupStore.test.ets` 都要过——后两个才是磁盘落到真机上的
   守门人；改 groups.json 里组的字段（例如 `subscription`）时 `parseSnapshotParts` 那条路必须一起测（它是重建对象）。
   **改连接索引的落点或来源规则，是四个用例文件一起过**：动 `CONNECTIONS_INDEX_FILE`、`ingestRecords` 的双读、
   `indexSourcesOf`、`renderIndexRecords` 的写序、`renderBackupConfigFiles`、`listConfigFiles` 的顶层白名单、
   `restoreSystemBackup` 的 reset 分支，就要 `ConfigModel.test.ets`（两份索引的往返、legacy 回退、以 `connections.json`
   为准、坏一份不带崩另一份）+ `ConfigManager.test.ets`（真实目录上的迁移不丢索引、落盘顺序）+ `BackupModel.test.ets`
   （快照摊出来的两份文件的合并与渲染）+ `BackupStore.test.ets`（收集带得上索引、reset 删三件）——纯层钉规则，沙箱层钉它落到磁盘上。
5. 启动装配：改 `LaunchModel` / `Generation` 时 `LaunchPlan.test.ets` 要过——它钉住了占位符、与 `ConfigTags.ets` 的同源
   关系、`LaunchMode` 决定的出站顺序和规则顺序。这层要保持不 import 系统 API：引进 `fs` / `hilog` 就等于失去意义。
6. VPN 运行时：必须验真实设备上的 **启动 / 停止 / 内核报错** 三条路径（`devecocli run` + `devecocli log --crash`），静态
   检查不能替代它；装配的决策部分有用例兜着，但"内核真的起不起来"没有自动化覆盖。**启动与停止这两条已经在真机上验过**
   （详情页的"重启"/"启动"/"停止"三个按钮，状态在 `已启动` ↔ `已停止` 之间正确翻转，`:vpn` 进程随之出现/消失，
   `error.log` 为空且直连流量在跑——即 geo 直连规则命中）；**仍未验的是"内核启动失败"那一条**（要人为造一次失败，
   例如指一个读不出的端口），别把它算成已覆盖。看不见设备的那类 shell 走 `tools/devshell.py`（用法在 §2 真机那一节）。
   要重看冷启动就先 `stop`（`aa force-stop -b <bundle>`）再起：这一对**实跑过了**，设备上正跑着用户的 VPN 时它不会
   自动把 VPN 带回来，得起完自己点一次启动。`devecocli run` 会重装（`--uninstall` 是先卸载再装）；**`hdc install -r`
   这种覆盖安装不带走 `<filesDir>/config-debug/` 那份用户配置**（实测：重装后 `connections.json` / `groups.json` 还在、
   只是被冷启动的 load→save 重写了一遍时间戳），`--uninstall` 那条仍未实测。日志过滤回空**不等于没有崩溃**：
   不带过滤并给 `--from` 时系统日志是有的，而应用自身 `Logger` 的输出未取到（`hilog -T <tag>` 也取不到）。
   设备侧还有一条会绊人的：**`hdc shell` 能读不能写应用沙箱**（SELinux `u:r:sh:s0`，对 `<filesDir>` 连 `touch` / `mkdir`
   都是 Permission denied，尽管目录是 `drwxrwxrwx`），所以"把某个文件挪走再验冷启动"这类事只能靠应用自己或 `bm clean`。

## 8. 已知可疑点（照实说明，不要顺手"规范化"）

- 工作区当前有一支**未提交**的改动：`git status --short` 回 `M core/config/ConfigModel.ets`、`M core/config/Connection.ets`、`M core/backup/BackupModel.ets`、三个用例文件 `M`，以及未跟踪的 `core/config/ConnectionTags.ts`——那支是给连接索引加标记的。
  **本文按 HEAD 的形状写**：§0 / §3 / §4 里"索引条目是 `id` / `name` / `metadata`""`planUpdateContent` 只写正文"这类说法，
  读之前先跑一次 `git status`；那支提交了就去核对代码，别只信这里。
- `core/common/SerializableTypes.ts` 那 **5 条 lint 告警是已知未修项**（§2 清单里的 ②–⑥），不是新引入的，也没有变成错误：
  那份文件的形状**天生要 `any`**（`Ctor` / `AbstractCtor` 就是 `new (...args: any[]) => T`，`extendsBase` 靠原型链判），
  收紧它要连着动 `ISerializable` 的使用面——五个子类加 `parseRecordText` 的分派都在那条链上。这里只登记。
- 配置的**写失败仍然只记日志、不上报**：`ConfigManager.applyChanges` 的布尔只来自写计划里那几个文件有没有写成功，删除失败
  连布尔都不影响。所以引用链上仍然可能断一节："groups.json 引用了一个不在 connections.json 里的 id"由备份模块事后报成
  `unknown_connection`，"connections.json 引用了一个不存在的连接正文"报成 `missing_connection_config`；两份索引部分失败还会
  留下"没有任何组引用的索引条目"——不报 issue，只是界面上看不见。
- 两处竞态是修好的，别当回归：插入连接的正文现在**按序 await** 落盘（原先 fire-and-forget，`notifyChanged()` 可能跑在文件
  存在之前）；同一次导入里重复端点的匹配只看内存 `planned`（原先会偶发开出两条）；订阅页"建组 + 导入"那一段同理。
- 删组是本仓第一个**一次改动删多个文件**的操作：`applyChanges` 先删后写，所以进程在中间被杀掉可能留下孤儿正文，也可能留下
  "索引里还引用着已经没有正文的 id"；两份索引之间同理。这些只是日志级别的问题，由备份侧报成 `orphan_connection_config` /
  `missing_connection_config` / `unknown_connection`——**不要说成"原子"**，写序也不保证中间态不存在。
- 派生视图那套"用 `@Trace` 驱动更新"对**带 UI Design 参数对象的行**不成立：文字写在 `HomeConnectionRow` 的 `@Trace` 上、
  换 `Repeat` 的键值、把宿主 `@Local` 改成子组件 `@Param`，三条路都不会让已经建好的那一行的 build 再跑；只有换成新实例
  重建才重画。现在的族属标记就是照这条事实做的（见 §3 的 Home 那行）。**这个判定只能留在界面侧**：core 写正文时先更新
  自己的缓存再 `notifyChanged()`，它不知道界面上还是旧值——按它回报的差分走就会漏（编辑连接把 address 从 `1.2.3.4` 改成
  `2001:db8::1`，那一行仍显示 IPv4，要到重载或重启才变；这是读代码链得出的结论）。照这个推，改名不换实例时那一行的标题
  大概也不会立刻变——**这条没有单独验证过**，别当已确认。
