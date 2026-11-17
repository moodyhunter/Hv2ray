# Hv2ray — 仓库工作指南

Hv2ray 是一个 HarmonyOS（Stage model）VPN 客户端：ArkTS/ArkUI 界面 + `VpnExtensionAbility` + C++ NAPI 桥，
底下是**预编译**的 V2Ray/Xray 内核（`libHvCore.a` / `libHvStats.so`），本仓库不构建内核源码。

- bundleName：`me.moody.hv2ray`（`AppScope/app.json5`，versionName 1.0.0）
- SDK：`compatibleSdkVersion: "26.0.0"`，`runtimeOS: HarmonyOS`，ABI 只有 **arm64-v8a**
- 设备：`phone` / `tablet` / `2in1`
- 上游：https://github.com/moodyhunter/Hv2ray

## 0. 三条最省时间的事实

1. **`build-profile.json5` 和 `entry/src/main/cpp/core/` 里的二进制都是 gitignored 的。**
   新克隆不补第 1 节的两步，任何构建都会失败——这是环境问题，不是代码问题。
2. **ArkTS ↔ C++ 的接口不是"三处"，加一个参数的落点是下面六处**（①②③ 就是以前那三条，④⑤⑥ 是同一件事上实际还在的另外几处，都是本轮读源码取到的）：
   ① `entry/src/main/cpp/types/libnative/Index.d.ts`（声明；`startVCore` 收的是**四个位置参数**
   `config, statsPort, directTag, proxyTag`）、
   ② `entry/src/main/cpp/src/entry.cpp` 里的 `napi_property_descriptor desc[]`（注册）与同一文件里取参数的
   `NapiArgs<napi_string, napi_number, napi_string, napi_string>::Get` + 逐字段映射到结构体、
   ③ `entry/src/main/ets/vpn/VCoreManager.ets`（调用方，按 ① 的顺序传实参）。
   ④ `entry/src/main/cpp/include/VCoreManager.hpp` 还有 C++ 自己那份 `StartVCoreParams`
   （字段顺序是 `configuration / proxyTag / directTag / statsPort`，**和 ArkTS 那份不一样**，靠 ② 对齐）、
   ⑤ `core/vpnlaunch/LaunchModel.ets` 的 `ILaunchPayload` 与它的读取函数 `parseLaunchPayload()`（want 载荷的字段名）、
   ⑥ 事件 payload 有**两份定义**：`Index.d.ts` 的 `Statistics` 和 `utils/Common.ets` 的 `Stat`（字段同名，编译期没有约束），
   注册这条回调的是 `vpn/VpnAbility.ets`——它自己 `import native from 'libnative.so'`（第 5 行）并调
   `native.onStatisticsEvent`（第 70-72 行），不经 `VCoreManager`。
   载荷的字段只定义在 `ILaunchPayload`、`VCoreManager.StartVCoreParams` 是它的别名——这两句仍然成立，
   **"不用再动界面"也成立**（`pages/` 里没有 native 调用）；不成立的是"加参数改这一处就够了"：
   加一个参数要同时动 ①②③④⑤，少一处就是"参数读不到"或 C++ 侧错位。
3. **改配置模型 = 改磁盘格式。** `groups.json`、`connections.json`（连接索引）、`connections/<id>.json`、
   `settings.json` 的**解析与渲染只在 `core/config/ConfigModel.ets` 一处**（`parseRecordText` /
   `renderGroupsRecord` / `renderConnectionsIndexRecord` / `renderSettingsRecord` / `renderConnectionRecord`；
   要重写索引的写计划一律从 `renderIndexRecords()` 取，两份同批、顺序固定）；文件名与相对路径的词汇只在
   `core/backup/BackupModel.ets`（`GROUPS_FILE` / `CONNECTIONS_INDEX_FILE` / `SETTINGS_FILE` /
   `connectionConfigPath`）——备份侧的 `renderBackupConfigFiles` 是同一形状的第二个写入者，两处必须同源。
   落盘只在 `core/config/ConfigManager.ets`。同一批文件还被 `core/config/Generation.ets` 和备份还原模块
   （`core/backup/`，另有详细文档 `entry/src/main/ets/core/backup/README.md`）读写。
   组记录上的 `subscription`（订阅地址 + 上次导入时间，只在 `groups.json` 里，没有独立文件）就是这条
   规则的第二个现场：**读它有三处**——`core/config/ConfigRecords.ets` 的 `readGroupSubscription`（唯一一份判定）、
   `ConfigModel.normalizeGroupSubscription`（读盘）、`BackupModel.parseSnapshotParts`（快照）。
   `parseSnapshotParts` 是**重建对象**而不是搬运，不在那里读出来的字段会在还原时被丢掉。
   **第三个现场是连接索引本身**：它从 groups.json 拆到了独立的 `connections.json`，读盘是**双读单写**——
   `connections.json` 为准，groups.json 里那段 legacy `connections` 只补前者没有的 id；写只写新文件，
   这条回退通道本身就是迁移通道（没有独立的迁移器，冷启动 load→save 完成迁移）。这条来源规则只有两个实现，
   但必须同一条规则：`ConfigModel.ingestRecords(groupsText, settingsText, connectionsText)` 读配置目录，
   `BackupModel.parseSnapshotParts(groupsRaw, connectionsRaw | undefined, issues)` 经 `indexSourcesOf()`
   读快照摊出来的同一批文件（备份信封的 `snapshot` 本来就内联，`decodeBackupEnvelope` 于是传 `undefined`，
   走的就是"只有一份来源"那条分支，没有特殊代码）。两处写得不一样，还原后就是"groups.json 引用着
   索引里没有的连接"。`indexSourcesOf` 与 `ingestRecords` 刻意不互相 import（BackupModel 不想把活状态类
   拖进自己的用例），所以"同源"靠注释互指 + 两侧各自的用例钉住。
   **第四个现场是连接上的 `tags`**（tag 那支代码此刻还是工作区里**未提交**的 WIP，这一段写的是它现在的真实形状）：
   `connections.json` 的条目形状因此是 `id / name / tags / metadata`，`tags` 是**必填**、没有 tag 也写 `"tags": []`
   （`Connection.ets:35` 字段、`:45` 读盘走 `readTags`、`:52-56` 始终以数组落盘）。这份"单一来源"落在三处：
   **词汇与数据规则**只在 `core/config/ConnectionTags.ts`（`TAG_TYPE_*` / `TAG_TYPE_ORDER` /
   `MULTI_VALUE_TAG_TYPES` / `normalizeTags` / `mergeTags`）；**派生 tag 怎么从正文算**留在
   `ConfigModel.ets`（`DERIVED_TAG_SOURCES:375` + `derivedTagsOf:386` + `applyContentTags:961`），理由不是懒得搬，
   是取值要用 `primaryEndpoint` / `addressFamily` 那两条 ConfigModel 私有的判定，导出给 ConnectionTags 就形成
   循环 import 并且把同一条判定做出第二个现场；**备份侧**是 `IBackupConnection.tags`（`BackupModel.ets:68-76`）
   加 `parseSnapshotParts` 里显式的 `readConnectionTags`（`BackupModel.ets:344-350`，定义在 `:411`）——它把 tag 当
   **不透明结构**原样搬运、不做归一化，但**必须显式读**，不读的那一份在还原时静默丢掉，与上面 `subscription` 槽同一条坑。
   这一对的"同源"不是 import，是**字段名与形状的契约**（备份层不依赖配置层的类型，与它不 import `ConfigModel` 同一个理由），
   所以两侧各有用例钉着（`ConfigModel.test.ets` 的 `carries_the_tags_through_the_connections_index_verbatim` 那几条、
   `BackupModel.test.ets` 的 `connectionTagsCarryTest`）。
   最后一句是给名字的：`ConfigTags.ets` 与 `ConnectionTags.ts` 不是一回事，别看后缀像——前者是内核配置里的
   出站/入站 tag、stats 端口、geo 路径（§3 那行），后者是打在连接索引上的人类可读标记。

## 1. 环境准备

依赖工具：`devecocli`（`@deveco-test/hmos-deveco-cli`）、`hdc`、Node（由 DevEco Studio 或
command-line-tools-for-hmos / Harmonybrew 提供）。本仓库**没有 `hvigorw` wrapper**，构建走 `devecocli`。

首次克隆后：

```sh
# 1) 生成自己的构建配置（该文件被 .gitignore 忽略，不要提交）
cp build-profile.json5.example build-profile.json5
#   example 里的 signingConfigs 是**一个空对象**（`signingConfigs: [ { } ]`，连 name 都没有），
#   没有任何签名键可以"换成自己的路径"——那份里根本没有这一段。签名是 DevEco Studio 生成并写进
#   build-profile.json5 的（仓库里这一份的实测形状：name "default" + type "HarmonyOS" + 一个 `material` 块，
#   里面是 storePassword/keyPassword 的加密串、keyAlias，以及 storeFile/certpath/profile 三个指向
#   ~/.ohos/config/default_Hv2ray*.p12|.cer|.p7b 的绝对路径；products[].signingConfig 引用的就是 "default"）。
#   命令行这条路是存在的：`devecocli signature generate --force`（`signature --help` 与
#   `signature generate --help` 里都列着，还带 --team-id / --product），但**本机未实测**——
#   `devecocli auth status` 回 `Not logged in`，而这条会改写那份唯一真的 build-profile.json5（它 gitignored），
#   没跑过就不写成"照这步做"。

# 2) 解出预编译内核（core/ 下只 tracked 了 product.tar.gz）
tar -xzf entry/src/main/cpp/core/product.tar.gz -C entry/src/main/cpp/core
```

照抄 example 还有一个坑，只做静态对照、**没有实跑 `cp` + build**，按"照此推断"读：
`build-profile.json5.example` 的 `modules` 只列 `entry`（第 30-43 行），而仓库里那份 `build-profile.json5`
多一段 `{ name: "module_filter_list", srcPath: "./3rdparty/module_filter_list" }`（第 60-63 行）。
`pages/FilterListDemo.ets:2` 确实 `import ... from 'module_filter_list'`，根 `oh-package.json5` 也声明了
`"module_filter_list": "file:./3rdparty/module_filter_list"`——所以照抄 example 得到的配置与第 3 节里
"`build-profile.json5` = 模块列表（含 vendored 模块）"那句不一致，要么补那一段、要么就别碰 demo 页。

`CMakeLists.txt` 用 `add_component()` 把 `core/libHvCore.a`（STATIC）和 `core/libHvStats.so`（SHARED）
接进 `native`，并把 `.so` 复制一份到 `entry/libs/arm64-v8a/`——那份是构建产物，不要手工维护。

增删依赖改 `oh-package.json5`，然后用 `ohpm install` 重新生成 `oh-package-lock.json5`（两处 lockfile 都标了
`AUTOGENERATED ... DO NOT EDIT THIS FILE DIRECTLY`，不要手工编辑）。CLT 里 `ohpm` 可能不在 PATH 上，
位置在 `<command-line-tools>/ohpm/bin/ohpm`。

## 2. 常用命令

```sh
devecocli build                                  # 默认 product=default, build-mode=debug
devecocli build --modules entry --build-mode release
devecocli build clean
devecocli check lint entry/src/main/ets        # 规则集见 code-linter.json5；一次只接一个路径
devecocli check lint entry/src/ohosTest        # 实测：No defects found. / Files checked: 0 —— 用例目录被 code-linter.json5 的 ignore 排除了，lint 兜不到它
devecocli device                                 # 列设备
devecocli run --module entry                     # 构建 + 安装 + 启动
devecocli log --bundle-name me.moody.hv2ray --crash --tail 200
```

`devecocli check lint` 的覆盖面与报告怎么读（devecocli 0.3.4，下面每一条都是本机实跑；括号里的条数是
本轮工作区带着 tag 那支未提交 WIP 时跑出来的，那支改动变了条数就重跑）：
- **用例不参与 lint**：`code-linter.json5` 的 `ignore` 里写着 `"**/src/ohosTest/**/*"`，所以
  `devecocli check lint entry/src/ohosTest` 回 `No defects found.`、`Files checked: 0`。
  用例的语法/类型闸门只有 `devecocli build --modules entry@ohosTest`（第 7.3）与真机上那条 `aa test`，
  **没有"lint 这一步兜用例"这回事**——以前这句是错的。
