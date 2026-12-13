#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""devshell.py — 把命令交给"带 hdc 权限的那个进程"去跑（一个文件两用，只用 python3 标准库）。

为什么需要它（实测，不是推测）：能不能操作真机取决于**调用方进程的补充组**，不是二进制也不是文件权限。
DevEco Studio 自带终端里的进程属于 DevEco 那个包，带 `7111(hdc)`（顺带 `1007(log)`）；BitFun 这类外部上下文
没有那两个组，实测对照见 AGENTS.md 第 2 节末尾。所以本脚本一个文件两用：

- 服务端：在 DevEco Studio 自带终端里 `python3 tools/devshell.py serve --port 47820`（`--bg` 自己转后台），
  只绑 127.0.0.1，协议是**一行 JSON**：`GET /ping` 报自己的 uid/groups/有没有 hdc 组，`POST /run` 收
  `{argv,cwd,timeout_ms}`、回 `{stdout,stderr,code,status,took_ms}`。`argv` 直接交给 `subprocess.Popen(shell=False)`，
  不做二次解析——这样 `hdc -t <serial> shell "ps -ef | grep x"` 里的管道只在**设备侧**展开。
- 客户端：在 BitFun 这侧跑同一份脚本（`ping` / `device-list` / `hdc` / `shell` / `id` / `start` / `stop` /
  `run` / `files` / `window-list` / `screenshot` / `log` / `start-collect-log` / `stop-collect-log`），
  把远端退出码原样透传给自己。

两条实测出来的前提：两个上下文是**两个进程视图**（我这侧 netstat/ss 列不出对方的监听，`ps -ef` 也看不到对方），
但 loopback 是通的（我这侧 connect 127.0.0.1:4096 成功过），文件系统也是同一份；所以"起在 DevEco 那侧、
从这边连过去"这条路成立与否，用 `ping` 一看便知——`ping` 会把对端的 uid/groups 打出来，先确认连到的是哪种上下文。

