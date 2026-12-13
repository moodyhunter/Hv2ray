# 手工测试用例（真机 / UI 层）

本目录收的是 **`entry/src/ohosTest/ets/test/` 的自动化用例覆盖不到的那一层**：`pages/` 的界面行为、
Navigation 主从导航、真机上的落盘可见性与布局锚点。按 AGENTS.md §7 的分层，这一层没有自动化框架
（ohosTest 只有单元层级，`pages/` 不进用例），所以这里是**结构化的人工用例**：每条有固定编号、
前置条件、步骤、预期与最近一次执行记录，改到相关代码后照着跑。

## 与自动化用例的分工

| 层 | 在哪 | 钉住什么 |
| --- | --- | --- |
| 纯层决策 | `entry/src/ohosTest/ets/test/*.test.ets`（301 条，`aa test` 执行） | 记录格式、plan 语义、解析器分支、备份搬运、真值表 |
| 沙箱落盘 | 同上（`ConfigManager` / `BackupStore` / `GeoStore` 那几个文件） | 写盘时序、迁移、`setConfigDirForTest` 规程下的真实文件读写 |
| **界面与真机交互** | **本目录** | 渲染、导航、表单交互、布局锚点、端到端"更新订阅"、崩溃观察 |

两边的映射写在每个用例的"自动化状态"一栏：界面动作本身没有自动化，但它**背后的判定**通常有——
改代码时先跑 ohosTest，再照本目录补手工回归。

## 执行通道

设备可见性由调用方进程的补充组决定（AGENTS.md §2），本仓开发机上统一走 `tools/devshell.py`
（未跟踪脚本；服务端要跑在带 `7111(hdc)` 的上下文里）：

```sh
python3 tools/devshell.py ping                                   # 先确认对端有 hdc 组
python3 tools/devshell.py run -- hdc -t 127.0.0.1:42507 install -r "$PWD/entry/build/default/outputs/default/entry-default-signed.hap"
python3 tools/devshell.py shell "aa force-stop me.moody.hv2ray"  # 注意：这台机器上 -b 形式报 101040002，位置参数才有效
python3 tools/devshell.py start
python3 tools/devshell.py screenshot                             # 落 .bitfun/tmp/
python3 tools/devshell.py shell "uitest dumpLayout -p /data/local/tmp/l.json"   # 布局断言用
python3 tools/devshell.py shell "cat /data/local/tmp/l.json"
```

已知坑（都实测过）：
- `aa force-stop -b <bundle>` 在这台 MateBook Pro 上报"未安装"，**位置参数形式** `aa force-stop <bundle>` 才停得掉；
- 应用自身 `Logger` 的输出可以用 `shell "hilog -x -D 0xABCD"` 取到（快照式）；**要抓一段操作过程的日志**
  用 `start-collect-log -D 0xABCD` / `stop-collect-log <id>` 那一对子命令（设备侧后台收 → 前台做操作 →
  停掉并打印；--save 写本地、--tail 截末 N 行；机制见 AGENTS.md §7 末尾）；
- `hdc shell` 对应用沙箱**能读不能写**（SELinux），验证沙箱文件用 `cat`，不要指望 `touch`；
- 静态闸门（改 UI 也要过）：`devecocli check lint entry/src/main/ets`（基线 7 Warning / 0 Error）、
  `devecocli build`、`devecocli build --modules entry@ohosTest`、`aa test`（301 条基线全绿）。

## 用例索引

| 文件 | 范围 |
| --- | --- |
| [group-editor.md](group-editor.md) | 组编辑器（配置 tab）：导航、增删改、订阅配置、类型持久化、布局锚点、无崩溃 |

新增用例的规矩：编号沿用文件内前缀往下排；每条必须写"自动化状态"（指向 ohosTest 的具体用例名，
或"无自动化"）与"最近执行"（日期 + 结果 + 证据路径）；改相关代码后把"最近执行"更新掉，别留着过期结论。