- **纯层现在也在 lint 范围里**（这条以前写的是"按目录跑 lint 扫不到纯 `.ts` 层"，`a0c8b8b` 之后不成立，删掉了）：
  `code-linter.json5` 的 `files` 是 `["**/*.ets", "**/*.ts"]`，"哪些文件仍是 `.ts`、为什么"写在第 5 节那条里。
  **不带路径跑全仓回 8 条**——① `3rdparty/module_filter_list/Index.ets:3`（`hp-arkts-no-use-any-export-current`）；
  ②–⑥ `core/common/SerializableTypes.ts` 的 1:37、2:54（`@typescript-eslint/no-explicit-any`）与 8:5、9:9、9:24
  （`no-unsafe-return` / `no-unsafe-call` / `no-unsafe-member-access`），**已知未修项，登记在第 8 节**；
  ⑦ `core/config/ConnectionTags.ts:28`（`consistent-type-imports`，来自那支未提交的 tag WIP）；
  ⑧ `core/config/Generation.ets:32`（`bad-deep-clone-check`，第 5 节已记为刻意保留）。这一趟 `Files checked: 4`。
  只跑 `entry/src/main/ets` 是这批里的 7 条、`Files checked: 3`；只跑 `entry/src/main/ets/core/config` 是 2 条
  （⑦⑧）、`Files checked: 2`。
- **`Files checked` 只数"有 finding 的文件"，不能用它判断扫过哪些文件**：上面那些数就是这么来的——
  `entry/src/main/ets` 下有 46 个 `.ets` + 5 个 `.ts`，跑它也只报 3 个文件。看扫了什么是看 `files`/`ignore`，不是看这个数。
- **`--incremental` 在 help 里有、实际不支持**：`devecocli check lint --help` 列着
  `--incremental  Only check uncommitted files`，实跑 `devecocli check lint entry/src/main/ets --incremental`
  回 `error: unknown option '--incremental'`（rc=1）。别照 help 写脚本。

测试只有**一个层级**：全部用例都在 `entry/src/ohosTest/ets/test/`，编译走 `devecocli build --modules entry@ohosTest`，
执行走 `hdc shell aa test -b me.moody.hv2ray -m entry_test -s unittest OpenHarmonyTestRunner`。
原先 `entry/src/test/` 的 Local Test 层级已删除：那批用例需要命令行工具里有完整的 previewer 可执行文件，
而本机 CLT 与 Harmonybrew 的 `ohos-sdk-previewer` 都只有元数据（`sdk/default/openharmony/previewer` 里只有
`NOTICE.txt` + `oh-uni-package.json`），`hvigor test` 会在 `UnitTestArkTS` 编译通过后卡在 `spawn .../previewer/common/bin ENOENT`。
`hdc` 用哪一个是**按调用方进程**成立的，不是二进制的固有性质，更不是"这台机器没有设备"——决定它的是进程的补充组
`7111(hdc)`（见本节末尾）。在 BitFun 工作区 shell 里请用 `/data/app/bin/hdc`（`hdc.org` 的 3.1.0e，`list targets`
会正常回显，没设备时给 `[Empty]`）——PATH 上 Harmonybrew 那个 3.2.0f 在**这个**上下文里连 `list targets` 都不回显
（rc=0、无输出；`HDC_SERVER_PORT=5037/8710` 都试过，一样不回显）。换到 DevEco 自带终端那一类上下文（带 `7111(hdc)`）
正好反过来。设备可见性随进程怎么变、够到真机的两条通道（`tools/devshell.py` 与 `tools/ocsh.py`），见本节末尾那一小节。

代码的切法不变，但界线要说准：**"纯"看的是 import，不是文件后缀**——`core/backup/BackupModel.ets`、
`core/sharelink/LinkParsing.ets`、`core/subscription/SubscriptionModel.ets`、`core/vpnlaunch/LaunchModel.ets`
（连同它调用的 `core/config/Generation.ets`）不 import 系统 API（`util` / `hilog` / `fs` / `application` / `http`），
也**不 import `libnative.so`**（那条同样成立：`vpn/VCoreManager.ets` 因为 import 它，用例进不去）。
只是"纯"现在的理由是**决策与副作用分开、用例不用建 context
或准备沙箱文件**，不再是"为了在无设备上跑"。
后缀在 `336501c` + `a0c8b8b` 这两个提交之后已经不是判据了，合起来的效果是：**`.ets` 与 `.ts` 都在 lint 范围里**
（`code-linter.json5` 的 `files` 现在含两个后缀），而能过 ArkTS 编译闸门的纯文件已经转成 `.ets`——转的好处是那份文件
从此**同时**受 lint 和 `arkts-*` 语法闸门管着（`.ts` 只受 lint 管，编译时按普通 TypeScript 处理）。转不动的四个文件
与各自的规则码写在第 5 节，别再"顺手改名"把它们撞进编译错误里。

`core/config/ConfigModel.ets` 是这条切法在配置侧的版本：它不 import `fs` / `application` / `BuildProfile`，
也不 import `ConfigCommon.ets` 的读写函数——输入是摊平的文件正文，输出是 `{path, content}` 写计划。
但它**保留 `Logger`**（以及经 `ISerializable` 传进来的 hilog）：那里的标准是"用例不用建 context、
不准备沙箱文件"，不是零系统 API。`core/config/ConfigRecords.ets` 存 `IGroup`、`IGroupSubscription`（组的订阅信息，内联在 groups.json 的组记录里，
没有独立文件）、`readGroupSubscription`（配置读盘与备份快照共用的那一份判定）和兜底组的 id 常量
（`DEFAULT_GROUP_ID` / `SUBSCRIPTION_GROUP_ID`），放在这一层的理由与 `WgParams.ets` 相同——它一 import 带 `fs` 的模块就破功。
`subscription` 在 `IGroup` 里是**必填**（普通组带一个 `address` 为空串的槽）：这样"是不是订阅组"只有 address
一个判据，groups.json 也始终自描述。界面上要隐藏删除入口的，就是这两个常量。

| 用例（都在 `entry/src/ohosTest/ets/test/`） | 覆盖的东西 | 要不要设备状态 |
| --- | --- | --- |
| `BackupModel.test.ets`、`ShareLink.test.ets`、`LaunchPlan.test.ets`、`ConfigModel.test.ets`、`SubscriptionModel.test.ets`、`RuntimeSupport.test.ets` | 备份格式与还原决策（含 tag 在快照里显式搬运：`connectionTagsCarryTest` 的 `carries_tags_when_rebuilding_index_entries` / `writes_tags_back_into_the_index_file_verbatim` / `keeps_tags_through_collect_and_render` / `tolerates_bad_or_missing_tags_without_throwing`）、分享链接解析与 V5 映射、启动装配（含生成配置每一项的字段值与 notes）、配置模型的记录格式与增删改/导入匹配/族属判定（端点 → IPv4/IPv6）、**连接 tag 的数据规则与派生刷新**（`normalizeTags` 的排序/去重/空值丢弃、`mergeTags` 只换派生那一半、`every_declared_derived_type_is_produced_and_reported_as_derived` 钉两份清单不各自漂、`carries_the_tags_through_the_connections_index_verbatim` 与 `normalizes_the_tags_of_either_index_source` 钉索引往返、`writes_an_empty_tags_array_instead_of_omitting_the_field` 钉"必填、始终以数组落盘"、`refreshes_derived_tags_on_a_content_update_and_writes_the_indexes_with_them` 钉正文与索引同批）、订阅正文的解状与分桶、内核错误串拆段与界面用的格式化/谓词 | 不要：不碰 fs、不建 context。`RuntimeSupport.test.ets` 的"不纯"只在 import（`utils/Common`、`pages/PageCommon`、`vpn/KernelFault`），用例本身不给任何设备状态 |
| `BackupStore.test.ets`、`ShareLinkDecode.test.ets`、`ConfigManager.test.ets` | 真实沙箱文件读写（那份配置目录是用例自建的，不是用户现有的）、`@kit.ArkTS` 的 base64 行为、落盘层的先删后写/写失败只回布尔/两条通知时序/settings.json 成功才推进内存、族属的进程内缓存（`ensureFamilies` 读正文把缓存取到最新、`familyOf` 只查表；它只保证取值，"哪些行重画"归界面判定）、tag 落到真实磁盘再被修回来（`keeps_connection_tags_through_the_real_snapshot_and_repair`） | 要：这三类只能在沙箱里验 |

真机用例不许盖掉设备上现有的数据：走 `ConfigManager` 单例的那几步（`BackupStore.test.ets` 的导出/导入、
`ConfigManager.test.ets` 全部落盘用例）先 `ConfigManager.setConfigDirForTest(<filesDir>/…-it/config)`
把单例指到用例自建的临时目录，再 `reloadConfigurations()` 之后才跑；`afterAll` 删掉临时目录，
把单例指回原路径**并且再 reload 一次**——只指路径不 reload，内存里留的就是临时目录那一套数据。
`BackupStore.test.ets` 与 `ConfigManager.test.ets` 末尾那条 `leaves_the_users_real_config_dir_untouched`
钉的就是这个保证。之前它直接写 `config-debug/`——测试跑一遍就等于改了用户的 `groups.json` 和连接文件。

新增用例文件后要在 `entry/src/ohosTest/ets/test/List.test.ets` 里注册，否则不会被执行。

### 真机与远程 shell：设备可见性由调用方进程的补充组决定

这台开发机本身就是 HUAWEI MateBook Pro（HarmonyOS 2in1，`uname -a` 回 `HongMeng Kernel 1.13.0 ... aarch64`）。
设备**一直在**，serial 是 `127.0.0.1:42507`（本机 hdc 回环）；变的是**你在哪个进程里执行命令**。

机制一句话：**能不能操作真机，看调用方进程有没有 `7111(hdc)` 这个补充组。** DevEco Studio 自带终端里的进程
属于 DevEco 那个包，因此带它（顺带 `1007(log)`）；BitFun 这类外部上下文没有。两边 `id` 的实测对照（除了各自的
uid，两组组别只差 `1007(log)` 和 `7111(hdc)`，而设备可见性由后者决定）：

```
# BitFun 工作区 shell（工具与人工 shell 都是这一类）
uid=20020228 gid=20020228 groups=20020228,1006(file_manager),1076(expert),1097(netsys_socket),3023(usb_host),3099(shader_cache)
# 127.0.0.1:4096 那侧（opencode serve，跑在 DevEco 自带终端里）
uid=20020172 gid=20020172 groups=20020172,1006(file_manager),1007(log),1076(expert),1097(netsys_socket),3023(usb_host),3099(shader_cache),7111(hdc)
```

**所以这不是二进制的性质、也不是文件权限，是调用方进程的补充组。**同一个 `/storage/Users/currentUser/.harmonybrew/bin/hdc`
（3.2.0f）在没有那个组的一侧连 `list targets` 都不回显（rc=0、无输出，`HDC_SERVER_PORT=5037/8710` 都一样），
在有那个组的一侧正常回显 `127.0.0.1:42507`。同理，`opencode acp` 那支 `ps` 里看得见的父子链是
`bitfun`(41502) → `opencode acp`(44547) → `opencode serve --stdio --port 0`：它是 BitFun 的子进程，属于同一类
无权限上下文——这就是它那侧 `/data/app/bin/hdc` 回 rc=126 的原因。rc=126 **不是文件权限、也不是没装**：
`ls -lL` 看得见该文件（mode 755），把 `/bin/ls` 复制到自己的、可写且非 noexec 的 cache 目录里再执行仍然 126。
（那一支的 `id` 本轮没测到，别引它的 uid；它的无权限是由上面那条父子链得出的。）

实测对照（同一批命令在各上下文里跑）：

| 上下文 | 带 `7111(hdc)`？ | harmonybrew 的 hdc（3.2.0f，`~/.harmonybrew/bin/hdc`） | `/data/app/bin/hdc`（3.1.0e） | `devecocli device list` |
| --- | --- | --- | --- | --- |
| BitFun 工作区 shell（uid 20020228 这一类） | 否 | 无输出、rc=0 | 可执行，回 `[Empty]` | `No active devices.` |
| `opencode acp`（BitFun 的子进程） | 否 | 无输出、rc=0 | exec 被拒：`Permission denied`，rc=126 | `No active devices.` |
| DevEco 自带终端 / `opencode serve` 那侧（uid 20020172） | **是** | **正常回显 `127.0.0.1:42507`** | 那条路径在它这里根本不存在（`sh` 报 `inaccessible or not found`） | 列出 `HUAWEI MateBook Pro` / `127.0.0.1:42507` / `device` / `2in1` |

另外三条与"上下文"有关的事实，别归错：
- 几个上下文的 `/data/app` 是**不同的挂载视图**（列出来的内容各不相同），而 host 侧的两个上下文都没有 `el2`：
  应用沙箱 `/data/app/el2/100/base/me.moody.hv2ray/files/...` 只有走设备侧（`hdc -t 127.0.0.1:42507 shell ...`）才看得见。
  顺带一条容易混的身份问题：设备侧 `hdc ... shell id` 回的是 `uid=2000(shell)`，而同一句 `ps -ef` 里
  `me.moody.hv2ray` 是 `20020230`——**设备 shell 与应用是两个身份**。