用法示例在 `--help` 里，接口细节在 AGENTS.md 第 2 节末尾。
"""

import argparse
import grp
import json
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DEFAULT_HOST = "127.0.0.1"
DEFAULT_PORT = 47820
# 本机 hdc 回环上那台 MateBook Pro：这是**设备 serial**，不是服务地址。
DEFAULT_SERIAL = "127.0.0.1:42507"
DEFAULT_ABILITY = "EntryAbility"
# 超时一律按毫秒传（和 opencode 那台 serve 的 /api/shell 一致，少一个换算就少一处错）。
DEFAULT_TIMEOUT_MS = 60000
HDC_GROUP = 7111
LOG_GROUP = 1007
TOKEN_HEADER = "X-Devshell-Token"


def repo_root() -> str:
    """仓库根 = 脚本所在目录的上一级。不写死绝对路径，换克隆还能跑。"""
    return os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def state_dir() -> str:
    return os.path.join(repo_root(), ".bitfun")


def pid_path(port: int) -> str:
    return os.path.join(state_dir(), "devshell-%d.pid" % port)


def log_path(port: int) -> str:
    return os.path.join(state_dir(), "devshell-%d.log" % port)


def bundle_name() -> str:
    """默认 bundle 从 AppScope/app.json5 取，不写死字符串——它改了这里必须跟着改。
    用正则而不是 JSON 解析：那是 json5（带注释、允许尾逗号），整份 parse 反而更脆。"""
    path = os.path.join(repo_root(), "AppScope", "app.json5")
    try:
        with open(path, "r", encoding="utf-8") as handle:
            match = re.search(r'"bundleName"\s*:\s*"([^"]+)"', handle.read())
        if match:
            return match.group(1)
    except OSError:
        pass
    return "me.moody.hv2ray"


def sandbox_files_dir(sub: str = "config-debug") -> str:
    """设备侧的应用沙箱（debug 构建是 config-debug/，见第 4 节）。只有走 hdc shell 才看得见。"""
    return "/data/app/el2/100/base/%s/files/%s" % (bundle_name(), sub)


def credentials() -> dict:
    """把自己是什么拼成一串 `id` 那样的文本。**名字查不到绝不能把自检带崩**：这条自检是整个方案的核心
    （它要报出 7111(hdc)），格式化失败就退化成只打 gid 数字。grp 的字段是 gr_name，不是 name。"""
    groups = os.getgroups()
    names = []
    for gid in groups:
        label = None
        try:
            label = grp.getgrgid(gid).gr_name
        except (KeyError, AttributeError, OSError):
            label = None
        names.append("%d(%s)" % (gid, label) if label else str(gid))
    return {"uid": os.getuid(), "gid": os.getgid(), "groups": groups, "id_line":
            "uid=%d gid=%d groups=%s" % (os.getuid(), os.getgid(), ",".join(names))}


# ---------------------------------------------------------------- 服务端

class Handler(BaseHTTPRequestHandler):
    server_version = "Hv2ray-devshell"

    def _token_ok(self) -> bool:
        token = self.server.token
        if not token:
            return True
        return self.headers.get(TOKEN_HEADER, "") == token

    def _json(self, status: int, payload: dict) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:
        path = self.path.split("?", 1)[0]
        if path != "/ping":
            self._json(404, {"ok": False, "error": "只有 /ping、/run（POST）、/shutdown（POST）"})
            return
        if not self._token_ok():
            self._json(401, {"ok": False, "error": "token 不匹配"})
            return
        creds = credentials()
        cwd = os.getcwd()
        self._json(200, {"ok": True, "uid": creds["uid"], "gid": creds["gid"],
                         "groups": creds["groups"], "hdc": HDC_GROUP in creds["groups"],
                         "log_group": LOG_GROUP in creds["groups"], "id_line": creds["id_line"],
                         "cwd": cwd, "pid": os.getpid()})

    def do_POST(self) -> None:
        path = self.path.split("?", 1)[0]
        if path == "/shutdown":
            # 停代理走这里，不走 kill：两个上下文是两个进程视图，这边的 pid 在那边不存在（实测）。
            if not self._token_ok():
                self._json(401, {"ok": False, "error": "token 不匹配"})
                return
            self._json(200, {"ok": True, "bye": True, "pid": os.getpid()})
            sys.stderr.write("%s 收到 /shutdown，退出（pid %d）\n"
                             % (time.strftime("%H:%M:%S"), os.getpid()))
            threading.Timer(0.2, self.server.shutdown).start()
            return
        if path != "/run":
            self._json(404, {"ok": False, "error": "只有 /ping、/run（POST）、/shutdown（POST）"})
            return
        if not self._token_ok():
            self._json(401, {"ok": False, "error": "token 不匹配"})
            return
        try:
            length = int(self.headers.get("Content-Length", "0"))
            request = json.loads(self.rfile.read(length).decode("utf-8") or "{}")
        except (ValueError, OSError) as error:
            self._json(400, {"ok": False, "error": "正文不是合法 JSON：%s" % error})
            return
        argv = request.get("argv")
        if not isinstance(argv, list) or not argv or not all(isinstance(part, str) for part in argv):
            self._json(400, {"ok": False, "error": "argv 必须是非空的字符串数组"})
            return
        timeout_ms = request.get("timeout_ms") or DEFAULT_TIMEOUT_MS
        cwd = request.get("cwd") or repo_root()
        started = time.time()
        # shell=False：不二次解析。要管道就在设备侧展开（hdc shell "a | b"），或者显式 run sh -c '...'。
        try:
            child = subprocess.Popen(argv, cwd=cwd, shell=False,
                                     stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        except OSError as error:
            self._json(200, {"stdout": "", "stderr": "起不来：%s\n" % error, "code": 127,
                             "status": "exec_failed", "took_ms": int((time.time() - started) * 1000),
                             "argv": argv})
            return
        timed_out = False
        try:
            out, err = child.communicate(timeout=max(0.001, timeout_ms / 1000.0))
        except subprocess.TimeoutExpired:
            timed_out = True
            child.kill()
            out, err = child.communicate()
        code = child.returncode
        if timed_out:
            status = "timeout"
        elif isinstance(code, int) and code < 0:
            status = "killed"          # 被信号打断：-15 之类，别把它当成正常退出
        else:
            status = "exited"
        self._json(200, {"stdout": out.decode("utf-8", "replace"),
                         "stderr": err.decode("utf-8", "replace"),
                         "code": None if timed_out else code,
                         "status": status,
                         "took_ms": int((time.time() - started) * 1000), "argv": argv})

    def log_message(self, fmt, *args) -> None:
        sys.stderr.write("%s %s\n" % (time.strftime("%H:%M:%S"), fmt % args))


def self_check(port: int, host: str) -> None:
    """起服务前先把自己是什么打出来，缺 7111(hdc) 就直接退——这是整个方案成立的前提，fail-fast 比"跑一半才发现不通"省时间。"""
    creds = credentials()
    sys.stderr.write("id: %s\n" % creds["id_line"])
    where = shutil.which("hdc")
    sys.stderr.write("command -v hdc: %s\n" % (where or "(没有)"))
    if where:
        try:
            probe = subprocess.run(["hdc", "list", "targets"], shell=False, timeout=15,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            sys.stderr.write("hdc list targets: %r\n" % ((probe.stdout or b"").decode("utf-8", "replace").strip()
                                                         or "(无输出)"))
        except (subprocess.TimeoutExpired, OSError) as error:
            sys.stderr.write("hdc list targets: 跑不了（%s）\n" % error)
    else:
        sys.stderr.write("hdc list targets: 跳过（PATH 上没有 hdc；devecocli 仍可能可用）\n")
    if HDC_GROUP not in creds["groups"]:
        sys.stderr.write(
            "\n缺 %d(hdc) 补充组：这个进程没有操作 hdc 设备的权限，起在这里等于把同一个够不到真机的上下文换了个端口。\n"
            "这个必须在 DevEco Studio 自带终端里跑（那边的进程属于 DevEco 那个包，带 %d(hdc)）。\n"
            % (HDC_GROUP, HDC_GROUP))
        sys.exit(3)
    sys.stderr.write("带 %d(hdc) 组，可以 serving：http://%s:%d（只绑本机回环）\n" % (HDC_GROUP, host, port))


def serve_foreground(cfg) -> int:
    self_check(cfg.port, cfg.host)
    server = ThreadingHTTPServer((cfg.host, cfg.port), Handler)
    server.token = cfg.token
    handler_pid = os.getpid()
    os.makedirs(state_dir(), exist_ok=True)
    try:
        with open(pid_path(cfg.port), "w", encoding="utf-8") as handle:
            handle.write("%d\n" % handler_pid)
    except OSError as error:
        sys.stderr.write("写 pid 文件失败（不影响 serving）：%s\n" % error)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
        try:
            if _pid_of(cfg.port) == handler_pid:
                os.unlink(pid_path(cfg.port))
        except OSError:
            pass
    return 0


def serve_background(cfg) -> int:
    """自己再起一个不带 --bg 的进程：fork 之后原命令能干净退出，日志与 pid 落在 .bitfun/（已 gitignored）。
    start_new_session=True 是为了不被拉起它那一支的进程组信号带走（经 /api/shell 起时这点尤其要紧）。"""
    os.makedirs(state_dir(), exist_ok=True)
    argv = [sys.executable, os.path.abspath(__file__),
            "--host", cfg.host, "--port", str(cfg.port), "--serial", cfg.serial]
    if cfg.token:
        argv += ["--token", cfg.token]
    argv += ["serve"]
    with open(log_path(cfg.port), "ab") as log:
        child = subprocess.Popen(argv, cwd=repo_root(), stdout=log, stderr=log,
                                 stdin=subprocess.DEVNULL, start_new_session=True)
    with open(pid_path(cfg.port), "w", encoding="utf-8") as handle:
        handle.write("%d\n" % child.pid)
    # 起了就走人、要等 `status` 才发现它死了，太绕：这里探一次（我是它的直接父进程，poll() 就是事实），
    # 起了就走人、要等 `status` 才发现它死了，太绕；但 0.5s 也不够——自检里那句 `hdc list targets`
    # 自己就要跑几秒。所以等到"/ping 应答"或"子进程退出"为止（上限 20s），失败就把日志尾部打出来。
    deadline = time.time() + 20
    code = None
    while time.time() < deadline:
        code = child.poll()
        if code is not None:
            break
        if _ping_ok(cfg):
            break
        time.sleep(0.4)
    if code is not None:
        sys.stderr.write("后台进程 pid %d 已经退出（code=%s）——多半是自检没过（缺 %d(hdc) 组）。日志尾部：\n%s\n"
                         % (child.pid, code, HDC_GROUP, _tail(log_path(cfg.port))))
        try:
            if _pid_of(cfg.port) == child.pid:
                os.unlink(pid_path(cfg.port))
        except OSError:
            pass
        return 1
    if not _ping_ok(cfg):
        sys.stderr.write("pid %d 还活着，但 %d 端口到上限还没应答；日志尾部：\n%s\n"
                         % (child.pid, cfg.port, _tail(log_path(cfg.port))))
        return 1
    sys.stderr.write("已后台起在 http://%s:%d（pid %d，日志 %s），/ping 已应答\n"
                     % (cfg.host, cfg.port, child.pid, log_path(cfg.port)))
    sys.stderr.write("停它用 `python3 tools/devshell.py --port %d shutdown`，**不要用 kill**："
                     "两个上下文是两个进程视图，这个 pid 在别处不存在。\n" % cfg.port)
    return 0


def _ping_ok(cfg) -> bool:
    try:
        request = urllib.request.Request("http://%s:%d/ping" % (cfg.host, cfg.port), method="GET")
        if cfg.token:
            request.add_header(TOKEN_HEADER, cfg.token)
        with urllib.request.urlopen(request, timeout=3):
            return True
    except (urllib.error.URLError, OSError, ValueError):
        return False


def _tail(path: str, lines: int = 12) -> str:
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as handle:
            return "".join(handle.readlines()[-lines:])
    except OSError as error:
        return "(读不到日志：%s)" % error


def _pid_of(port: int):
    try:
        with open(pid_path(port), "r", encoding="utf-8") as handle:
            text = handle.read().strip()
        return int(text) if text else None
    except (OSError, ValueError):
        return None


def cmd_status(cfg) -> int:
    """pid 文件只用来看"起过没"。跨进程视图时 os.kill 探不到对方起的进程（实测），所以再问一次 /ping：
    两个信号合起来才是事实——只看 pid 文件会把活着的代理报成"看不见"。"""
    pid = _pid_of(cfg.port)
    alive = False
    if pid:
        try:
            os.kill(pid, 0)
            alive = True
        except OSError:
            alive = False
    sys.stderr.write("port %d：pid=%s，本地视图里%s；日志 %s\n"
                     % (cfg.port, pid, "活着" if alive else "看不见/已退出", log_path(cfg.port)))
    try:
        request = urllib.request.Request("http://%s:%d/ping" % (cfg.host, cfg.port), method="GET")
        if cfg.token:
            request.add_header(TOKEN_HEADER, cfg.token)
        with urllib.request.urlopen(request, timeout=5) as response:
            info = json.loads(response.read().decode("utf-8"))
    except (urllib.error.URLError, OSError, ValueError):
        if not alive:
            sys.stderr.write("%d 没在听，pid 也不可见：确实没在跑\n" % cfg.port)
            return 1
        sys.stderr.write("pid 可见但 /ping 不通：进程在，接口没应答\n")
        return 1
    sys.stderr.write("/ping 应答：pid=%s uid=%s 带 %d(hdc) 组=%s，cwd=%s\n"
                     % (info.get("pid"), info.get("uid"), HDC_GROUP, info.get("hdc"), info.get("cwd")))
    if not alive:
        sys.stderr.write("（本地视图探不到那个 pid——这是正常的，两个视图互不可见；要停它用 `shutdown`。）\n")
    return 0


def cmd_shutdown(cfg) -> int:
    """停代理走 POST /shutdown，**不走 kill**：两个上下文是两个进程视图，起在那一侧的 pid 在这侧不存在
    （实测：我这边 ps 看不到那侧的进程，反之也一样）。连不上的兜底才退回本地 SIGTERM（同上下文起的时候才有用）。"""
    try:
        request = urllib.request.Request("http://%s:%d/shutdown" % (cfg.host, cfg.port),
                                        data=b"{}", method="POST")
        if cfg.token:
            request.add_header(TOKEN_HEADER, cfg.token)
        with urllib.request.urlopen(request, timeout=10) as response:
            info = json.loads(response.read().decode("utf-8"))
        sys.stderr.write("已请服务端退出（对端 pid %s），端口 %d 应该不再监听\n" % (info.get("pid"), cfg.port))
        return 0
    except (urllib.error.URLError, OSError, ValueError) as error:
        sys.stderr.write("连不上 %s:%d（%s）\n" % (cfg.host, cfg.port, error))
    pid = _pid_of(cfg.port)
    if pid:
        try:
            os.kill(pid, signal.SIGTERM)
            sys.stderr.write("退而求其次：已 SIGTERM 本地可见的 pid %d\n" % pid)
            return 0
        except OSError as error:
            sys.stderr.write("SIGTERM pid %d 失败（%s）——这个 pid 只在起它的那个进程视图里有效，"
                             "到那一侧跑 `python3 tools/devshell.py --port %d shutdown`\n"
                             % (pid, error, cfg.port))
    return 1


# ---------------------------------------------------------------- 客户端

def _connect_error(cfg) -> int:
    sys.stderr.write(
        "DevEco 侧没在听：%s:%d 连不上。\n"
        "在 DevEco Studio 自带终端里跑：python3 tools/devshell.py serve --port %d --bg\n"
        "（那里起的进程才带 %d(hdc) 组；在你自己这类外部上下文里起，serve 会直接 fail-fast 退出。）\n"
        % (cfg.host, cfg.port, cfg.port, HDC_GROUP))
    return 2


def _post_run(cfg, argv, cwd=None) -> int:
    payload = {"argv": list(argv), "cwd": cwd or repo_root(), "timeout_ms": cfg.timeout_ms}
    body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
    request = urllib.request.Request("http://%s:%d/run" % (cfg.host, cfg.port), data=body, method="POST")
    request.add_header("Content-Type", "application/json")
    if cfg.token:
        request.add_header(TOKEN_HEADER, cfg.token)
    try:
        with urllib.request.urlopen(request, timeout=cfg.timeout_ms / 1000.0 + 15) as response:
            result = json.loads(response.read().decode("utf-8"))
    except urllib.error.HTTPError as error:
        detail = error.read().decode("utf-8", "replace")
        hint = "对端在听，是鉴权没过：加 --token（或 DEVSHELL_TOKEN）。" if error.code == 401 else ""
        sys.stderr.write("HTTP %s：%s %s\n" % (error.code, detail.strip() or "(无正文)", hint))
        return 2
    except (urllib.error.URLError, OSError, ValueError) as error:
        sys.stderr.write("连不上或读不懂对端：%s\n" % error)
        return _connect_error(cfg)
    if result.get("stdout"):
        sys.stdout.write(result["stdout"])
    if result.get("stderr"):
        sys.stderr.write(result["stderr"])
    status = result.get("status")
    code = result.get("code")
    if status == "timeout":
        sys.stderr.write("note: 远端命令超时（%dms，argv=%s）→ 本地按 124 退出\n"
                         % (cfg.timeout_ms, shlex.join(map(str, result.get("argv", argv)))))
        return 124
    if not isinstance(code, int):
        sys.stderr.write("note: 对端没回报 exit code（status=%s），不伪造 0，按 1 退出\n" % status)
        return 1
    if status == "killed":
        sys.stderr.write("note: 远端进程被信号 %d 打断（%s）→ 本地按 %d 退出\n"
                         % (-code, shlex.join(map(str, result.get("argv", argv))), 128 + -code))
        return 128 + -code
    if code != 0:
        sys.stderr.write("note: 退出码 %d 来自远端（%s），不是本地失败\n"
                         % (code, shlex.join(map(str, result.get("argv", argv)))))
    return code


def _client_run(cfg, argv) -> int:
    return _post_run(cfg, argv)


# 后台日志采集的落盘目录：设备侧 /data/local/tmp，sh 用户可读写（应用沙箱反而只读，见 AGENTS.md §7）。
HILOG_REMOTE_DIR = "/data/local/tmp"


def _run_capture(cfg, argv):
    """与 _post_run 同一个 POST /run，但把结果**返回**而不是透传打印。

    start/stop-collect-log 要解析远端输出（start 拿 pid、stop 拿日志正文），不是纯透传，
    所以单独走这条；透传路径（_post_run）一行不动，免得改出回归。
    返回 result dict；传输层失败时打印原因并返回 None。"""
    payload = {"argv": list(argv), "cwd": repo_root(), "timeout_ms": cfg.timeout_ms}
    body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
    request = urllib.request.Request("http://%s:%d/run" % (cfg.host, cfg.port), data=body, method="POST")
    request.add_header("Content-Type", "application/json")
    if cfg.token:
        request.add_header(TOKEN_HEADER, cfg.token)
    try:
        with urllib.request.urlopen(request, timeout=cfg.timeout_ms / 1000.0 + 15) as response:
            return json.loads(response.read().decode("utf-8"))
    except urllib.error.HTTPError as error:
        detail = error.read().decode("utf-8", "replace")
        sys.stderr.write("HTTP %s：%s\n" % (error.code, detail.strip() or "(无正文)"))
    except (urllib.error.URLError, OSError, ValueError) as error:
        sys.stderr.write("连不上或读不懂对端：%s\n" % error)
        _connect_error(cfg)
    return None


def _hilog_filters(args) -> list:
    """把 -D/-T/-t/-L/-P/-e 拼成 hilog 的过滤参数。hilog 的这几个选项都收**逗号分隔列表**
    （-D 至多 5 个、-T 至多 10 个），所以重复传就合并成一个逗号串，而不是重复发旗标。"""
    filt = []
    for flag, values in (("-D", args.domain), ("-T", args.tag), ("-t", args.type),
                         ("-L", args.level), ("-P", args.pid)):
        if values:
            filt += [flag, ",".join(values)]
    if args.regex:
        filt += ["-e", args.regex]
    return filt


def _collect_id_ok(log_id: str) -> bool:
    # id 会进设备侧文件名与 shell 命令，限定安全字符；校验放在拼命令之前。
    return bool(re.match(r"^[A-Za-z0-9][A-Za-z0-9._-]*$", log_id))


def cmd_start_collect_log(args) -> int:
    cfg = args
    log_id = args.name or ("log-%s-%04x" % (time.strftime("%H%M%S"),
                                            int.from_bytes(os.urandom(2), "big")))
    if not _collect_id_ok(log_id):
        sys.stderr.write("id 只收字母数字与 . _ -（且不以 . - 开头）：%s\n" % log_id)
        return 2
    log_file = "%s/devshell-%s.log" % (HILOG_REMOTE_DIR, log_id)
    pid_file = "%s/devshell-%s.pid" % (HILOG_REMOTE_DIR, log_id)
    filt = _hilog_filters(args)
    extra = shlex.split(args.raw) if args.raw else []

    # 设备侧一条 hdc shell 串（管道/重定向要在设备侧展开，见文件头）：
    # - nohup 让 hilog 脱离这次 hdc 会话继续跑——会话一断它不被收走，这才叫"后台收"；
    # - `$!` 是后台作业 pid，写进 pid 文件给 stop-collect-log 用。**不用 pidof hilog**：
    #   设备上可能同时跑着多路采集（还有系统自己的 hilog 进程），pidof 分不出哪路是哪路。
    # - 起完 sleep 1 再 kill -0 验活：过滤参数写错时 hilog 会立刻退出，当场报出来，
    #   别等 stop 的时候才发现从头到尾什么都没采到。
    head = [shlex.quote(t) for t in (["nohup", "hilog"] + filt + extra)]
    remote = " ".join(head + [">", shlex.quote(log_file), "2>&1", "&",
                              "echo $! >", shlex.quote(pid_file),
                              "; sleep 1; p=$(cat " + shlex.quote(pid_file) + " 2>/dev/null); ",
                              "echo pid=$p; ",
                              "kill -0 $p 2>/dev/null && echo running || echo not-running; ",
                              "wc -c < " + shlex.quote(log_file)])

    command = _hdc(cfg, ["shell", remote])
    sys.stderr.write("$ %s\n" % shlex.join(command))
    result = _run_capture(cfg, command)
    if result is None:
        return 2
    if result.get("stdout"):
        sys.stdout.write(result["stdout"])
    if result.get("stderr"):
        sys.stderr.write(result["stderr"])
    if result.get("status") == "timeout":
        sys.stderr.write("note: 远端命令超时（%dms）→ 按 124 退出\n" % cfg.timeout_ms)
        return 124
    code = result.get("code")
    if not isinstance(code, int):
        return 1
    if "not-running" in (result.get("stdout") or ""):
        sys.stderr.write("note: hilog 起来就退了——多半是过滤参数写错，看 %s 里的报错\\n" % log_file)
    if code == 0:
        sys.stderr.write(
            "\n采集已开始：id=%s\n"
            "  设备侧文件 %s（pid 文件 %s）\n"
            "  过滤：%s\n"
            "做完操作后收日志：python3 tools/devshell.py stop-collect-log %s\n"
            % (log_id, log_file, pid_file,
               " ".join(filt + extra) or "(无过滤 = 全量系统日志)", log_id))
    return code


def cmd_stop_collect_log(args) -> int:
    cfg = args
    log_id = args.id
    if not _collect_id_ok(log_id):
        sys.stderr.write("id 只收字母数字与 . _ -：%s\n" % log_id)
        return 2
    log_file = "%s/devshell-%s.log" % (HILOG_REMOTE_DIR, log_id)
    pid_file = "%s/devshell-%s.pid" % (HILOG_REMOTE_DIR, log_id)
    pid_q, log_q = shlex.quote(pid_file), shlex.quote(log_file)

    # kill 的是 pid 文件里那个进程；pid 文件不在 = 这个 id 没采过（或已被别人 stop 过），
    # 这时把还在采的列出来帮人对号。日志正文一律 cat 回来（这就是采集的目的）。
    remote = ("p=$(cat %s 2>/dev/null); "
              "if [ -z \"$p\" ]; then echo \"no such collection: %s\" >&2; "
              "ls %s/devshell-*.pid 2>/dev/null; exit 3; fi; "
              "kill $p 2>/dev/null; sleep 1; "
              "cat %s" % (pid_q, log_id, shlex.quote(HILOG_REMOTE_DIR), log_q))
    remote += ("; echo \"(kept: %s)\"" % log_q) if args.keep else ("; rm -f %s %s" % (pid_q, log_q))

    command = _hdc(cfg, ["shell", remote])
    sys.stderr.write("$ %s\n" % shlex.join(command))
    result = _run_capture(cfg, command)
    if result is None:
        return 2
    stdout = result.get("stdout") or ""
    if result.get("stderr"):
        sys.stderr.write(result["stderr"])
    code = result.get("code")
    if code == 3:
        sys.stderr.write("note: 没有这个采集（或已经停过）。上面列的是设备上还在的 id。\n")
        return 3

    if args.save:
        path = args.save
        if not os.path.isabs(path):
            path = os.path.join(repo_root(), path)
        os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(stdout)
        sys.stderr.write("已写入本地文件：%s（%d 字节）\n" % (path, len(stdout.encode("utf-8"))))
    if args.tail is not None and stdout:
        lines = stdout.splitlines()
        sys.stdout.write("\n".join(lines[-args.tail:]) + "\n")
        sys.stderr.write("（只显示末 %d 行，共 %d 行%s）\n"
                         % (args.tail, len(lines), "" if args.save else "；未 --save，设备侧文件已删"))
    else:
        sys.stdout.write(stdout)
    if not isinstance(code, int):
        return 1
    return code


def _hdc(cfg, parts) -> list:
    base = ["hdc"]
    if not cfg.no_target:
        base += ["-t", cfg.serial]
    return base + list(parts)


def cmd_ping(cfg) -> int:
    try:
        request = urllib.request.Request("http://%s:%d/ping" % (cfg.host, cfg.port), method="GET")
        if cfg.token:
            request.add_header(TOKEN_HEADER, cfg.token)
        with urllib.request.urlopen(request, timeout=10) as response:
            info = json.loads(response.read().decode("utf-8"))
    except urllib.error.HTTPError as error:
        detail = error.read().decode("utf-8", "replace")
        # 端口在听、只是不让进：别把人支去重起服务，那会把"连不上"与"没权限"混成一件事。
        sys.stderr.write("HTTP %s：%s\n对端在听，是鉴权没过：加 --token（或 DEVSHELL_TOKEN）。\n"
                         % (error.code, detail.strip() or "(无正文)"))
        return 2
    except (urllib.error.URLError, OSError, ValueError) as error:
        sys.stderr.write("连不上或读不懂对端：%s\n" % error)
        return _connect_error(cfg)
    print(json.dumps(info, ensure_ascii=False, indent=2))
    if info.get("hdc"):
        sys.stderr.write("对端带 %d(hdc) 组 → 这个上下文能操作真机。\n" % HDC_GROUP)
    else:
        sys.stderr.write("对端**没有** %d(hdc) 组：这条通道够不到真机（多半是 serve 起在了外部上下文里，"
                         "比如 BitFun 的 shell），换到 DevEco Studio 自带终端重起。\n" % HDC_GROUP)
    return 0


def _add_shared(parser: argparse.ArgumentParser, suppress_defaults: bool) -> None:
    """共用参数在**两处**都注册：顶层（`devshell.py --port X ping`）和每个子命令后面
    （`devshell.py serve --port X --bg`——服务端那一行就是这个形状，不能要求人先记参数顺序）。
    子命令那份的 default 必须是 SUPPRESS，否则它会把顶层已经解析到的值覆盖回默认。"""
    shared = [
        ("--host", dict(default=DEFAULT_HOST, help="对端地址，默认只绑/只连 %s" % DEFAULT_HOST)),
        ("--port", dict(type=int, default=DEFAULT_PORT, help="端口，默认 %d" % DEFAULT_PORT)),
        ("--token", dict(default=os.environ.get("DEVSHELL_TOKEN", ""),
                         help="可选校验串，也可用环境变量 DEVSHELL_TOKEN；空则不校验")),
        ("--serial", dict(default=os.environ.get("HOS_DEVICE", DEFAULT_SERIAL),
                          help="hdc 设备 serial，默认取 HOS_DEVICE，兜底 %s" % DEFAULT_SERIAL)),
        ("--no-target", dict(dest="no_target", action="store_true",
                             help="hdc 不带 -t <serial>（裸跑）")),
        ("--timeout", dict(type=int, dest="timeout_ms", default=DEFAULT_TIMEOUT_MS,
                           help="远端命令超时，**单位毫秒**，默认 %d" % DEFAULT_TIMEOUT_MS)),
    ]
    for flag, kwargs in shared:
        if suppress_defaults:
            kwargs = dict(kwargs, default=argparse.SUPPRESS)
        parser.add_argument(flag, **kwargs)


def build_parser() -> argparse.ArgumentParser:
    common = argparse.ArgumentParser(add_help=False)
    _add_shared(common, True)

    parser = argparse.ArgumentParser(
        prog="devshell.py",
        description="devshell.py — 把命令交给带 7111(hdc) 补充组的那个进程去跑（一个文件两用，只用 python3 标准库）",
        epilog=(
            "服务端（粘进 DevEco Studio 自带终端跑，那边的进程才带 7111(hdc)）：\n"
            "  python3 tools/devshell.py serve --port 47820 --bg     # 后台起，pid/log 落 .bitfun/devshell-<port>.*\n"
            "  python3 tools/devshell.py serve --port 47820          # 前台起（要看自检输出就用这条）\n"
            "  python3 tools/devshell.py --port 47820 status        # 只看活着没（pid 文件 + /ping）\n"
            "  python3 tools/devshell.py --port 47820 shutdown      # 停代理走这条；kill 跨进程视图停不到\n"
            "\n"
            "客户端（BitFun 这侧）：\n"
            "  python3 tools/devshell.py --port 47821 ping           # 先看对端是哪种上下文（uid/groups/hdc）\n"
            "  python3 tools/devshell.py --port 47821 device-list\n"
            "  python3 tools/devshell.py --port 47821 id             # hdc -t <serial> shell id\n"
            "  python3 tools/devshell.py --port 47821 files          # 设备上的 .../files/config-debug\n"
            "  python3 tools/devshell.py --port 47821 shell \"ps -ef | grep hv2ray\"\n"
            "  python3 tools/devshell.py --port 47821 start          # / stop（aa force-stop）\n"
            "  python3 tools/devshell.py --port 47821 run devecocli ui window list\n"
            "  python3 tools/devshell.py --port 47821 screenshot     # 默认 .bitfun/tmp/devshell-<时间>.png\n"
            "  python3 tools/devshell.py --port 47821 log --keyword Hv2ray --tail 200 --from 15m\n"
            "  python3 tools/devshell.py --port 47821 start-collect-log -D 0xABCD   # 后台收日志，返回 id\n"
            "  python3 tools/devshell.py --port 47821 stop-collect-log log-213015-ab12 --tail 50\n"
            "\n"
            "两条会踩的：\n"
            "  - 服务端 Popen(shell=False)：管道、重定向不会被主机的 shell 展开。要管道就交给设备侧——\n"
            "    `shell \"ps -ef | grep x\"` 只包**一层**引号，整串作为一个 argv 给 hdc shell，管道在设备上展开；\n"
            "    想在这台主机上展开就显式 `run sh -c '...'`。\n"
            "  - --timeout 单位是毫秒（--timeout 200 跑 `sleep 2` 会在 200ms 后被打断，本地退 124）。"
        ),
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    _add_shared(parser, False)

    subparsers = parser.add_subparsers(dest="cmd", required=True, metavar="<子命令>")

    serve_parser = subparsers.add_parser("serve", parents=[common], help="服务端：起在 DevEco Studio 自带终端里",
                                        description="服务端：起在 DevEco Studio 自带终端里（要 7111(hdc) 补充组）")
    serve_parser.add_argument("--bg", action="store_true",
                             help="自己转后台：pid 写 .bitfun/devshell-<port>.pid，日志写 .bitfun/devshell-<port>.log")

    subparsers.add_parser("ping", parents=[common], help="GET /ping：对端的 uid/groups/有没有 hdc 组、cwd")
    subparsers.add_parser("device-list", parents=[common], help="devecocli device list")
    subparsers.add_parser("id", parents=[common], help="hdc -t <serial> shell id（设备侧身份）")

    hdc_parser = subparsers.add_parser("hdc", parents=[common], help="hdc（自动插 -t <serial>；--no-target 可裸跑）")
    hdc_parser.add_argument("args", nargs="+")

    shell_parser = subparsers.add_parser("shell", parents=[common], help="hdc shell <一条命令>：管道在设备侧展开")
    shell_parser.add_argument("command", nargs="+")

    start_parser = subparsers.add_parser("start", parents=[common], help="hdc shell aa start（默认本仓库 bundle 与 EntryAbility）")
    start_parser.add_argument("bundle", nargs="?", default=None, help="默认取 AppScope/app.json5 的 bundleName")
    start_parser.add_argument("ability", nargs="?", default=DEFAULT_ABILITY)

    stop_parser = subparsers.add_parser("stop", parents=[common], help="hdc shell aa force-stop（停应用）")
    stop_parser.add_argument("bundle", nargs="?", default=None)

    run_parser = subparsers.add_parser("run", parents=[common], help="任意命令透传，argv 形式：run devecocli ui window list")
    run_parser.add_argument("argv", nargs="+")

    files_parser = subparsers.add_parser("files", parents=[common], help="列设备上的应用沙箱（默认 <filesDir>/config-debug）")
    files_parser.add_argument("path", nargs="?", help="相对 <filesDir> 的子路径，或以 / 开头的绝对路径")

    window_parser = subparsers.add_parser("window-list", parents=[common], help="devecocli ui window list")
    window_parser.add_argument("extra", nargs="*")

    shot_parser = subparsers.add_parser("screenshot", parents=[common], help="devecocli ui screenshot --device <serial> --path <绝对 .png>")
    shot_parser.add_argument("--path", help="默认 <repo>/.bitfun/tmp/devshell-<时间戳>.png")

    log_parser = subparsers.add_parser("log", parents=[common], help="devecocli log --device <serial> ...（透传过滤参数）")
    log_parser.add_argument("--tail", type=int)
    log_parser.add_argument("--from", dest="from_")
    log_parser.add_argument("--keyword")
    log_parser.add_argument("--crash", action="store_true")
    log_parser.add_argument("--bundle-name", dest="bundle_name", default=None,
                           help="默认取 AppScope/app.json5 的 bundleName；传空串表示不带这个过滤")

    startlog = subparsers.add_parser(
        "start-collect-log", parents=[common],
        help="设备侧后台起一路 hilog 采集（nohup 落盘，hdc 会话断开也继续跑），返回一个 id")
    startlog.add_argument("-D", "--domain", action="append", metavar="DOMAIN",
                          help="domain 过滤，如 0xABCD（本仓 Logger 的 domain）；可重复，合并成逗号列表，至多 5 个")
    startlog.add_argument("-T", "--tag", action="append", metavar="TAG",
                          help="tag 过滤；可重复，至多 10 个")
    startlog.add_argument("-t", "--type", action="append", metavar="TYPE",
                          help="日志类型：app/core/init/kmsg；可重复")
    startlog.add_argument("-L", "--level", action="append", metavar="LEVEL",
                          help="级别：D/I/W/E/F 或全称；可重复")
    startlog.add_argument("-P", "--pid", action="append", metavar="PID", help="按 pid 过滤；可重复")
    startlog.add_argument("-e", "--regex", metavar="EXPR", help="按正则过滤")
    startlog.add_argument("--raw", metavar="ARGS",
                          help="原样追加的 hilog 参数，如 --raw '-v year'（按 shell 分词）")
    startlog.add_argument("--name", metavar="ID",
                          help="自取采集 id；默认 log-<HHMMSS>-<4位随机>")

    stoplog = subparsers.add_parser(
        "stop-collect-log", parents=[common],
        help="停掉指定 id 的采集，打印采到的日志；默认顺手删掉设备侧文件")
    stoplog.add_argument("id", help="start-collect-log 返回的那个 id")
    stoplog.add_argument("--keep", action="store_true", help="保留设备侧日志文件（默认删）")
    stoplog.add_argument("--save", metavar="PATH", help="把完整日志另外写到本地文件")
    stoplog.add_argument("--tail", type=int, metavar="N",
                         help="只打印末 N 行（--save 仍写全量）")

    subparsers.add_parser("status", parents=[common], help="服务端进程状态（按 pid 文件查，只判断活着没）")
    subparsers.add_parser("shutdown", parents=[common],
                         help="POST /shutdown 让服务端自己退出——停代理走这条，不走 kill（跨进程视图停不到）")
    subparsers.add_parser("stop-server", parents=[common],
                         help="`shutdown` 的别名（`stop` 已经留给 aa force-stop 了）")

    return parser


def main(argv=None) -> int:
    args = build_parser().parse_args(argv)

    if args.cmd == "serve":
        return serve_background(args) if args.bg else serve_foreground(args)
    if args.cmd == "status":
        return cmd_status(args)
    if args.cmd in ("shutdown", "stop-server"):
        return cmd_shutdown(args)
    if args.cmd == "ping":
        return cmd_ping(args)
    if args.cmd == "start-collect-log":
        return cmd_start_collect_log(args)
    if args.cmd == "stop-collect-log":
        return cmd_stop_collect_log(args)

    if args.cmd == "device-list":
        command = ["devecocli", "device", "list"]
    elif args.cmd == "id":
        command = _hdc(args, ["shell", "id"])
    elif args.cmd == "hdc":
        command = _hdc(args, args.args)
    elif args.cmd == "shell":
        # 只包一层：整串作为一个 argv 交给 hdc shell，管道/重定向在设备侧才展开。
        command = _hdc(args, ["shell", " ".join(args.command)])
    elif args.cmd == "start":
        command = _hdc(args, ["shell", "aa", "start", "-b", args.bundle or bundle_name(),
                              "-a", args.ability])
    elif args.cmd == "stop":
        command = _hdc(args, ["shell", "aa", "force-stop", "-b", args.bundle or bundle_name()])
    elif args.cmd == "run":
        command = list(args.argv)
    elif args.cmd == "files":
        target = args.path
        if not target:
            target = sandbox_files_dir()
        elif not target.startswith("/"):
            target = sandbox_files_dir("") + "/" + target
        command = _hdc(args, ["shell", "ls -l %s" % target])
    elif args.cmd == "window-list":
        command = ["devecocli", "ui", "window", "list"] + list(args.extra)
    elif args.cmd == "screenshot":
        path = args.path or os.path.join(repo_root(), ".bitfun", "tmp",
                                         "devshell-%s.png" % time.strftime("%Y%m%d-%H%M%S"))
        if not os.path.isabs(path):
            path = os.path.join(repo_root(), path)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        command = ["devecocli", "ui", "screenshot", "--device", args.serial, "--path", path]
    elif args.cmd == "log":
        command = ["devecocli", "log", "--device", args.serial]
        chosen = args.bundle_name if args.bundle_name is not None else bundle_name()
        if chosen:
            command += ["--bundle-name", chosen]
        if args.tail:
            command += ["--tail", str(args.tail)]
        if args.from_:
            command += ["--from", args.from_]
        if args.keyword:
            command += ["--keyword", args.keyword]
        if args.crash:
            command += ["--crash"]
    else:
        return 2

    # 用 shlex.join：打印出来的引号就是要发出去的那一层（`shell "a | b"` 的要点正在这）
    sys.stderr.write("$ %s\n" % shlex.join(command))
    return _client_run(args, command)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