- **回环是共享的，进程视图不是。**从 DevEco 那侧 `setsid nohup python3 -m http.server 47999 --bind 127.0.0.1 &` 起的进程，
  在它那条命令退出后仍然活着，我这侧 `curl http://127.0.0.1:47999/` 拿到了目录列表（rc=0）；但我这侧 `ps -ef` / `ps -p <pid>`
  看不到它，反过来那侧也看不到 `opencode acp`(44547) 与 `bitfun`(41502)，我这侧 `netstat`/`ss` 也列不出 4096 的监听。
  两条推论：**跨上下文连 localhost 没问题**（自建代理这条路就是靠它成立的）；**别指望用 `kill` 停对面的进程**，
  pid 只在起它的那个视图里有意义。文件系统是同一份（截图写到工作区 `.bitfun/tmp/` 两侧都能看到）。
- 判定"设备真的在"的凭据：`devecocli device view -t 127.0.0.1:42507` 回 `OS Version: API 26 (Release)`；
  `hdc -t 127.0.0.1:42507 shell id` 正常回身份串；`devecocli ui window list` 里那些窗口（`bitfun0`、`devecostudio0`、
  `hishell0`）同在 DisplayId 0。
  **但 `ui window list` 只列活着的窗口，不能拿它判断"应用在不在"**：本轮实测——设备侧 `ps -ef` 里 `me.moody.hv2ray`(58226)
  与 `me.moody.hv2ray:vpn`(58963) 都活着，**同一时刻**的 `window list` 里就是没有 `hv2ray0` 那一行。
  进程活着不等于有窗口：Ability 被销毁、进程靠 taskKeeping 或 VPN 扩展维持，这几类都会让那一行消失。
  要判断应用在不在，用设备侧那条 `hdc -t 127.0.0.1:42507 shell "ps -ef | grep me.moody"`。
  **所以：`devecocli device list` 在某个 shell 里回 `No active devices.` 不等于这台机器没有设备——先换通道确认，再下结论。**

#### 推荐做法：`tools/devshell.py`（自建代理，一个文件两用，只用 python3 标准库）

在**带 `7111(hdc)` 的那个上下文里起一个只听 127.0.0.1 的代理**，外部上下文把命令交给它执行——
比借现成的 opencode 少一层 HTTP 形状与凭据，且 fail-fast 会把"起错了地方"直接说破：

```sh
# 服务端：粘进 DevEco Studio 自带终端跑（起错地方它会自己退，rc=3）
python3 tools/devshell.py serve --port 47820 --bg     # 后台；pid/log 落 .bitfun/devshell-<port>.*
python3 tools/devshell.py serve --port 47820          # 前台；要看自检三行（id / command -v hdc / hdc list targets）就用这条

# 客户端：在 BitFun 这侧跑同一份脚本
python3 tools/devshell.py --port 47820 ping           # 先看对端是哪种上下文：原始 JSON 里的 groups 必须含 7111
python3 tools/devshell.py --port 47820 device-list    # devecocli device list
python3 tools/devshell.py --port 47820 id             # hdc -t <serial> shell id
python3 tools/devshell.py --port 47820 files          # 设备上的 <filesDir>/config-debug
python3 tools/devshell.py --port 47820 shell "ps -ef | grep hv2ray"   # 只包一层引号：管道在设备侧才展开
python3 tools/devshell.py --port 47820 start          # / stop（aa force-stop）/ window-list / screenshot / log
python3 tools/devshell.py --port 47820 run devecocli ui window list   # 任意命令，argv 形式
python3 tools/devshell.py --port 47820 shutdown       # 停代理走这条，不走 kill（跨进程视图停不到）
```

要点（都是实现里定死的规矩）：服务端 `subprocess.Popen(shell=False)`，所以**主机侧不展开管道/重定向**——
要管道就交给设备侧（`shell "a | b"`），或显式 `run sh -c '...'`；客户端把远端退出码原样透传（`run false` → rc=1），
远端超时本地退 124，`--timeout` 与协议里的 `timeout_ms` **单位都是毫秒**；serial 走 `--serial`/`HOS_DEVICE`（默认
`127.0.0.1:42507`），默认 bundle 从 `AppScope/app.json5` 读，不写死字符串；`--token`/`DEVSHELL_TOKEN` 可选，空则不校验；
`status` 只报"起过没 + /ping 答不答"，因为跨视图 `os.kill` 探不到对方起的进程（实测）。
本轮实测过的：`ping`（对端 groups 含 `7111(hdc)`）、`device-list`、`id`、`files`、`hdc list targets`、
`run echo hi`（rc=0）、`run false`（rc=1）、`--timeout 200 run sleep 2`（rc=124）、`window-list`、`screenshot`（3120x2080）、
`shutdown`（对端退出、端口收回）。没跑过的：经 `devshell.py` 的 `start` / `stop` 这一对（`aa start` 走另一条通道验过，
见下；`aa force-stop` 一直没动，怕打断设备上可能正在跑的 VPN）。

#### 兜底：`tools/ocsh.py`（借现成的 opencode serve，不用自己起进程，但要吃它的 HTTP 形状与凭据）

```sh
python3 tools/ocsh.py info            # 通道在不在：GET /api/info → {"version":"2.2.7",...}
python3 tools/ocsh.py device-list     # 换到那个上下文里，设备就列出来了
python3 tools/ocsh.py id              # hdc -t <serial> shell id
python3 tools/ocsh.py start           # hdc shell aa start -b me.moody.hv2ray -a EntryAbility
python3 tools/ocsh.py window-list     # devecocli ui window list
python3 tools/ocsh.py screenshot      # 默认写 <repo>/.bitfun/tmp/hv2ray-<时间戳>.png
python3 tools/ocsh.py log --keyword Hv2ray --tail 200 --from 15m
python3 tools/ocsh.py hdc shell "ls -l /data/app/el2/100/base/me.moody.hv2ray/files/config-debug"
python3 tools/ocsh.py shell "ls -l"   # 任意命令；这是**主机的 shell**，设备路径要上面那条 hdc 包一层
python3 tools/ocsh.py call GET /openapi.json   # 通用透传，便于试别的 /api/** 路由
```

配置只从环境或 gitignored 的 `.bitfun/oc.env` 读（`.gitignore` 里已有 `/.bitfun/`），**脚本里没有真实密码**：
`OPENCODE_BASE_URL`（默认 `http://127.0.0.1:4096`）、`OPENCODE_USER`（默认 `opencode`）、`OPENCODE_SERVER_PASSWORD`、
`HOS_DEVICE`（默认 `127.0.0.1:42507`）；默认 `cwd` 是仓库根（脚本自己解析路径），`--timeout` 默认 60000、**单位是毫秒**。

那台 serve 的 HTTP 面，几条形状上的坑（脚本已按这些实现，手工调接口时同样适用）：
- 认证是 Basic，且**用户名必须是 `opencode`**（密码对、用户名换成别的或留空就是 401 `Authentication required`）。
- 真实 API 挂在 `/api/**`，别的路径会被 SPA 吞成 `text/html`（连 200 一起吞，所以要看 content-type 才知道没这路由）；
  界面上那种 `/server/<base64>/session/<id>` 的 URL **不是** API 入口，那段 base64 解出来就是服务器自身地址。
  路由全集是 `GET /openapi.json`。
- `POST /api/shell` 的 `timeout` **单位是毫秒**：给 60 就是 60ms 后收到 Signal 15、`status` 成 `"timeout"`，
  不是"60 秒还没跑完"。
- 执行和取输出是分开的：`GET /api/shell/{id}` 给 `status`（`running`/`exited`/`timeout`/`killed`），
  输出走 `GET /api/shell/{id}/output`，返回 `{output, cursor, size, truncated}`——`truncated` 就得按 `cursor` 续取。
  `status:"exited"` 时**有时**回报 `exit` 字段（实测拿到过 `exit 3`），也有不回报的（`pkill -f 'http.server 47999'` 那次就没有）——
  拿不到就按失败回报，**绝不当成成功**（`tools/ocsh.py` 与 `tools/devshell.py` 都是这么做的）。
  远端的 stdout 与 stderr 在这一层是**同一份流**（实测 `echo` 到 `>&2` 按顺序混在里面），别指望分开拿。

通过这些通道做成过的真机操作：`hdc shell id`、`aa start`（回 `start ability successfully.`）、`ui window list`、
`ui screenshot`（3120x2080）、`config-debug/` 的 `ls -l`。
其中那条 mtime 是有意义的：冷启动之后 `groups.json` 与 `connections.json` 的 mtime 就是启动那一刻，
这是第 4 节"EntryAbility 冷启动 load 紧接 save，这一步就是老格式 → 新格式的执行点"**第一次拿到真机侧的直接观测**
（之前只是读代码链得出的结论）。反过来，对一个已经活着的进程再 `aa start` 一次，mtime 不动（隔一会儿复看仍是冷启动那个时刻），
所以这条只在**进程真的重新起**的时候成立。
**没验到的也要照实说**：`devecocli log --device ... --keyword Hv2ray --tail 20 --from 15m` 回空，
应用自身 `Logger` 的输出这一轮**未取到**（不带 `--keyword`/`--bundle-name` 并给 `--from` 时系统日志是有的），原因没追——
是"没抓到"，不是"应用没打日志"。

## 3. 目录地图

| 路径 | 职责 |
| --- | --- |
| `AppScope/app.json5` | 包名、版本、图标 |
| `build-profile.json5` | 签名、product、buildMode、模块列表（含 vendored 模块） |
| `entry/src/main/module.json5` | Ability 声明：`EntryAbility`、`EntryBackupAbility`(backup)、`VpnAbility`(vpn)、权限 |
| `entry/src/main/ets/entryability/EntryAbility.ets` | 冷启动：加载配置 → 保存 → `startBackgroundRunning`（taskKeeping + wantAgent 指向 VpnAbility） |
| `entry/src/main/ets/entrybackupability/EntryBackupAbility.ets` | 系统级备份/还原的 Ability（`BackupExtensionAbility`，声明在 `module.json5:52-63` 的 `extensionAbilities`，`type: "backup"` + `$profile:backup_config`）：`onBackup()` 调 `writeConsolidatedBackup(ConfigManager.configDirPath)`，有 fatal issue 时不写快照、反而**删掉旧的 `backup.json`**（不拿坏快照去盖还好的数据）；`onRestore(bundleVersion)` 调 `restoreSystemBackup(..., {code, name})` 并把 issues 逐条落日志。判断与处理全在 `core/backup/`，与 Settings 页的导出/导入共用同一份 |
| `entry/src/main/ets/pages/Index.ets` | Tabs 外壳：`Home` / `Configurations` / `Settings` |
| `entry/src/main/ets/pages/Home.ets` | 分组+连接列表、导航分栏（`DETAIL_ROUTE` / `GROUPS_ROUTE` 两条路由都在这里定义）、增删改与校验。每条连接的族属标记（"IPv4" / "IPv6"，文字来自 core 的既有常量，页面不再拼）：`aboutToAppear` 先 `await refreshFamilies()` 再建第一版列表——代价是冷启动对每条连接各读一次正文（只有 core 那份缓存是冷的时候），不再有"组里没重名就不花一次 I/O"这回事；取族属是全量收集 `allGroups` 的成员 id（**不**按搜索关键字过滤：过滤只影响显示，不该决定这条连接要不要取值），`ConfigManager.ensureFamilies(ids)` 只把 core 那份进程内缓存取到最新（返回 `void`）；**"哪些行旧了"由界面判定**：遍历 `connectionRowCache`，把 `row.family !== ConfigManager.familyOf(connId)` 的那几条丢掉再走一遍 `refreshGroupRows`（行缓存还空的时候等于只填缓存）。这条判定不能挪给 core：它写正文时在 `notifyChanged()` **之前**就已经把缓存更新到新值了，看不见界面上显示的还是旧值——按它回报的差分走，"编辑连接换 IP"和"订阅按身份复用同一个 id 换 IP"这两条最常见的情形都不会重画。族属是连接自身的属性，不依赖"显示在哪一组"，所以原先那层 组 id → 连接 id → 文字 的两层 Map、按组取、攒齐后一次性差分提交——全都没有存在理由（被两个组引用的连接本来就共用同一个行实例）。行实例上的 `family` 是 **readonly**，构造时读 `ConfigManager.familyOf`（同步、只查缓存）。`configListener` 先 `refreshGroupRows()` 再 `void this.refreshFamilies()`；`refreshGroupRows` **不**触发取族属：搜索框每个按键都会重算派生视图，那种改动不影响族属。**坑（实测）**：已经建好的行不会重新求值它传给 `HdsListItem` 的参数对象——挂 `@Trace`、换 `Repeat` 键值、宿主 `@Local`→`@Param` 三条路都不会让那一行的 build 再跑，只有"换新实例 + 换键值"重画，所以内层 `Repeat` 的 `.key()` 在 connId 之后接上了 `family`（见第 8 节最后一条） |
| `entry/src/main/ets/pages/components/` | Home 的拆分件：`HomeDetail`（选中连接的详情、启停入口与失败弹窗）、`HomeListRow`（一行连接：`@Param endpointFamily` 是那行族属标记，有值时走 HDS 的 `textItem.secondaryText` 并且**不设** `cardHeight`（让 HDS 按两行规格算），那份单独的 `TextModifier` 把它压到 12fp、用语义色 `ohos_id_color_text_tertiary` 淡一档）、`HomeEditSheet`、`HomeGroupsPage`（分组管理页：组的增删改查与订阅，含手动"更新订阅"）、`HomeCommon`（列表派生视图与行尺寸；`HomeConnectionRow.family` 是 readonly 而不是 `@Trace`，连接行的 `.key()` 把 family 接在 connId 后面，例外写在类注释上） |
| `entry/src/main/ets/pages/Settings.ets` | WireGuard 参数、备份与还原入口 |
| `entry/src/main/ets/pages/Configurations.ets` | 订阅页：取正文 → 看一眼 → 导进来。它只调 `core/subscription/` 与 `ConfigManager`，自己不再解正文（原先那段 base64 嗅探与逐行分派都在页面里，用例跑不到） |
| `entry/src/main/ets/pages/FilterListDemo.ets` | vendored `module_filter_list` 的 demo，不属于主功能 |
| `entry/src/main/ets/pages/PageCommon.ets` | 页面共用件（界面侧的派生状态与格式化，不含业务决策）：`GlobalStat`（`GuiStatObject` 单例，`@ObservedV2` + 一堆 `@Trace`，构造时 `CommonEventUtils.subscribeStatsEvent` 把 `Stat` 写成速率 + 累加总量，`rxRateString`/`txRateString` 走 `prettyPrintBytes`）、`GlobalKernelStatus`（同样自订阅，只存 `KernelEventType`）、`textOfResource`（`$r` 拼不上变量时才用它，取不到返回空串）、`formatEpochMs`（时间戳 → 可排序、不依赖区域的短文本；≤0 返回空串）、`kernelStatusColor` / `kernelStatusLabel` |
| `entry/src/main/ets/core/common/` | `ISerializable.ets`：抽象基类，`Serialize()` / `Fill()` 各包一个抽象的 `doSerialize()` / `doFill()`，构造收一个 `className` 只为 `DEBUG_SERDE` 那对日志（默认 `false`）。`SerializableTypes.ts`：`Ctor` / `AbstractCtor` 与 `extendsBase()`（按原型链判"是不是 ISerializable 的子类"）。`ConfigModel` 的 `GroupsRecordRoot` / `ConnectionsIndexRoot`、`Connection`、`ConfigMetadata`、`WgSettings` 都是它的子类，`parseRecordText` 靠 `extendsBase` 决定走 `new + Fill` 还是直接 `JSON.parse`——所以 `ISerializable` 会把 `utils/Logging`（→ hilog）带进这些类，第 2 节"ConfigModel 保留 Logger"那条说的就是这条路。`SerializableTypes.ts` **必须留 `.ts`**：构造签名、`any`、类型谓词、交叉类型各撞 `arkts-no-ctor-signatures-funcs`（1:23、2:31）/ `arkts-no-any-unknown`（1:37、2:54）/ `arkts-no-is`（7:4）/ `arkts-no-intersection-types`（7:25）——本轮把它临时改名成 `.ets` 跑了一次 `devecocli build`，报错就是这六处，改回原名后 md5 一致。两份文件都是 tracked |
| `entry/src/main/ets/core/config/ConfigModel.ets` | 配置的**全部决策与记录格式**，纯：`@ObservedV2` 的活状态（groups / connections / wgSettings）+ 组的 `planCreateGroup`/`planRenameGroup`/`planRemoveGroup`/`planSetGroupSubscription` + 连接的 `planImport`/`planRename`/`planMove`/`planRemove`/`planUpdateContent`/`planAddConnection`（返回要写的 `{path, content}` 与要删的相对路径）+ `ingestRecords(groupsText, settingsText, connectionsText)`（三个入参都是摊平的文件正文，读不到传 `undefined`；含订阅槽的归一化；连接索引按 §0.3 那条规则合并——`connections.json` 为准，groups.json 里 legacy 段只补前者没有的 id，两份解析彼此独立，坏一份不带崩另一份）+ `parseRecordText`/`renderRecordText`/`endpointKeyOf`/`identityKeyOf`（认同一条连接用的是后者：端点 + uuid/password）+ 连接的**族属判定**（端点 → `IPv4` / `IPv6`：只有字面量 IP 才算，域名和读不出的写法是空串 = 界面上不显示标记；那两串标记文字就是这一层的常量，页面不再拼）。原先那套"按组找重名、同族属不止一条就分级带上地址/端口"的判定已删——族属是连接自身的属性，不需要按组比较。描述磁盘形状的是两个记录类：`GroupsRecordRoot`（`doSerialize` **只写 `groups`**；`doFill` 仍读那段 legacy `connections`，但必须容忍它缺失或不是数组——那里一抛，`parseRecordText` 就把它吞成"整份 groups.json 读不出"，`seedDefaultGroups` 补两个空组，而 `EntryAbility` 紧接着的 `saveConfigurations()` 把空配置写回磁盘，用户的分组在第二次启动时全没、正文全成孤儿）和 `ConnectionsIndexRoot`（connections.json 的顶层）。要重写索引的 plan 都从 `renderIndexRecords()` 取（顺序就是 `connections.json` → `groups.json`），连带正文的用 `appendIndexRecords()` 接在后面——这些点（tag 那支之后是 **10 处**：`ConfigModel.ets:641,672,689,716,754,852,877,896,914,934`，再加上 `ConfigManager.saveConfigurations`）漏一处就是"索引与组不同批写"，真机上只表现成"下次启动少了几条连接"，很难归因。**原来写在这儿的"`planUpdateContent` 是唯一的例外：它只改正文，索引里没有它的份"已经不成立**（tag 那支 WIP 改的）：派生 tag 就存在 `connections.json` 的条目上，正文一换它就是旧的，所以 `planUpdateContent`（`ConfigModel.ets:926-936`）现在也 `appendIndexRecords`，写的是 正文 → `connections.json` → `groups.json` 三份；钉那条旧例外的用例 `plans_only_the_connection_file_for_a_content_update` **已删除**，接替它的是 `refreshes_derived_tags_on_a_content_update_and_writes_the_indexes_with_them`。派生 tag 的注册表在 `DERIVED_TAG_SOURCES:375` / `derivedTagsOf:386`，刷新点只有 `applyContentTags:961` 一处（`planImport` / `planUpdateContent` / `insertConnection` 三条路径都经它），词汇与归一化在 `ConnectionTags.ts`（§0.3 第四个现场）；`endpointFamilyOf` 在这一版是"族属标记的最后一层"，注释说界面改读索引上的 tag——**那一半还没发生**，`pages/` 里现在 grep 不到 `tags`。id 由构造注入，用例给确定序列；**时间戳由调用方传**（`planImport` 的 `importedAt`），model 自己不取时钟。用例在 `entry/src/ohosTest/ets/test/ConfigModel.test.ets` |
| `entry/src/main/ets/core/config/ConfigManager.ets` | 唯一碰 `fs`/`application`/`BuildProfile` 的**文件读写后端** + 单例 + 变更通知：定路径、读正文交给 model、把 model 的写计划落盘（先删后写，顺序照 writes 数组，也就是 `renderIndexRecords()` 那一份）。`loadConfigurations()` 读**三份**（`groups.json` / `settings.json` / `connections.json`；最后那份读不到就交 `undefined`，由 model 回退——老配置就是没有这个文件，**不是错误**），`saveConfigurations()` 写**两份索引**（`connections.json` 在前）——EntryAbility 冷启动 load 之后紧接着就是它，所以**这一步就是老格式 → 新格式的执行点**，没有独立的迁移器。返回值布尔一律表示"落盘是否成功"而不是"内存改没改"；`createGroup`/`importConnections`/`renameGroup`/`removeGroup`/`setGroupSubscription` 都是 `plan → applyChanges → notifyChanged` 的同一形状；连接的族属标记走一份**进程内缓存**：`familyOf(connId)` 同步查表（空串 = 不显示），`ensureFamilies(connIds)` 读正文把缓存取到最新，返回 `void`——**只保证取值**，"哪些行要重画"由界面拿自己显示的旧值比对出来（它不能回报：写正文的几条路径会先更新缓存再 `notifyChanged()`）。代价与旧的"按组找重名再只读涉及到的那几条正文"不同：**冷启动是每条连接一次读盘**，"组里没重名就一次 I/O 都不花"已经不成立，之后才是查表；`Date.now()` 在这里取 |
| `entry/src/main/ets/core/config/ConfigRecords.ets` | `IGroup`（就是 groups.json 里 `groups` 数组的元素）+ `IGroupSubscription` + `readGroupSubscription`（配置读盘与备份快照共用的判定）+ 兜底组 id 常量 + `IImportedConnection` / `IImportSummary`。它属于"纯"那一层的意思是**这一份不 import `fs` / `hilog` / `application` / `util` / `http` / native**（否则 `ConfigModel` 一 import 它就把文件系统拖进来）；后缀本身不是判据——它原先正是为了这条界线放 `.ts`，`336501c` 把它转成 `.ets`，因为这份文件过得了 ArkTS 编译闸门 |
| `entry/src/main/ets/core/config/Connection.ets` | **connections.json**（连接索引）那份文件的活状态类：`@ObservedV2`，字段是 `id` / `@Trace name` / `tags` / `metadata`（正文不在这里，在 `connections/<id>.json`）。`tags` 是 tag 那支 WIP 加的：必填、默认空数组，`doFill` 一律过 `readTags` → `ConnectionTags.normalizeTags`（`:45`），`doSerialize` **始终以数组落盘**、没有 tag 也写 `"tags": []`，字段顺序就是文件里的顺序（`:52-56`）——这份索引因此始终自描述。归一化丢掉的那几条（重复 type、空值）由这里的 `doFill` 落日志，纯层的 `ConnectionTags.ts` 按约定不写。它**不再**是 groups.json 的一半——groups.json 从这一版起只剩分组，读到的 legacy 索引也经 `ConnectionsIndexRoot`/`GroupsRecordRoot` 造出这个类的实例。`ConfigModel.insertConnection` 与 `ingestRecords` 造的、`connections` Map 存的、Home 的行缓存按 id 复用的都是同一个实例——所以改名之类的写法是**改实例的 `@Trace`**，不是换新对象（换新对象才重画，见第 8 节那条坑） |
| `entry/src/main/ets/core/config/ConfigMetadata.ets` | `Connection.metadata` 的可序列化包装：内部是 `Map`，`doSerialize` 时非字符串值丢掉并报错、`ValidMetaDataKey` 之外的 key **照样保留**只警告（磁盘上的未知字段不能在读回时消失）。合法 key 目前只有 `'protocol'`，那份白名单在 `ConfigMetadataTypes.ts` |
| `entry/src/main/ets/core/config/ConfigCommon.ets` | 只剩 `readFullFile` / `writeTextFile` 两个搬字节的函数（解析与渲染归 `ConfigModel`） |
| `entry/src/main/ets/core/config/ConfigTags.ets` | **内核配置里**的出站/入站 tag（`PROXY_OUTBOUND_TAG` / `DIRECT_OUTBOUND_TAG` / `WG_OUTBOUND_TAG` / `API_*` / `TUN_INBOUND_TAG` / `HTTP_INBOUND_TAG`）、stats 端口、geo 文件路径的单一来源。路由规则按 tag 指向出站，**这些值必须同源**：改一处没改另一处就是静默的路由错误（`'outbound'` 一度散在 6 处）。它原来叫 `ConfigTags.ts`，`336501c` 转成 `.ets`。**别和 `ConnectionTags.ts` 混**——那一份是打在连接索引上的 `{type, value}` 标记，两边没有交集（`TAG_TYPE_PROTOCOL` 与这里的出站 tag 也不是同一个东西，`Protocol` tag 存的是正文主出站的协议名） |
| `entry/src/main/ets/core/config/Generation.ets` | `ConfigurationBuilder`：在持久化配置上追加 stats API、TUN inbound、direct outbound、rules、WireGuard。**纯**（不 import `hilog`/`fs`）：跳过了什么一律进 `builder.notes`，由调用方落日志 |
| `entry/src/main/ets/core/config/WgParams.ets` | `IWgParams`（WireGuard 出站的参数形状）+ `parseCidr`。持久化类 `WgSettings.ets` 里的 `WireGuardSettings` implements 它；生成配置的一侧只认这个接口，这样 `Generation` 不会被 `ISerializable → hilog` 拖住。原 `WgParams.ts`，`336501c` 转的 |
| `entry/src/main/ets/core/config/ConfigDefs.ts` | 内核配置的 JSON 基元类型（`JsonBasicValue` / `JsonObject` / `JsonValue`）。**留 `.ts`**：`JsonObject` 是索引签名类，转 `.ets` 直接撞 `arkts-no-indexed-signatures`（实测 `ConfigDefs.ets:5:5`，原文在 `.bitfun/tmp/config-ets-errors.txt`） |
| `entry/src/main/ets/core/config/Config.ts` | 内核配置的类与 init 形状（inbound / outbound / router / transport…），无 UI、无系统 API。**留 `.ts`**。本轮把文件临时改名成 `Config.ets` 跑了一次 `devecocli build`：BUILD FAILED，error 级 46 条——`arkts-no-untyped-obj-literals`(17)、`arkts-no-obj-literals-as-types`(13，如 8:34、28:27、58:32、81:28)、`arkts-no-utility-types`(13，就是构造函数那些 `init?: Partial<XxxInit>`，19:24、46:24、71:24、96:24)、`arkts-no-noninferrable-arr-literals`(2)；另有 26 条 `arkts-no-definite-assignment` 以 WARN 形式出现（每一处 `xxx!: T` 字段：`Config.ts:15-17,38,41-43,66-68,90-92,113-114,130-131…`）。改回 `.ts` 后 md5 与改动前一致 |
| `entry/src/main/ets/core/config/ConfigMetadataTypes.ts` | `ValidMetaDataKey`（`'protocol'` 那份白名单）与 `MetaDataKey`。**留 `.ts`**：`as const` 撞 `arkts-no-as-const`（1:46）、`(typeof ValidMetaDataKey)[number]` 撞 `arkts-no-aliases-by-index`（2:27）与 `arkts-no-type-query`（2:28）——本轮临时改名跑 build 复现 |
| `entry/src/main/ets/core/config/ConnectionTags.ts` | **连接** tag 的词汇与数据规则（`IConnectionTag`、`TAG_TYPE_*`、`TAG_VALUE_DOMAIN`、`TAG_TYPE_ORDER`、`MULTI_VALUE_TAG_TYPES`、`DERIVED_TAG_TYPES`、`isDerivedTagType`、`normalizeTags` / `mergeTags` / `manualTagsOf`、`IDerivedTagSource`）。它是纯层：不 import 系统 API，也不 import `Logger`——归一化丢了几条由 `Connection.ets` 的 `readTags` 出声。**派生取值不在这里**（`DERIVED_TAG_SOURCES` / `derivedTagsOf` 在 `ConfigModel.ets`，见 §0.3 第四个现场）。它是 tag 那支**未提交**的 WIP（`git status` 里是 `??`）。后缀别"顺手统一"：本轮实测把它改名成 `.ets` 之后 `devecocli build` 失败，错在它的使用方——`ConfigModel.ets:375-377` 那两条由 `IDerivedTagSource` 定型的字面量撞上 `arkts-no-untyped-obj-literals` / `arkts-no-noninferrable-arr-literals`（详见 §5 最后那条）。转不转是这支改动要一起决定的事，本包没动它（改回原名后 md5 一致） |
| `entry/src/main/ets/core/config/WgSettings.ets` | `WireGuardSettings`：`extends ISerializable implements IWgParams`，就是 `settings.json` 那一份的活状态类（`privateKey` / `peerPublicKey` / `peerEndpoint` / `localIp` / `mtu: 1420` / `keepaliveInterval: 25` / `routes: string[]`）。字段默认空值是**刻意的**——个人的 WG 私钥/端点/地址不进源码（第 6 节），真值在 Settings 页填。因为它经 `ISerializable` 带进 hilog，`Generation` 侧只认 `WgParams.ets` 那个接口。它的读写在 `ConfigManager`（`wireGuard` / `saveWireGuardSettings()`，那条"只有写成功才推进内存"的时序） |
| `entry/src/main/ets/core/vpnlaunch/LaunchModel.ets` | 启动内核的**全部决策**，纯逻辑：`LaunchMode`（FullVpn / WgOnly）、`TUN_FD_PLACEHOLDER`、`LAUNCH_PAYLOAD_PARAM`（want 里放载荷的那个键，写侧 `VpnLauncher` 读侧 `VpnAbility`）、`VPN_ABILITY_NAME`（起停、wantAgent 与 module.json5 同一处来源）、`ILaunchPayload`、`parseLaunchPayload()`（读回载荷并挡住空配置）、`LaunchFailure`、`assemble()`。用例在 `entry/src/ohosTest/ets/test/LaunchPlan.test.ets` |
| `entry/src/main/ets/core/vpnlaunch/VpnLauncher.ets` | 起停内核的唯一副作用点：读连接文件、清 `access.log`/`error.log`、组 `Want`、调 `vpnExtension`、重启的 500ms 时序。`start()` 只返回 `LaunchFailure`，弹窗归界面 |
| `entry/src/main/ets/core/backup/` | 备份/还原格式与决策（`BackupModel.ets` 纯逻辑 + `BackupStore.ets` 唯一落盘点），细节见其 `README.md`。这一层还持有**配置文件名的唯一词汇**（`GROUPS_FILE` / `CONNECTIONS_INDEX_FILE` / `SETTINGS_FILE` / `CONNECTIONS_DIR` / `connectionConfigPath`）——注意 `connections.json`（顶层索引）与 `connections/`（正文目录）只差一个字符，`connectionIdOfConfigPath` 的前缀判定带斜杠所以不会混，改任一个都要确认另一个的判定还成立。索引拆分在这一层的三处落点：`parseSnapshotParts(groupsRaw, connectionsRaw | undefined, issues)` 的合并规则（本体在 `indexSourcesOf()`，与 `ConfigModel.ingestRecords` 同一条）、`renderBackupConfigFiles` 写**四份**（`settings.json` 最前，因为谁也不引用它；然后正文 → `connections.json` → `groups.json`）、`BackupStore.listConfigFiles` 的顶层白名单（漏了就是"备份里没有索引、还原后连接全成孤儿"）。`BACKUP_FORMAT_VERSION` **仍然没升**，但两次的原因要分开说：索引拆分那次是信封 `snapshot` 的字段一个字没变，变的只是它在磁盘上摊成几个文件；tag 那支（未提交的 WIP）给 `snapshot.connections[]` 的条目**加了 `tags` 这一个字段**（`IBackupConnection.tags`，`BackupModel.ets:68-76`；读回来在 `:344-350` 调 `readConnectionTags`，定义 `:411`），按 README 那条"加字段不升版本、只有结构本身变了才升"处理——实测 `BackupModel.ets:23-25` 写出的仍是 1、接受区间 `[1,1]`。备份层不归一化 tag，但 `parseSnapshotParts` **必须显式读**它，不读的就是"还原后 tag 全没"（与组上那个 `subscription` 槽同一条坑，README 的字段表已同步） |
| `entry/src/main/ets/core/sharelink/` | 分享链接导入：`ShareLinkIO.ets`（这一层的**类型与构造器**：`IShareLinkConnection`、三态结果 `IShareLinkDecodeResult`（`ok`/`reason`/`connections`/`notes`/`groupName`，三态必须分得开否则 UI 只能显示"导入失败"）、`rejectLink`/`acceptLink`/`acceptLinks`，以及注入点 `IBase64Codec` 与导入器接口 `IShareLinkImporter`。**它不是内部文件**：`SubscriptionModel.ets` 也 import `IBase64Codec` + `IShareLinkDecodeResult`，改它就是同时改两层），`LinkParsing.ets`（纯：分派判定 + 参数表 + **唯一的 jsonv5 映射** + 命名/端点/白名单公共函数）、各协议解析器 `VMess`/`VMessUrl`/`VLESS`/`Shadowsocks`/`SocksHttp`/`SSD`、`ShareLinkRegistry.ets`（注册表与三态分派）、`ShareLinkSupport.ets`（唯一碰 `util`/`hilog` 的边界，base64 由 `IBase64Codec` 注入） |
| `entry/src/main/ets/core/subscription/` | 组的订阅。**两层，切法和 sharelink 一样**：`SubscriptionModel.ets` 纯——正文按哪种形状解（含 `://` 走明文逐行、否则先 base64）、跳过空行/注释、`https://` 行给一句人话、按 `groupName` 分桶、产出 `connectionRecordOf(outbound)` 那份"主出站 + 空路由骨架"的正文；base64 与"一行链接怎么解"都是注入的（`IBase64Codec` + `ShareLinkLineDecoder`），所以用例不建 context。`SubscriptionFetcher.ets` 是唯一碰 `@kit.NetworkKit` 的点，失败只返回 undefined，文案归界面。没有独立文件：订阅地址与上次时间就在 `groups.json` 的组记录里。用例在 `entry/src/ohosTest/ets/test/SubscriptionModel.test.ets` |
| `entry/src/main/ets/vpn/VpnAbility.ets` | `VpnExtensionAbility`：建 TUN、替换 fd、起停内核、发内核事件 |
| `entry/src/main/ets/vpn/VCoreManager.ets` | `libnative.so` 的 ArkTS 包装——**是它 import native，所以这一层用例进不去**（`VpnAbility.ets:5` 也直接 import，见第 0 节第 2 条）；错误串拆段后广播，拆段的规则在 `vpn/KernelFault.ets`（那一份不 import 系统 API 与 native，也正因如此这段判定有 `RuntimeSupport.test.ets` 兜） |
| `entry/src/main/ets/vpn/KernelFault.ets` | 内核错误串按 `>` 拆段、去空白、丢空段，保证广播出去的一定是 `string[]`（Home 页对空数组已经有兜底文案，不再是空白对话框——见第 4 节那条）。原 `KernelFault.ts`，`336501c` 转的：它过得了 ArkTS 编译闸门，转了以后 lint 与编译都兜得到。用例在 `entry/src/ohosTest/ets/test/RuntimeSupport.test.ets` |
| `entry/src/ohosTest/ets/testrunner/OpenHarmonyTestRunner.ts` | 设备侧跑用例的 test runner（`@ohos.application.testRunner` 的实现）：`onRun()` 给 `TestAbility` 注册 AbilityMonitor，再用 `executeShellCommand('aa start -b <bundle> -a TestAbility -m <module>')` 起它——注释写明走 shell 是因为屏幕未解锁时能拿到明确的失败并 `finishTest`，用例串则由 `ets/testability/TestAbility.ets:8,17` 交给 Hypium。**它是 `.ts` 且不要"顺手改名"**：`hdc shell aa test ... -s unittest OpenHarmonyTestRunner` 里那个类名是**按字符串**传给设备的，改后缀/改名不会报错，只会让真机那条命令找不到 runner；`src/ohosTest/**` 又在 lint 的 `ignore` 里（第 2 节），所以它连 lint 都到不了——唯一的闸门是 `devecocli build --modules entry@ohosTest` |
| `entry/src/main/ets/utils/Common.ets` | 跨层共用的枚举与类型：`KernelEventType`（Starting/Started/Crashed/Stopped）、`KernelEvent`（`message: string[]`，就是 `KernelFault.splitKernelFault` 出来的那份）、`Stat`（**native 统计事件 payload 的第二份定义**，第一份是 `cpp/types/libnative/Index.d.ts` 的 `Statistics`，字段同名、没有编译期约束——第 0 节第 2 条）、`Constants`（两个进程内事件名）、`Utils.base64Decode`（`@kit.ArkTS` 的 `util.Base64Helper` + `StringDecoder`）——实测**没有调用点**（`grep -rn base64Decode entry/src` 只回它自己的定义），真正在用的是 `core/sharelink/ShareLinkSupport.ets` 的 `ArkTsBase64Codec`，那段自己补 padding、自己转 base64url，两者不是同一条码，别改一个当两个。`Utils.isUnsignedDecimal` **有调用点**（`pages/Home.ets:416` 与 `pages/Settings.ets:68` 的端口/数值校验，用例在 `RuntimeSupport.test.ets`）；另注意 `core/config/WgParams.ets:23` 有一份同名的 private 副本，那一层不能 import 这里所以各留一份。带 `@kit.ArkTS`，所以它不进纯层 |
| `entry/src/main/ets/utils/Logging.ets` | 统一日志入口 `Logger.Info/Warn/Error` + 组件级 TAG |
| `entry/src/main/ets/utils/CommonEventUtils.ets` | 进程内事件总线（内核状态、统计速率） |
| `entry/src/main/cpp/` | `src/entry.cpp`（NAPI 注册）、`src/VCoreManager.cpp`、`include/`、`core/`（预编译产物）、`types/libnative/` |
| `3rdparty/module_filter_list/` | vendored 本地 HAR 模块（**tracked**，`git ls-files 3rdparty` 有 27 个文件），自带 README/CHANGELOG/tests |
| `docs/` | 设计笔记与对照（实测 `ls docs` 是 7 份：`qv2ray-group-subscription.md`、`qv2ray-groups.md`、`qv2ray-sharelink.md`、`qv2ray-ui-notes.md`、`v2fly-config-v4-vs-v5.md`、`group-management-diagrams.html`、`plan-connection-index-and-tags.md`）。**整个目录未跟踪**：`git ls-files docs` 为空，`git status` 回 `?? docs/`；`.gitignore` 只忽略 `/docs/qv2ray-*.md` 与 `/docs/v2fly-config-v4-vs-v5.md`，剩下那两份是没 ignore 也没 add。所以**新克隆读不到这里任何一份**——第 4 节那处引用（"对照 `docs/qv2ray-group-subscription.md`"）在别的机器上只是一个文件名，不是可打开的资料。`.gitignore` 未改 |
| `tools/` | 仓库里用的辅助脚本（不参与构建，只用 python3 标准库）；**目前同样未跟踪**：`git ls-files tools` 为空，`git status` 回 `?? tools/`，`.gitignore` 里没有 `tools`——换机器/新克隆就没有这两个文件，别把流程写在它们身上当共同前提。两个都是"够到真机"的通道，机制是补充组 `7111(hdc)`，见第 2 节末尾：`tools/devshell.py` 是**推荐**的那个——一个文件两用，`serve` 起在 DevEco Studio 自带终端里只听 127.0.0.1（一行 JSON 的 `/ping`、`/run`、`/shutdown`；`Popen(shell=False)`，不做二次解析），其余子命令是客户端并把远端退出码原样透传；`tools/ocsh.py` 是**兜底**——借现成的 `opencode serve`（`127.0.0.1:4096`）的 `/api/shell`，不用自己起进程，但要吃它的 HTTP 形状与凭据（凭据只来自环境或 gitignored 的 `.bitfun/oc.env`，脚本里没有真实密码） |

## 4. 关键流程（改之前先顺着走一遍）

### 启动 VPN
`pages/components/HomeDetail.ets` 的启动按钮
→ `VpnLauncher.start(connId, LaunchMode, isRestarting)`（`core/vpnlaunch/VpnLauncher.ets`）
→ `ConfigManager.loadConnectionFromFile()` → `LaunchModel.assemble(root, ConfigManager.wireGuard, mode)`
→ `ConfigurationBuilder`（`addStatsApi` / `addHttpInbound` / `addTunInbound(TUN_FD_PLACEHOLDER)` /
`addFreedomOutbound(mode === WgOnly)` / `addRules` / `addWireguard`）→ `JSON.stringify`
→ 作为 `want.parameters['params']`（`ILaunchPayload`：`statsPort: 18888`、`directTag: 'direct'`、`proxyTag: 'outbound'`）
→ `vpnExtension.startVpnExtensionAbility()`
→ `VpnAbility.doCreateVpn()` 建 TUN，把 `TUN_FD_PLACEHOLDER` 替换成 `fd:<n>`
→ `VCoreManager.StartVCore()` → `native.startVCore()`。

要点：
- 界面只剩按钮和弹窗：`VpnLauncher.start()` 用 `LaunchFailure` 说明缺了什么，`HomeDetail` 按它选
  `err_no_connection_selected` / `err_config_unreadable`。生成规则、want 参数、停止与重启的 500ms
  延时都在 `core/vpnlaunch/`，改这些不用碰组件——这条链仍然只有真机能验到底（第 7.6），
  但装配的决策部分有 `entry/src/ohosTest/ets/test/LaunchPlan.test.ets` 兜着。
- `TUN_FD_PLACEHOLDER`（值就是 `<<FDXXX>>`）由 `LaunchModel.ets` 定义，`VpnLauncher` 把它写进配置，
  `VpnAbility.ets` 替换成 `fd:<n>`：三处同源。之前这个字面量在写入方和替换方各写了一遍。
- 装配步骤的顺序不能重排：`addStatsApi` 与 `addWireguard` 往 `router.rule` 头部 `unshift`，
  `addRules` 的两条 geo 直连规则在尾部 `push`——规则顺序就是匹配优先级。
- `VpnAbility` 可能被系统按 wantAgent 重新拉起，`want.parameters` 是空的；空配置必须直接报错，不能交给内核
  （内核只会回 `infra/conf/v5cfg: unable to load json > EOF`）。这条判定在 `LaunchModel.parseLaunchPayload()`：
  载荷的**键**（`LAUNCH_PAYLOAD_PARAM`）与"config 为空就不算有配置"的读法，写侧 `VpnLauncher` 与读侧
  `VpnAbility` 共用同一份——以前 `'params'` 两边各写一遍字面量，改一处就是"参数读不到"，而那只真机能发现。
  `VPN_ABILITY_NAME` 同理（起停两处 + EntryAbility 的 wantAgent + module.json5）。
- 内核错误通过 `KernelEventType.Crashed` 事件传给 Home 页弹窗，**每个 Crashed 事件对应一个弹窗**（这半句仍然成立：
  `subscribeKernelEvent` 的回调里一个 Crashed 就是一次 `showDialog`）。**"发空 message 会有一个空白对话框"已经不是现状了**：
  监听进来先 `await VpnLauncher.stop()`（`pages/Home.ets:93-94`），再把 `message` 里长度为 0 的段滤掉拼成正文，
  **一段都没有时用 `$r('app.string.err_kernel_start_failed')` 顶上**（`Home.ets:97-102`），所以弹的一定有内容。
  这是 commit `001ce40 show the kernel start failure instead of an empty dialog`（同时加了 base 与 zh_CN 两份
  `err_kernel_start_failed`）改掉的；`splitKernelFault` 丢空段那一步仍然照旧，钉它的用例是
  `entry/src/ohosTest/ets/test/RuntimeSupport.test.ets`。
  失败路径上**不要补发多余的 Crashed 事件**：多发一个就是多弹一个框（`VpnAbility` 里那条注释还指着这件事）。
- `ConfigurationBuilder.notes`（WG 未配置、CIDR 非法、取值被折叠）只由 `VpnLauncher` 落日志，
  不进 UI——`Generation` 已经不写日志了，保持纯就是为了让这层决策和它的用例都不碰设备状态。

### 配置持久化
`ConfigModel`（活状态与决策）+ `ConfigManager`（单例与文件读写后端）合起来持有 `<filesDir>/config/`
（**debug 构建是 `config-debug/`**，由 `ConfigManager.ets` 里的 `CONFIG_FILES_PATH_PREFIX = DEBUG ? ...` 决定）。
路径的相对部分只来自 `BackupModel` 的 `GROUPS_FILE` / `CONNECTIONS_INDEX_FILE` / `SETTINGS_FILE` /
`connectionConfigPath`——`ConfigModel` 生成它们，`ConfigManager` 只拼到绝对路径（原先两边各拼了一遍
`connections/<id>.json`）：

```
groups.json                # 只有分组（含该组的 subscription 槽）；读侧仍认那段 legacy connections
connections.json           # 连接索引（id / name / tags / metadata）——从 groups.json 拆出来的那一份
settings.json              # WireGuard 参数
connections/<connId>.json  # 每个连接一份完整内核配置
backup.json                # 备份模块写的自描述快照
```

引用链是 `groups.json`（组的 `connections` 是 id）→ `connections.json`（索引）→ `connections/<id>.json`（正文），
所以**写序固定**：`connections/<id>.json` → `connections.json` → `groups.json`——引用方永远最后写
（这是既有那条"索引写成功时它指向的正文已经在磁盘上"的延长），唯一定义处是 `ConfigModel.renderIndexRecords()`。
读侧是**双读单写**：`connections.json` 为准，groups.json 里那段 legacy 只补前者没有的 id，两份解析彼此独立；
`ConfigManager.saveConfigurations()` 从此写两份索引，而 EntryAbility 冷启动是 load 紧接 save——
**这一步就是迁移的执行点**，没有独立的迁移器，读侧的回退通道本身就是迁移通道。
`connections.json` 不存在不是错误（老配置本来就没有），坏 JSON 也只影响它自己，绝不能把 groups.json 一起废掉。
tag 那支（未提交的 WIP）改变了一件事：**索引不再只是"名字与 id 的清单"，它带着从正文派生出来的 `tags`**。
所以"只改正文就够了"这类想法在这份文件上不成立——派生标记必须与算出它的那份正文同批落盘，
这就是 `planUpdateContent` 现在也走 `appendIndexRecords()` 的原因（§3 的 ConfigModel 那行写全了）。

界面靠 `ConfigManager.onChanged(listener)` 刷新；`reloadConfigurations()` 会把磁盘内容推进内存。
两条时序别混：`loadConfigurations()` 不通知、`reloadConfigurations()` 通知；`saveWireGuardSettings()`
只在写成功后才推进内存（失败要留着旧值），所以渲染用的是传进来的那份而不是当前值。
批量导入是"每组一次性读出正文 → `planImport` 匹配 → 一次写盘"（N 条连接只写一份正文各一次 +
`connections.json` 与 `groups.json` 各一份），匹配只看内存里的
`planned`（读出的正文 + 本次已计划正文），结果与写的调度无关——见第 8 节。

### 组与订阅
组的增删改查与订阅只有一个入口：`pages/components/HomeGroupsPage.ets`。它在 Home 的 `Navigation` 里，
和连接详情页同级（`GROUPS_ROUTE` 与 `DETAIL_ROUTE` 都定义在 `Home.ets`，路由分发在 `detailPageMap`）。
两条路进同一页：组头的 `…` 菜单 → 管理；右下角加号 → 直接进"新建分组"的表单。

改组名、改订阅、删组都不碰连接正文，但会重写**两份索引**（`connections.json` 然后 `groups.json`，见上一节的
写序）——组那一半的内容确实变了，索引那一半没变也照样带上：两份必须同批写，否则下次读到的就是半迁移状态。
删组会连带删 `connections/<id>.json`，但**只删最后一个引用
就在本组的连接**——引用数是当场遍历 `groups` 推出来的，不落计数器（Qv2ray 存了 `__qvConnectionRefCount`，
订阅更新时直接改列表不动它，于是计数会漂、坏数据要等下次启动才回收）。兜底组 `default` / `subscription`
不给删：`seedDefaultGroups` 会把它们补回来，界面按 `ConfigRecords` 里的两个常量先把菜单项藏掉，
`planRemoveGroup` 再兜一层。

手动更新订阅这条链：
`ConfigManager.setGroupSubscription`（存地址）→ 点"更新订阅"→ `fetchSubscriptionBody(address)`
（唯一碰 `@kit.NetworkKit` 的地方）→ `parseSubscriptionBody(body, codec, decodeShareLink)` →
`ConfigManager.importConnections(entries, groupId)` → 复用既有的 `planImport`（两趟：先在全批上做身份键匹配——端点 +
uuid/password，再轮到名字；名字这一级的复用是**本批一次性**的，同名的 IPv4/IPv6 两条各留一条，不会互相覆盖）→
`ConfigModel` 在该组带订阅地址时把 `subscription.updatedAt` 推进到传进来的 `importedAt`。
要点：
- **抓取失败不写任何东西**，尤其不动 `updatedAt`——"上次成功更新于"必须是事实。
- 时间戳由调用方给（界面上是 `Date.now()`），`ConfigModel` 自己不取时钟；否则每个用例都要依赖运行时刻。
- 正文不单独存：磁盘上只有解码后的连接配置，下次更新是覆盖写；`ConnectionId` 的稳定靠上面的两级匹配。
- 本期**没有**自动刷新、没有 `updateInterval`、没有关键词过滤器、没有 SIP008。存了不用的字段就是
  Qv2ray 那个没有任何写入点的 `importSource`（对照 `docs/qv2ray-group-subscription.md`）。
- 派生视图那套规矩对组页同样成立：`@Trace` 的 Map 不会把组的增删传到界面，只有 `notifyChanged()` 会；
  所以组页也登记监听、按 id 复用 `HomeGroupManageRow` 实例，把内容写进它的 `@Trace` 属性。

### 备份与还原
两条入口（应用内导出/导入、系统级 `EntryBackupAbility`）共用 `BackupModel` 的格式与决策，细节、
问题码、还原策略全在 `entry/src/main/ets/core/backup/README.md`——改这块之前必读。

## 5. 代码约定

- **状态管理统一用 V2**：`@ComponentV2` / `@ObservedV2` / `@Trace` / `@Local` / `@Param`。
  不要在 V2 组件里混进 `@State`/`@Observed`+`@ObjectLink`（V1）。
- 日志只走 `Logger`，每个文件一个 `const TAG`，风格如 `"Hv2ray-VpnAbility"`、`'config/Generation'`。
- 注释解释**为什么**（含踩过的坑），中文；4 空格缩进。SPDX 头（`// SPDX-License-Identifier: GPL-3.0-or-later`）**不是全仓约定**，实测是按目录分叉的：
  `entry/src/main/ets` 下 46 个 `.ets` 里 **17** 个带（`.ts` 是 5 个里 1 个带，那一个是 `ConnectionTags.ts`；四个"ArkTS 编不动"的 `.ts` 一个都没带）。全带的目录只有
  `core/backup/`（2/2）、`core/subscription/`（2/2）、`core/vpnlaunch/`（2/2）、`entryability/`（1/1）、
  `entrybackupability/`（1/1）；部分是 `core/config/` 7/14（带头的六个 `.ets` 是 `ConfigModel` / `ConfigRecords` /
  `ConfigTags` / `Connection` / `WgParams` / `WgSettings`，加未提交的 `ConnectionTags.ts`——其中 `ConfigRecords` /
  `ConfigTags` / `WgParams` 三个的 SPDX 是 `336501c` 改名时一起带过来的，那几个文件本来就有）、`vpn/` 2/3（`VpnAbility.ets` + 改名过来的 `KernelFault.ets`）、`utils/` 1/3（只有 `Logging.ets`）；
  **一个都没有**的是 `pages/` 0/6、`pages/components/` 0/5、`core/sharelink/` 0/10、`core/common/` 0/2。
  C++ 侧也一样：`CMakeLists.txt` 与 `types/libnative/Index.d.ts` 有，`include/` 里 7 个头只有 2 个
  （`NapiCallback.hpp`、`NapiCallbackStorage.hpp`），`src/entry.cpp` 与 `src/VCoreManager.cpp` 第一行是
  `#define LOG_TAG ...`，`Logging.hpp`/`NapiUtils.hpp`/`Utils.hpp`/`VCoreManager.hpp` 是 `#pragma once`。
  所以"新文件跟随同目录邻居"仍然是操作规则，但它是**按目录**成立的：在 `pages/` 或 `core/sharelink/` 照这条做就是**不加**，
  在 `core/backup/` 照这条做就是加。落在 `core/config/`、`vpn/`、`utils/` 这种一半一半的目录里，先看你要放的那个文件的邻居，别按这条推"应该加"。
- **文件属不属于"纯"那一层，看 import，不看后缀**：纯层不 import `util` / `hilog` / `fs` / `application` / `http`，
  也**不 import `libnative.so`**；带 UI 或系统 API 的放 `.ets`。后缀不是那条界线——**能进 ArkTS 编译的纯文件一律 `.ets`**
  （`ConfigTags` / `ConfigRecords` / `WgParams` / `KernelFault` 已在 `336501c` 转过去），这样它同时受 lint 与 `arkts-*`
  语法闸门管；`.ts` 只受 lint 管（`code-linter.json5` 的 `files` 现在含 `["**/*.ets", "**/*.ts"]`，`a0c8b8b`）。
  原先这条写的是"纯类型放 `.ts`（`core/config/Config.ts` 一类），带 UI 或系统 API 的放 `.ets`"——那句话把工具链的
  覆盖面当成了架构界线，现在删掉。
  因为自己的写法过不了 ArkTS 闸门而留 `.ts` 的**只有四个**（逐个点名文件与编译器原话里的规则码）：
  ① `core/config/ConfigDefs.ts` — `arkts-no-indexed-signatures`（`JsonObject`）；
  ② `core/config/Config.ts` — `arkts-no-obj-literals-as-types` / `arkts-no-utility-types`（`init?: Partial<XxxInit>`）/
  `arkts-no-definite-assignment`（`xxx!: T`）；本轮实测还有 `arkts-no-untyped-obj-literals`、`arkts-no-noninferrable-arr-literals`；
  ③ `core/common/SerializableTypes.ts` — `arkts-no-ctor-signatures-funcs` / `arkts-no-any-unknown` / `arkts-no-is` /
  `arkts-no-intersection-types`；
  ④ `entry/src/main/ets/core/config/ConfigMetadataTypes.ts` — `arkts-no-as-const` / `arkts-no-aliases-by-index` /
  `arkts-no-type-query`。
  ①② 的编译器输出在 `.bitfun/tmp/config-ets-errors.txt`（上一包做转换尝试时留的），③④ 与 ② 的补充规则是本轮把文件
  临时改名跑 `devecocli build` 复现的（`.bitfun/tmp/rename-trial.log`、`.bitfun/tmp/config-rename-trial.log`；两处都当场改回原名、
  md5 与改前一致）。**`.bitfun/` 是 gitignored，新克隆没有这几份日志**——要复核就照上面自己跑一遍。
  再加纯层文件的默认动作是 `.ets`；只有确实需要索引签名 / 工具类型 / 构造签名 / `as const` 这类 ArkTS 挡着的写法时才留 `.ts`。
  （`ConnectionTags.ts` 是第五个 `.ts`，属于 tag 那支未提交的 WIP，见 §3 那行。它自己不含上面那四类写法，
  但本轮实测把它的后缀改成 `.ets` 之后 `devecocli build` 失败——报的却是**使用方**：`ConfigModel.ets:375-377` 的
  `arkts-no-noninferrable-arr-literals` 与 `arkts-no-untyped-obj-literals`（那两条 `{ type, valueOf }` 字面量
  是由它导出的 `IDerivedTagSource` 定型的）。所以这条界线是**按文件生效**的：一个类型定义在 `.ts` 里，
  拿它去定型 `.ets` 里的对象字面量就不受 ArkTS 那条规则管；把定义挪到 `.ets`，规则就落到所有消费者头上。
  转不转不是它一个文件的事——归 tag 那支决定，本包没动它，改回原名后 md5 与改前一致。）
- 文案进资源：`entry/src/main/resources/base/element/string.json`（默认）与
  `entry/src/main/resources/zh_CN/element/string.json` **两处都要补**；颜色要同时考虑
  `base/element/color.json` 与 `dark/element/color.json`。
  规则照旧，但**当前就有一条违反**（实测计数：base 130 个 key、zh_CN 129 个；差集只有一个
  `EntryAbility_label`，它只在 base，而它被 `entry/src/main/module.json5:32` 的 `label: "$string:EntryAbility_label"` 引用；
  反方向的差集为空，base 里也没有重复 key）。另外 `resources/` 下的 element 目录只有 `base` / `dark` / `zh_CN` 三处，
  `string.json` 只有 base 与 zh_CN 两份——"两处都要补"在这台仓库上是可数的，不是抽象说法。
  这里是把"规则 + 已知例外"照实写下来，**没有动资源文件**（要不要补那个 key、label 该不该本地化，是单独一件事）。
- 深拷贝只能用 JSON 往返（本工程 SDK 里没有 `structuredClone`），因此 `code-linter` 的
  `bad-deep-clone-check` 在 `Generation.ets` 里是已知且刻意保留的。
- C++ 保持 C++20、`-Wall -Wextra -pedantic`，并遵守 `.clang-tidy` 里那几条 check；NAPI 参数取用走
  `include/NapiUtils.hpp` 的既有 helper。
- 提交信息风格：小写祈使句、说明行为变化，例如 `refuse to hand the kernel an empty configuration`。

## 6. 硬约束

- **不要修改或替换 `entry/src/main/cpp/core/` 下的预编译产物**，除非任务明确就是内核/产物工作。
- **不要破坏 ArkTS/native 契约**：参数个数与顺序、返回形状、事件 payload 都要同步改，而且**不是三处**——
  落点清单写在第 0 节第 2 条（`Index.d.ts` 的签名、`entry.cpp` 的 `NapiArgs<…>` 与逐字段映射、
  `VCoreManager.hpp` 的 `StartVCoreParams`（它自己的字段顺序）、`VCoreManager.ets` 的实参顺序、
  `LaunchModel.ets` 的 `ILaunchPayload` 与 `parseLaunchPayload()`、`Index.d.ts` 的 `Statistics` 与
  `utils/Common.ets` 的 `Stat` 两份 payload 定义）。少改一处的表现通常是"参数读不到"或 C++ 侧字段错位，而不是编译错误。
- **不要随手改 `entry/src/main/module.json5` 的 ability / extensionAbilities / 权限 / backgroundModes**，
  它们决定 VPN 能否起来（`INTERNET`、`KEEP_BACKGROUND_RUNNING`、`WINDOW_TOPMOST`、`taskKeeping`）。
- `core/vpnlaunch/`（`LaunchModel` 决策 + `VpnLauncher` 副作用）、`core/config/Generation.ets`、
  `pages/components/HomeDetail.ets`、`Home.ets` 直接决定 VPN 启动与路由行为，
  改动要按第 4 节整条链验证，不要只看类型过没过。
- `3rdparty/module_filter_list/` 是 vendored 第三方模块，不要顺手做全仓库风格改造。
- 个人的 WireGuard 私钥/端点/地址不要写进源码：模型默认空值，真值在 Settings 页填入并持久化到
  `settings.json`，机器相关文件保持 gitignored。

## 7. 验证建议（按改动面选最小的一层）

1. ArkTS：`devecocli check lint <改动的目录>` → `devecocli build`（编译期能抓到类型与资源引用问题）。
   两条边界写在第 2 节那一节里，选这一步之前先照它们核对：`<改动的目录>` 给成 `entry/src/ohosTest` 时**什么都没跑**
   （`Files checked: 0`，被 `ignore` 排掉）。纯层的 `.ts` **现在是被 lint 扫的**（`files` 含 `**/*.ts`，`a0c8b8b`）——
   以前那条"按目录跑 lint 扫不到纯 `.ts` 层"作废；反过来要注意它们不受 `devecocli build` 的 ArkTS 语法闸门管
   （那道闸只对 `.ets` 生效），所以改那四个留 `.ts` 的文件时，`arkts-*` 这一道不会兜你，兜你的是 lint 与用例。`check lint` 一次只接一个路径
   （实测给两个参数回 `error: too many arguments for 'lint'`）。报告里的 `Files checked` 只数有 finding 的文件，
   不能当"扫过了"的证据：跑 `entry/src/main/ets` 回的是 `Files checked: 3`，而那个目录下有 46 个 `.ets` + 5 个 `.ts`。
2. native：同时检查 C++ 侧和 `Index.d.ts` 声明侧；`devecocli build` 会跑 CMake，缺 `core/` 产物时报的是环境问题。
3. 用例：改动落在任何一层，先 `devecocli build --modules entry@ohosTest`（唯一的编译闸门——用例不参与
   `devecocli build` 的默认目标，`check lint` 又按 `ignore` 把它们排除，所以写错了不会在这两处之外的地方报出来），
   再 `hdc shell aa test -b me.moody.hv2ray
   -m entry_test -s unittest OpenHarmonyTestRunner` 跑全部 9 个用例文件。
4. 配置模型：同时验证持久化（`ConfigModel` 的格式与决策 + `ConfigManager` 的读写）和运行期生成
   （`Generation`）两条路径；改格式时 `entry/src/ohosTest/ets/test/ConfigModel.test.ets`（记录往返、
   导入匹配、索引不变量、组的增删改与订阅槽的归一化、连接 tag 的归一化与派生刷新）与 `entry/src/ohosTest/ets/test/BackupModel.test.ets`、
   `entry/src/ohosTest/ets/test/BackupStore.test.ets` 都要过——后两个才是磁盘落到真机上的守门人。
   改 `groups.json` 里组的字段（例如 `subscription`）时，`parseSnapshotParts` 那条路必须一起测：
   它是重建对象，不显式搬运的字段会在还原时静默丢掉。
   **改连接索引的落点或来源规则，是四个用例文件一起过**：动 `CONNECTIONS_INDEX_FILE`、
   `ingestRecords` 的双读、`indexSourcesOf`、`renderIndexRecords` 的写序、`renderBackupConfigFiles`、
   `listConfigFiles` 的顶层白名单、`restoreSystemBackup` 的 reset 分支，就要
   `ConfigModel.test.ets`（两份索引各自的往返、legacy 回退、两份都在时以 `connections.json` 为准、
   坏一份不带崩另一份）+ `ConfigManager.test.ets`（真实目录上的 load→save 迁移不丢索引、落盘顺序、
   `setConfigDirForTest` 那份临时目录现在多了这个文件）+ `BackupModel.test.ets`（快照摊出来的两份文件的
   合并与渲染）+ `BackupStore.test.ets`（收集带得上索引、reset 删三件、`isGroupsFileUsable` 对新格式判可用）
   四个都过——它们两两成对：纯层钉规则，沙箱层钉这条规则真的落到磁盘上。
   **改 tag 这一层（tag 那支 WIP 的现实，代码此刻未提交），要过的是这三个文件里的这些具体条目**：
   动 `ConnectionTags.ts`（`TAG_TYPE_*` / `TAG_TYPE_ORDER` / `MULTI_VALUE_TAG_TYPES` / `normalizeTags` / `mergeTags`）、
   `ConfigModel.ets` 的 `DERIVED_TAG_SOURCES` / `derivedTagsOf` / `applyContentTags`、`Connection.ets` 的
   `readTags` / `doSerialize`，或备份侧的 `IBackupConnection.tags` / `readConnectionTags` / `renderBackupConfigFiles`——
   `ConfigModel.test.ets` 的 `derives_no_tag_when_the_endpoint_cannot_be_read`、
   `every_declared_derived_type_is_produced_and_reported_as_derived`、`merge_replaces_only_the_derived_tags`、
   `compares_tag_sets_regardless_of_order`、`carries_the_tags_through_the_connections_index_verbatim`、
   `normalizes_the_tags_of_either_index_source`、`writes_an_empty_tags_array_instead_of_omitting_the_field`、
   `derives_the_tags_of_a_new_connection_from_the_body_written`、`refreshes_the_tags_on_both_branches_of_an_import`、
   `refreshes_derived_tags_on_a_content_update_and_writes_the_indexes_with_them`
   + `BackupModel.test.ets` 的 `connectionTagsCarryTest`（`carries_tags_when_rebuilding_index_entries` /
   `writes_tags_back_into_the_index_file_verbatim` / `keeps_tags_through_collect_and_render` /
   `tolerates_bad_or_missing_tags_without_throwing`）
   + `BackupStore.test.ets` 的 `keeps_connection_tags_through_the_real_snapshot_and_repair`。
   两点要照实说：`ConfigManager.test.ets` **没有**单独的 tag 用例（tag 是跟着写计划落到磁盘的，落盘层没有自己的
   判定，所以由上面那对沙箱用例兜）；`DERIVED_TAG_TYPES`（词汇侧）与 `DERIVED_TAG_SOURCES`（取值侧）不同步，
   只有 `every_declared_derived_type_is_produced_and_reported_as_derived` 会报——它俩分在两个文件里，
   这是这条分工唯一的外科闸门，加派生类型时两边各加一行。
   改订阅正文的处理时 `entry/src/ohosTest/ets/test/SubscriptionModel.test.ets` 要过——它用注入的
   base64 桩与"一行链接怎么解"的桩，所以不联网、不建 context。
5. 启动装配：改 `LaunchModel` / `Generation` 时 `entry/src/ohosTest/ets/test/LaunchPlan.test.ets` 要过——
   它钉住了占位符、与 `ConfigTags` 的同源关系、`LaunchMode` 决定的出站顺序和规则顺序。这层要保持不
   import 系统 API：一旦把 `fs`/`hilog` 引进来，这些用例就得先造 context 和沙箱文件才跑得动，等于失去意义。
6. VPN 运行时：必须验真实设备上的 启动 / 停止 / 内核报错 三条路径（`devecocli run` + `devecocli log --crash`），
   静态检查不能替代它——装配的决策部分有用例兜着，但"内核真的起不起来"仍然没有自动化覆盖，
   说不清就明说没验。截至本轮：只把应用**拉起来**过（`aa start` 成功、`ps -ef` 里 `me.moody.hv2ray` 在跑、
   `ui window list` 里有 `hv2ray0`），**没有点启动按钮，这三条仍然算未验**。
   在看不见设备的那类 shell 里，这条链走 `tools/devshell.py`（机制与另一条兜底通道 `tools/ocsh.py` 见第 2 节末尾）：

   ```sh
   # 服务端：先在 DevEco Studio 自带终端里起一次（起错地方它会带 rc=3 自己退，并说明为什么）
   python3 tools/devshell.py serve --port 47820 --bg
   # 客户端：以下都在 BitFun 这侧
   python3 tools/devshell.py --port 47820 ping           # 对端 groups 里必须有 7111(hdc)，否则这条链不成立
   python3 tools/devshell.py --port 47820 device-list    # 这里列得出 HUAWEI MateBook Pro / 127.0.0.1:42507 / 2in1
   python3 tools/devshell.py --port 47820 start          # aa start → "start ability successfully."
   python3 tools/devshell.py --port 47820 window-list    # 出现 hv2ray0 那一行 = 界面起来了；但这一行不会一直在（见下）
   python3 tools/devshell.py --port 47820 screenshot     # PNG（本轮是 3120x2080）落在 .bitfun/tmp/，两侧共享同一份文件系统
   python3 tools/devshell.py --port 47820 log --crash --tail 200 --from 60m
   python3 tools/devshell.py --port 47820 files          # 设备上的 <filesDir>/config-debug，含 mtime
   python3 tools/devshell.py --port 47820 shell "ps -ef | grep hv2ray"   # 判应用在不在用这条，不用 window-list
   python3 tools/devshell.py --port 47820 shutdown       # 收尾停代理走这条，不要用 kill（跨进程视图停不到）
   ```

   `shell "ps -ef | grep hv2ray"` 那条是能用的判据（本轮实测到的信号）：里面有 **`me.moody.hv2ray:vpn`** 这一行，
   就是 `VpnAbility`（`VpnExtensionAbility`）被拉起来了；没有这一行就是没起。
   **它只证明扩展进程在**，不覆盖上面那条"内核真的起不起来仍未验"的结论，别说成"内核正常"。
   反过来 `ui window list` 里没有 `hv2ray0` 也不代表应用没在跑——本轮实测到设备侧两个进程
   （`me.moody.hv2ray` 与 `me.moody.hv2ray:vpn`）都活着，同一时刻 `window list` 就是没有那一行
   （窗口与进程的差别写在第 2 节末尾）。

   要重看冷启动就先停再起（`python3 tools/devshell.py --port 47820 stop` 就是 `aa force-stop -b <bundle>`，
   bundle 默认从 `AppScope/app.json5` 读）——**这一对本轮没有实跑**：本轮实测到设备上确实有一个
   `me.moody.hv2ray:vpn` 在跑（累计 CPU 一分多钟），`aa force-stop` 会把用户当时的 VPN 切断，所以别为了验证去跑它。
   日志那条本轮几种过滤都回空，**回空不等于没有崩溃**：
   不带 `--keyword`/`--bundle-name` 并给 `--from` 时系统日志是有的，应用自身的 `Logger` 输出这一轮未取到。
   也别顺手 `devecocli run`：它会重装，而 `--uninstall` 是"Uninstall existing app before installation"——
   重装/卸载会不会带走 `<filesDir>/config-debug/` 那份用户配置，这一条**是从平台常识推的，未实测**；
   要保住设备上现有数据就先按第 4 节走一遍导出备份，或者干脆只用上面那条 `start`（它只拉起，不装）。

## 8. 已知可疑点（照实说明，不要顺手“规范化”）

- `pages/FilterListDemo.ets` 与 `Settings.ets` 里的 `module_filter_list` 展示是 demo 残留，不是产品功能。
- `core/common/SerializableTypes.ts` 上那 **5 条 lint 告警是已知未修项**（就是第 2 节那 8 条里的 ②–⑥：
  1:37、2:54 的 `@typescript-eslint/no-explicit-any`，8:5 / 9:9 / 9:24 的 `no-unsafe-return` / `no-unsafe-call` /
  `no-unsafe-member-access`）。它们以前不在报告里，只是因为 lint 不扫 `.ts`——`a0c8b8b` 把已有形状扫出来了，
  不是新引入的，也没有变成错误（8 条全是 Warning，`Errors: 0`）。这份文件的形状**天生要 `any`**：
  `Ctor` / `AbstractCtor` 就是 `new (...args: any[]) => T`，`extendsBase` 靠 `prototype.isPrototypeOf` 判原型链。
  收紧它要连着动 `ISerializable` 的使用面——`GroupsRecordRoot` / `ConnectionsIndexRoot`（在 `ConfigModel.ets`）、
  `Connection`、`ConfigMetadata`、`WgSettings` 这五个子类加上 `parseRecordText` 的分派（`ConfigModel.ets:195`）都在
  那条链上，不是这个文件里能改完的事。**本包只登记，没有动。**
- tag 那支代码**此刻仍未提交**：`git status --short` 里是 `M core/config/ConfigModel.ets`、`M core/config/Connection.ets`、
  `M core/backup/BackupModel.ets`、`?? core/config/ConnectionTags.ts`、三个用例文件的 `M`（同类跟进的两处注释已经收了：
  `vpn/KernelFault.ets` 在 `109e539`、`vpn/VpnAbility.ets` 在 `d566e04`）。这份文档现在写的是**工作区里的形状**，
  不是 `HEAD` 上的：`connections.json` 的条目带 `tags`、`planUpdateContent` 写三份、§3 的 `ConnectionTags.ts` 那行、
  §7.4 那段 tag 清单都是。引用的行号（`ConfigModel.ets:926-936` 那一类）随之会漂——下一次读这段之前先 `git status`，
  那支提交了就去核对代码，别只信这里。界面那一半**还没接上 tag**：`pages/` 里 grep 不到 `tags`，
  族属标记仍然走 `ConfigManager.familyOf`（§3 里 Home / HomeListRow / ConfigManager 那几行写的就是现状，没有随 tag 变）。
- 配置的**写失败仍然只记日志、不上报**：`ConfigManager.applyChanges` 的布尔只来自写计划里的那几个文件
  （`groups.json` / `connections.json` / 连接正文）有没有写成功，删除失败连布尔都不影响（与拆分前一致）。
  所以引用链 `groups.json → connections.json → connections/<id>.json` 上仍然可能断一节：
  "groups.json 引用了一个不在 connections.json 里的 id"，由备份模块事后报成 `unknown_connection`；
  "connections.json 引用了一个不存在的连接正文"，报成 `missing_connection_config`。
  按决定保持原样，没有改成 issue 上报。索引拆分新增的一种坏法也要照实说：
  **两份索引部分失败**（`connections.json` 成功、`groups.json` 失败，或反过来）会留下"索引里有一条没有任何
  组引用的记录"——当前不报任何 issue，读盘也不报错，只是界面上看不见。
- 拆分改掉的两处竞态，别当回归：插入连接的正文现在是**按序 await** 落盘（原先 fire-and-forget，
  `notifyChanged()` 可能跑在文件存在之前）；同一次导入里重复端点的匹配只看内存 `planned`
  （原先取决于那次没等到的写有没有完成，会偶发开出两条）。`ConfigModel.test.ets` 钉的是新语义。
  订阅页（`pages/Configurations.ets`）里"建组 + 导入"那一段原先也是 `forEach` + `void (async …)` 的
  fire-and-forget，现在按序 await，同一个理由。
- 删组是本仓第一个**一次改动删多个文件**的操作：`applyChanges` 先删后写，所以进程在中间被杀掉可能留下
  "connections.json 已不引用、connections/ 里还有文件"的孤儿正文（正文先删、索引后写，也可能是反过来：
  索引里还引用着已经没有正文的 id）。索引拆分又多加了一节同样的东西：`connections.json` 写成功而
  `groups.json` 失败时，groups.json 里会留着已经不在索引里的 id。这仍然只是日志级别的问题，
  由备份侧报成 `orphan_connection_config` / `missing_connection_config` / `unknown_connection`，
  不要说成"原子"。写序（正文 → connections.json → groups.json）只保证引用方最后写，不保证中间态不存在。
- 派生视图那一套"用 @Trace 驱动更新"对**带 UI Design 参数对象的行**不成立（做同名提示时实测：
  文字写在 `HomeConnectionRow` 的 `@Trace` 上、换 `Repeat` 的键值、改成宿主 `@Local`→子组件 `@Param`，
  三条路都不会让已经建好的那一行的 build 再跑；只有把它换成新实例重建才重画）。现在的族属标记就是
  照这条事实做的，没有再赌一次：`HomeConnectionRow.family` 是 readonly，`Home.refreshFamilies` 拿"这一行
  显示的值"与 `ConfigManager.familyOf` 比对，不一致的那几条从 `connectionRowCache` 里丢掉，内层 `Repeat`
  的 `.key()` 在 connId 之后接上 family——换新实例 + 换键值才重画。**这个判定只能留在界面侧**：
  core 写正文时先更新自己的缓存再 `notifyChanged()`，它不知道界面上还是旧值：按它回报的差分走就会漏——
  编辑连接把 address 从 `1.2.3.4` 改成 `2001:db8::1`，那一行仍然显示 IPv4，要到重载或重启才变
  （这条是读代码链得出的结论，不是真机实测）。
  照这个推，改名不换实例时左列表那一行的标题大概也不会立刻变——**这条没有单独验证过**，别当已确认；
  要验证就在 `HomeConnectionListItem` 里对 `primaryText` 的取值处打日志再改名看它是否重跑。
