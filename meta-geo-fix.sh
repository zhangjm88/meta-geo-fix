#!/usr/bin/env bash
# =====================================================================================
#  meta-geo-fix · Meta IP 纠偏  v1.0.0
#
#  每天定时用一个真实的 Chromium、以本机 IP 访问 Meta 公开页面（不登录），用 IP 所在地的
#  语言和时区，并记录 Meta 给这个 IP 的国家判定（广告库 AdsCurrentUser.countryCode）。
#  可选：每天一条 Telegram 日报。
#
#  系统：Debian 11/12/13（装 Chromium）、Ubuntu 20.04+ amd64（装 Google Chrome 官方 deb）
#  需要：root、systemd；内存建议 ≥ 1G（浏览器一次峰值约 500–700M）
#
#  用法：bash meta-geo-fix.sh <命令>
#    install      安装；改了 /etc/meta-geo-fix.conf 之后再运行一次即生效
#    quick        试跑一次（约 1 分钟；结果标成测试，不进日报）
#    check        只读一次 Meta 的判定（约 30 秒）
#    run          完整跑一次（约 5 分钟）
#    status       定时器和最近的结果
#    report       立刻发日报（--dry-run 只打印；--force 今天发过也再发）
#    tg-test      检查 Telegram 配置（--send 再发一条测试消息）
#    uninstall    停用并删除程序（保留配置和结果）
#    purge        连配置、结果和系统用户一起删
#
#  可在 install 前用环境变量预填：PROXY=… TG_BOT_TOKEN=… TG_CHAT_ID=… bash meta-geo-fix.sh install
#  （依赖已自己装好可加 SKIP_DEPS=1 跳过 apt）
#  说明：不登录任何账号，不发送定位，不隐藏自动化标记；只有每天两次、每次几分钟的普通浏览。
#        Meta 对 IP 的国家判定主要来自它自己的用户数据，这个脚本能给的只是弱信号，效果因 IP 而异，不保证。
# =====================================================================================
set -euo pipefail

APP=meta-geo-fix
OPT=/opt/$APP
CONF=/etc/$APP.conf
STATE=/var/lib/$APP
U=/etc/systemd/system

say()  { printf '\033[1;36m%s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m%s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31m错误：%s\033[0m\n' "$*" >&2; exit 1; }
need_root() { [ "$(id -u)" = 0 ] || die "请用 root 运行"; }
need_installed() { [ -f "$OPT/meta_geo.py" ] || die "还没安装，先运行：bash $0 install"; }
py() { python3 -I "$OPT/meta_geo.py" "$@" --conf "$CONF"; }
conf_get() { py conf-get "$1"; }

find_browser() {
  local b p
  for b in chromium google-chrome-stable google-chrome chromium-browser; do
    p=$(command -v "$b" 2>/dev/null) || continue
    case "$p" in /snap/*) continue ;; esac
    echo "$p"; return 0
  done
  return 1
}

install_deps() {
  command -v systemctl >/dev/null || die "需要 systemd"
  if [ "${SKIP_DEPS:-0}" = 1 ]; then   # 依赖已经自己装好时可跳过 apt
    command -v python3 >/dev/null && command -v Xvfb >/dev/null && find_browser >/dev/null || die "SKIP_DEPS=1 但缺 python3 / Xvfb / 浏览器"
    say "跳过依赖安装（SKIP_DEPS=1），浏览器：$(find_browser)"; return 0
  fi
  command -v apt-get >/dev/null || die "只支持 Debian / Ubuntu（apt）。其他系统请先自己装好 python3、Xvfb、Chromium，再运行 install"
  # shellcheck disable=SC1091
  . /etc/os-release
  export DEBIAN_FRONTEND=noninteractive
  say "安装依赖：python3 xvfb curl ca-certificates + 浏览器…"
  apt-get update -qq
  apt-get install -y -qq python3 xvfb curl ca-certificates >/dev/null
  if find_browser >/dev/null; then say "已有浏览器：$(find_browser)"; return 0; fi
  if [ "${ID:-}" = ubuntu ] || [[ " ${ID_LIKE:-} " == *" ubuntu "* ]]; then
    [ "$(dpkg --print-architecture)" = amd64 ] || die "Ubuntu 的 Chromium 只有 snap 版（这里用不了），非 amd64 请自己装好 Chromium 再运行 install"
    local d; d=$(mktemp -d)
    say "Ubuntu：从 Google 官方下载 Google Chrome…"
    curl -fsSL -o "$d/google-chrome.deb" https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb
    apt-get install -y -qq "$d/google-chrome.deb" >/dev/null
    rm -rf "$d"
  else
    apt-get install -y -qq chromium >/dev/null
  fi
  find_browser >/dev/null || die "浏览器没装上"
  say "浏览器：$(find_browser)"
}

write_program() {
  install -d -m 755 "$OPT"
  cat > "$OPT/meta_geo.py" <<'META_GEO_PY_EOF'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""meta-geo-fix · Meta IP 纠偏（由 meta-geo-fix.sh 安装到 /opt/meta-geo-fix/meta_geo.py）

每次运行（systemd 定时器，默认每天两次）：
  1. 在虚拟显示器（Xvfb）里开一个 Chromium，本机直接出网（或经配置里的 PROXY），先确认出口 IP；
  2. 打开 Meta 广告库，读 Meta 给这个出口 IP 的国家判定（页面里的 AdsCurrentUser.countryCode）；
  3. 用这个 IP 所在地的语言和时区，看几个 Meta 公开页面，合计约 RUN_SECONDS 秒（默认 300）。
不登录任何账号；不隐藏自动化标记（navigator.webdriver 保持 true）；不发送定位。
每次的结果是一行 JSON，写进 /var/lib/meta-geo-fix/runs.jsonl；report 把一天的结果用 Telegram 发给你（可选）。

用法: meta_geo.py run | quick | check | report [--dry-run] [--force] | status [N] | tg-test [--send] | conf-get KEY
      选项 --conf <路径>（默认 /etc/meta-geo-fix.conf）
只用 Python 标准库（3.8+）。
"""
import fcntl
import json
import os
import random
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request

VERSION = "1.0.0"
APP = "meta-geo-fix"
CONF_PATH = "/etc/meta-geo-fix.conf"
STATE = os.environ.get("STATE_DIRECTORY") or "/var/lib/meta-geo-fix"
RUNTIME = os.environ.get("RUNTIME_DIRECTORY") or ""
DEFAULTS = {"PROXY": "", "COUNTRY": "", "TIMEZONE": "", "LANGUAGE": "en-US", "RUN_SECONDS": "300", "PAGES": "",
            "EXTRA_PAGES": "", "LABEL": "", "TG_BOT_TOKEN": "", "TG_CHAT_ID": "", "CHROME": "", "CHROME_NO_SANDBOX": "auto",
            "RUN_TIMES": "10:10 20:20", "REPORT_TIME": "21:30", "REPORT_TZ": "Asia/Shanghai"}
NAMES = {"CN": "中国", "US": "美国", "HK": "香港", "MO": "澳门", "TW": "台湾", "JP": "日本", "KR": "韩国", "SG": "新加坡",
         "DE": "德国", "GB": "英国", "FR": "法国", "NL": "荷兰", "CA": "加拿大", "AU": "澳大利亚", "MY": "马来西亚",
         "TH": "泰国", "VN": "越南", "PH": "菲律宾", "ID": "印尼", "IN": "印度", "RU": "俄罗斯", "TR": "土耳其"}
TRACE_URL = "https://www.cloudflare.com/cdn-cgi/trace"
VERDICT_URL = "https://www.facebook.com/ads/library/"
# cc = 广告库页面里 AdsCurrentUser 的 countryCode（Meta 认为这个访客在哪个国家）
# url_cc = 广告库跳转后地址里的 country= 参数，只作原始记录：它和 IP 的判定对不上（实测 SG 的 IP 判 SG，这里却是 CN）
VERDICT_JS = r"""(() => { const h = document.documentElement.outerHTML;
  const a = h.match(/"AdsCurrentUser",\[\],\{[^{}]*?"countryCode":"([A-Z]{2})"/);
  let u = null; try { u = new URL(location.href).searchParams.get('country'); } catch (e) {}
  return {cc: a ? a[1] : null, url_cc: u, title: document.title.slice(0, 80), webdriver: navigator.webdriver,
          lang: navigator.language, tz: Intl.DateTimeFormat().resolvedOptions().timeZone}; })()"""
DEVNULL = subprocess.DEVNULL


# ---------------------------------------------------------------------------------------------- config
def load_conf(path=None):
    conf = dict(DEFAULTS)
    p = path or CONF_PATH
    if os.path.isfile(p):
        with open(p, encoding="utf-8") as fh:
            for line in fh:
                line = line.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                k, v = line.split("=", 1)
                k, v = k.strip(), v.strip()
                if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
                    v = v[1:-1]
                conf[k] = v
    return conf


def label(cc):
    return "%s（%s）" % (cc, NAMES[cc]) if cc in NAMES else str(cc)


# ---------------------------------------------------------------------------------------------- DevTools over a pipe
class CDPError(Exception):
    pass


class CDP:
    """Chrome DevTools protocol over --remote-debugging-pipe: we write to the browser's fd 3, read its fd 4 (NUL-separated JSON)."""

    def __init__(self, wfd, rfd):
        self.w = os.fdopen(wfd, "wb", buffering=0)
        self.r = os.fdopen(rfd, "rb", buffering=0)
        self.n = 0
        self.lock = threading.Lock()
        self.waiting = {}
        self.closed = False
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        buf = b""
        try:
            while True:
                chunk = self.r.read(1 << 16)
                if not chunk:
                    break
                buf += chunk
                while b"\0" in buf:
                    raw, buf = buf.split(b"\0", 1)
                    try:
                        msg = json.loads(raw)
                    except ValueError:
                        continue
                    slot = self.waiting.get(msg.get("id")) if "id" in msg else None
                    if slot:
                        slot[1] = msg
                        slot[0].set()
        except OSError:
            pass
        finally:
            self.closed = True
            for slot in list(self.waiting.values()):
                slot[0].set()

    def send(self, method, params=None, sid=None, timeout=30):
        if self.closed:
            raise CDPError("browser closed")
        with self.lock:
            self.n += 1
            mid = self.n
            slot = [threading.Event(), None]
            self.waiting[mid] = slot
            msg = {"id": mid, "method": method, "params": params or {}}
            if sid:
                msg["sessionId"] = sid
            try:
                self.w.write(json.dumps(msg).encode() + b"\0")
            except OSError:
                self.waiting.pop(mid, None)
                raise CDPError("browser closed")
        try:
            if not slot[0].wait(timeout):
                raise CDPError("timeout: " + method)
        finally:
            self.waiting.pop(mid, None)
        res = slot[1]
        if res is None:
            raise CDPError("browser closed")
        if "error" in res:
            raise CDPError((res["error"] or {}).get("message") or "cdp error")
        return res.get("result") or {}

    def close(self):
        for f in (self.w, self.r):
            try:
                f.close()
            except OSError:
                pass


def high_fd(fd, floor=10):
    new = fcntl.fcntl(fd, fcntl.F_DUPFD, floor)
    os.set_inheritable(new, False)   # Popen(pass_fds=...) hands it to the browser only
    os.close(fd)
    return new


def find_chrome(conf):
    if conf.get("CHROME"):
        return conf["CHROME"]
    for name in ("chromium", "google-chrome-stable", "google-chrome", "chromium-browser"):
        p = shutil.which(name)
        if p and not p.startswith("/snap/"):
            return p
    raise RuntimeError("找不到 Chromium / Google Chrome（snap 版不能用）")


class Browser:
    def __init__(self, conf, profile, home, work):
        self.conf, self.profile, self.home, self.work = conf, profile, home, work
        self.chrome = find_chrome(conf)
        self.xvfb = self.proc = self.cdp = None
        self.sid = None
        self.version = ""
        self.no_sandbox = conf.get("CHROME_NO_SANDBOX") == "1"

    def start(self):
        self.xvfb, display = start_xvfb()
        try:
            self._launch(display)
        except RuntimeError as exc:
            if self.conf.get("CHROME_NO_SANDBOX", "auto") == "auto" and not self.no_sandbox and "sandbox" in str(exc).lower():
                self.no_sandbox = True
                self._launch(display)
            else:
                raise
        targets = self.cdp.send("Target.getTargets").get("targetInfos") or []
        page = next((t for t in targets if t.get("type") == "page"), None)
        if not page:
            page = {"targetId": self.cdp.send("Target.createTarget", {"url": "about:blank"})["targetId"]}
        self.sid = self.cdp.send("Target.attachToTarget", {"targetId": page["targetId"], "flatten": True})["sessionId"]
        self.cdp.send("Page.enable", {}, self.sid)

    def _launch(self, display):
        lang = self.conf.get("LANGUAGE") or "en-US"
        base = lang.split("-")[0]
        r_cmd, w_cmd = os.pipe()
        r_res, w_res = os.pipe()
        r_cmd, w_res = high_fd(r_cmd), high_fd(w_res)
        args = ["--remote-debugging-pipe", "--user-data-dir=" + self.profile, "--no-first-run", "--no-default-browser-check",
                "--disable-sync", "--password-store=basic", "--disable-dev-shm-usage", "--mute-audio",
                "--disable-features=Translate,MediaRouter", "--autoplay-policy=user-gesture-required",
                "--lang=" + lang, "--accept-lang=%s,%s" % (lang, base), "--window-position=0,0", "--window-size=1366,768"]
        if self.conf.get("PROXY"):
            args.append("--proxy-server=" + self.conf["PROXY"])
        if self.no_sandbox:
            args.append("--no-sandbox")
        args.append("about:blank")
        env = {"PATH": "/usr/local/bin:/usr/bin:/bin", "HOME": self.home, "DISPLAY": ":%d" % display, "LANG": "C.UTF-8",
               "LANGUAGE": "%s:%s" % (lang.replace("-", "_"), base), "XDG_CONFIG_HOME": os.path.join(self.home, ".config"),
               "XDG_CACHE_HOME": os.path.join(self.home, ".cache"), "TMPDIR": "/tmp"}
        tz = self.conf.get("TIMEZONE")
        if tz and os.path.isfile(os.path.join("/usr/share/zoneinfo", tz)):
            env["TZ"] = tz
        errpath = os.path.join(self.work, "chrome.err")
        shell = 'exec "$0" "$@" 3<&%d 4>&%d %d<&- %d>&-' % (r_cmd, w_res, r_cmd, w_res)
        with open(errpath, "wb") as err:
            self.proc = subprocess.Popen(["/bin/bash", "-c", shell, self.chrome] + args, pass_fds=(r_cmd, w_res), env=env,
                                         stdin=DEVNULL, stdout=DEVNULL, stderr=err, start_new_session=True)
        os.close(r_cmd)
        os.close(w_res)
        self.cdp = CDP(w_cmd, r_res)
        try:
            self.version = self.cdp.send("Browser.getVersion", timeout=40).get("product", "")
        except CDPError:
            time.sleep(0.5)
            self._kill()
            with open(errpath, encoding="utf-8", errors="replace") as fh:
                tail = [l.strip() for l in fh.read().splitlines() if l.strip()][-4:]
            raise RuntimeError("浏览器没有启动：" + (" | ".join(l[:160] for l in tail) or "原因不明"))

    def goto(self, url, wait=40):
        try:
            r = self.cdp.send("Page.navigate", {"url": url}, self.sid, timeout=wait)
        except CDPError as exc:
            return "error " + str(exc)[:60]
        if r.get("errorText"):
            return "error " + r["errorText"]
        end = time.time() + wait
        while time.time() < end:
            try:
                if self.eval("document.readyState", 5) == "complete":
                    return "ok"
            except CDPError:
                pass
            time.sleep(0.5)
        return "slow"

    def eval(self, expr, timeout=25):
        r = self.cdp.send("Runtime.evaluate", {"expression": expr, "returnByValue": True, "awaitPromise": True}, self.sid, timeout=timeout)
        if r.get("exceptionDetails"):
            return None
        return (r.get("result") or {}).get("value")

    def wheel(self):
        try:
            self.cdp.send("Input.dispatchMouseEvent", {"type": "mouseWheel", "x": 683, "y": 400, "deltaX": 0,
                                                       "deltaY": random.randint(250, 800)}, self.sid, timeout=5)
        except CDPError:
            pass

    def _kill(self):
        if self.cdp:
            self.cdp.close()
        if self.proc and self.proc.poll() is None:
            for sig in (signal.SIGTERM, signal.SIGKILL):
                try:
                    os.killpg(self.proc.pid, sig)
                except (ProcessLookupError, PermissionError):
                    break
                try:
                    self.proc.wait(5)
                    break
                except subprocess.TimeoutExpired:
                    continue

    def close(self):
        if self.cdp and not self.cdp.closed:
            try:
                self.cdp.send("Browser.close", timeout=6)   # lets Chromium write its profile out
                self.proc.wait(8)
            except (CDPError, subprocess.TimeoutExpired):
                pass
        self._kill()
        if self.proc:
            try:
                os.killpg(self.proc.pid, signal.SIGTERM)   # helpers that outlived the browser, if any
            except (ProcessLookupError, PermissionError):
                pass
        if self.xvfb and self.xvfb.poll() is None:
            self.xvfb.terminate()
            try:
                self.xvfb.wait(5)
            except subprocess.TimeoutExpired:
                self.xvfb.kill()


def start_xvfb():
    for n in range(99, 160):
        if os.path.exists("/tmp/.X11-unix/X%d" % n) or os.path.exists("/tmp/.X%d-lock" % n):
            continue
        p = subprocess.Popen(["Xvfb", ":%d" % n, "-screen", "0", "1366x768x24", "-nolisten", "tcp", "-nolisten", "local", "-noreset"],
                             stdin=DEVNULL, stdout=DEVNULL, stderr=DEVNULL, start_new_session=True)
        for _ in range(60):
            if os.path.exists("/tmp/.X11-unix/X%d" % n):
                return p, n
            if p.poll() is not None:
                break
            time.sleep(0.1)
        if p.poll() is None:
            p.kill()
    raise RuntimeError("虚拟显示器 Xvfb 没有启动")


# ---------------------------------------------------------------------------------------------- one run
def page_list(conf):
    if conf.get("PAGES", "").strip():
        return conf["PAGES"].split()
    cc = (conf.get("COUNTRY") or "US").upper()
    return ["https://www.instagram.com/explore/locations/%s/" % cc, "https://www.facebook.com/events/"] + conf.get("EXTRA_PAGES", "").split()


def short(url):
    return url.replace("https://", "").replace("www.", "").rstrip("/")[:60]


def prepare_profile(profile, lang):
    default = os.path.join(profile, "Default")
    os.makedirs(default, 0o700, exist_ok=True)
    for name in ("SingletonLock", "SingletonSocket", "SingletonCookie"):   # left behind if a run was killed
        try:
            os.unlink(os.path.join(profile, name))
        except OSError:
            pass
    prefs = os.path.join(default, "Preferences")
    if not os.path.exists(prefs):
        base = lang.split("-")[0]
        with open(prefs, "w", encoding="utf-8") as fh:
            json.dump({"intl": {"accept_languages": "%s,%s" % (lang, base), "selected_languages": "%s,%s" % (lang, base)},
                       "credentials_enable_service": False, "profile": {"password_manager_enabled": False},
                       "translate": {"enabled": False}, "browser": {"has_seen_welcome_page": True}}, fh)


def one_run(conf, mode):
    res = {"ts": int(time.time()), "when": time.strftime("%Y-%m-%d %H:%M"), "mode": mode}
    os.makedirs(STATE, 0o700, exist_ok=True)
    lock = open(os.path.join(STATE, "run.lock"), "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        lock.close()
        res["skipped"] = "上一次还没跑完"
        return res
    work = tempfile.mkdtemp(prefix="run-", dir=RUNTIME or None)
    lang = conf.get("LANGUAGE") or "en-US"
    profile, home = os.path.join(STATE, "profile"), os.path.join(STATE, "home")
    os.makedirs(home, 0o700, exist_ok=True)
    prepare_profile(profile, lang)
    b = None
    try:
        b = Browser(conf, profile, home, work)
        b.start()
        res["browser"] = b.version
        if b.no_sandbox:
            res["sandbox"] = "off"
        st = b.goto(TRACE_URL, 30)
        txt = b.eval("document.body ? document.body.innerText : ''") or ""
        kv = dict(line.split("=", 1) for line in txt.splitlines() if "=" in line)
        res["exit_ip"], res["exit_loc"] = kv.get("ip"), kv.get("loc")
        if not res["exit_ip"]:
            res["error"] = "出口检测失败（%s）" % st
            return res
        t0 = time.time()
        st = b.goto(VERDICT_URL)
        v = {}
        for _ in range(3):
            time.sleep(5)
            try:
                v = b.eval(VERDICT_JS) or {}
            except CDPError:
                v = {}
            if v.get("cc"):
                break
        res.update(meta_cc=v.get("cc"), url_cc=v.get("url_cc"), webdriver=v.get("webdriver"), lang=v.get("lang"), tz=v.get("tz"))
        if not v.get("cc"):
            res["error"] = "没读到 Meta 的判定（%s，%s）" % (st, (v.get("title") or "")[:40])
        if mode == "check":
            return res
        pages = page_list(conf)
        random.shuffle(pages)
        try:
            total = min(1800, max(60, int(conf.get("RUN_SECONDS") or 300)))
        except ValueError:
            total = 300
        seen = []
        for i, url in enumerate(pages):
            st = b.goto(url)
            seen.append(short(url) if st == "ok" else "%s (%s)" % (short(url), st))
            stay = 5 if mode == "quick" else max(10, (total - (time.time() - t0)) / (len(pages) - i))
            end = time.time() + stay
            while time.time() < end:
                time.sleep(min(max(0, end - time.time()), 2 if mode == "quick" else random.uniform(6, 14)))
                if time.time() < end:
                    b.wheel()
        res["pages"] = seen
        res["secs"] = int(time.time() - t0)
        return res
    except Exception as exc:
        res["error"] = "%s：%s" % (type(exc).__name__, str(exc)[:200])
        return res
    finally:
        if b:
            b.close()
        shutil.rmtree(work, ignore_errors=True)
        lock.close()


def cmd_run(conf, mode):
    res = one_run(conf, mode)
    line = json.dumps(res, ensure_ascii=False)
    with open(os.path.join(STATE, "runs.jsonl"), "a", encoding="utf-8") as fh:
        fh.write(line + "\n")
    print("@@ " + line, flush=True)
    return 0 if res.get("meta_cc") or res.get("skipped") else 1


# ---------------------------------------------------------------------------------------------- results, report
def load_runs():
    out = []
    try:
        with open(os.path.join(STATE, "runs.jsonl"), encoding="utf-8") as fh:
            for line in fh:
                try:
                    r = json.loads(line)
                except ValueError:
                    continue
                if isinstance(r, dict):
                    out.append(r)
    except OSError:
        pass
    return out


def describe(r):
    if r.get("meta_cc"):
        return label(r["meta_cc"])
    if r.get("skipped"):
        return "没跑：" + r["skipped"]
    return "没测成：" + str(r.get("error") or "原因不明")


def cmd_status(n=12):
    runs = load_runs()
    if not runs:
        print("还没有运行记录")
        return 0
    for r in runs[-n:]:
        print("%s  %-5s  出口 %-15s  %s" % (r.get("when", "?"), r.get("mode", "run"), r.get("exit_ip") or "-", describe(r)))
    return 0


def compose(conf, runs, memo):
    new = [r for r in runs if r.get("ts", 0) > memo.get("last_ts", 0)]
    verdicts = [r["meta_cc"] for r in new if r.get("meta_cc")]
    last = verdicts[-1] if verdicts else None
    before = memo.get("last_cc")
    if not new:
        head = "这段时间没有新的运行记录（定时器没跑？）"
    elif not last:
        head = "这段时间没测到判定"
    elif before and last != before:
        head = "变了：%s → %s" % (label(before), label(last)) + (" 🎉" if last == (conf.get("COUNTRY") or "").upper() else "")
    elif before:
        head = "还是 %s" % label(last)
    else:
        head = "判定是 %s" % label(last)
    lines = ["🧭 Meta 判定日报 · %s" % (conf.get("LABEL") or socket.gethostname()), head]
    ips = sorted({r["exit_ip"] for r in new if r.get("exit_ip")})
    if ips:
        lines.append("出口 " + " / ".join(ips) + ("（应在 %s）" % label(conf["COUNTRY"].upper()) if conf.get("COUNTRY") else ""))
    for r in new[-6:]:
        lines.append("%s　%s" % (str(r.get("when", ""))[5:], describe(r)))
    done = [r for r in runs if r.get("meta_cc")]
    if done:
        lines.append("从 %s 起共测到 %d 次判定" % (str(done[0].get("when", ""))[5:10], len(done)))
    last_ts = max([r.get("ts", 0) for r in new] or [memo.get("last_ts", 0)])
    return "\n".join(lines), last, last_ts


def tg_call(conf, method, payload, timeout=25):
    token = conf.get("TG_BOT_TOKEN", "")
    req_body = json.dumps(payload).encode()
    url = "https://api.telegram.org/bot%s/%s" % (token, method)
    orig = socket.getaddrinfo
    last = None
    for v4_only in (False, True):   # a broken IPv6 route is common on small boxes: try once more over IPv4
        if v4_only:
            socket.getaddrinfo = lambda host, port, family=0, *a, **kw: orig(host, port, socket.AF_INET, *a, **kw)
        try:
            req = urllib.request.Request(url, data=req_body, headers={"Content-Type": "application/json"})
            with urllib.request.urlopen(req, timeout=timeout) as r:
                return json.load(r)
        except urllib.error.HTTPError as exc:   # Telegram answers errors as JSON too; never print the URL (it holds the token)
            try:
                return json.load(exc)
            except Exception:
                raise SystemExit("Telegram 返回 HTTP %s" % exc.code)
        except Exception as exc:
            last = exc
        finally:
            socket.getaddrinfo = orig
    raise SystemExit("连不上 Telegram：%s" % type(last).__name__)


def tg_ready(conf):
    return bool(conf.get("TG_BOT_TOKEN") and conf.get("TG_CHAT_ID"))


def cmd_report(conf, dry, force):
    memo_path = os.path.join(STATE, "report.json")
    memo = {}
    try:
        with open(memo_path, encoding="utf-8") as fh:
            memo = json.load(fh)
    except (OSError, ValueError):
        pass
    today = time.strftime("%Y-%m-%d")
    if memo.get("day") == today and not (dry or force):
        print("今天已经发过日报")
        return 0
    runs = [r for r in load_runs() if r.get("mode", "run") == "run"]
    text, last, last_ts = compose(conf, runs, memo)
    if dry or not tg_ready(conf):
        print(text)
        if not dry:
            print("（没配置 TG_BOT_TOKEN / TG_CHAT_ID，只打印不发送）")
        return 0
    silent = bool(memo.get("day")) and (last is None or last == memo.get("last_cc"))
    ans = tg_call(conf, "sendMessage", {"chat_id": conf["TG_CHAT_ID"], "text": text, "disable_notification": silent})
    if not ans.get("ok"):
        raise SystemExit("Telegram 没收下：%s" % str(ans.get("description"))[:160])
    memo.update(day=today, last_ts=last_ts, sent=int(time.time()), message_id=(ans.get("result") or {}).get("message_id"))
    if last:
        memo["last_cc"] = last
    tmp = memo_path + ".new"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(memo, fh, ensure_ascii=False)
    os.replace(tmp, memo_path)
    print("已发送（%s）" % ("静音" if silent else "响铃"))
    return 0


def cmd_tg_test(conf, send):
    if not tg_ready(conf):
        raise SystemExit("配置里 TG_BOT_TOKEN 和 TG_CHAT_ID 要都填上")
    me = tg_call(conf, "getMe", {})
    if not me.get("ok"):
        raise SystemExit("Bot Token 不对：%s" % str(me.get("description"))[:160])
    print("机器人：@%s" % (me.get("result") or {}).get("username"))
    if send:
        ans = tg_call(conf, "sendMessage", {"chat_id": conf["TG_CHAT_ID"], "text": "meta-geo-fix 测试消息：能收到就说明日报配置没问题",
                                            "disable_notification": True})
        if not ans.get("ok"):
            raise SystemExit("发不出去：%s（先在 Telegram 里给机器人发一句 /start）" % str(ans.get("description"))[:160])
        print("测试消息已发出")
    return 0


def main():
    args = sys.argv[1:]
    conf_path = None
    if "--conf" in args:
        i = args.index("--conf")
        conf_path = args[i + 1] if i + 1 < len(args) else None
        del args[i:i + 2]
    cmd = args[0] if args else "status"
    conf = load_conf(conf_path)
    os.umask(0o077)
    if cmd in ("run", "quick", "check"):
        return cmd_run(conf, cmd)
    if cmd == "report":
        return cmd_report(conf, "--dry-run" in args, "--force" in args)
    if cmd == "status":
        return cmd_status(int(args[1]) if len(args) > 1 and args[1].isdigit() else 12)
    if cmd == "tg-test":
        return cmd_tg_test(conf, "--send" in args)
    if cmd == "conf-get" and len(args) > 1:
        print(conf.get(args[1], ""))
        return 0
    if cmd == "version":
        print(VERSION)
        return 0
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main())
META_GEO_PY_EOF
  chmod 644 "$OPT/meta_geo.py"
  if [ -f "$0" ] && [ "$(readlink -f "$0")" != "$OPT/meta-geo-fix.sh" ]; then install -m 755 "$0" "$OPT/meta-geo-fix.sh"; fi
}

lang_for() {
  case "$1" in
    US) echo en-US ;; CA) echo en-CA ;; GB) echo en-GB ;; AU) echo en-AU ;; NZ) echo en-NZ ;; IE) echo en-IE ;;
    SG) echo en-SG ;; IN) echo en-IN ;; PH) echo en-PH ;; ZA) echo en-ZA ;; JP) echo ja-JP ;; KR) echo ko-KR ;;
    TW) echo zh-TW ;; HK) echo zh-HK ;; MO) echo zh-MO ;; DE) echo de-DE ;; AT) echo de-AT ;; CH) echo de-CH ;;
    FR) echo fr-FR ;; NL) echo nl-NL ;; ES) echo es-ES ;; IT) echo it-IT ;; PT) echo pt-PT ;; BR) echo pt-BR ;;
    MX) echo es-MX ;; RU) echo ru-RU ;; TR) echo tr-TR ;; TH) echo th-TH ;; VN) echo vi-VN ;; ID) echo id-ID ;;
    MY) echo ms-MY ;; PL) echo pl-PL ;; SE) echo sv-SE ;; *) echo en-US ;;
  esac
}

write_config() {
  if [ -f "$CONF" ]; then say "沿用已有配置 $CONF"; return 0; fi
  local proxy="${PROXY:-}" geo cc tz city lang tok="${TG_BOT_TOKEN:-}" chat="${TG_CHAT_ID:-}"
  say "检测本机出口位置（ip-api.com）…"
  geo=$(curl -fsS -m 12 ${proxy:+-x "$proxy"} 'http://ip-api.com/json/?fields=status,query,countryCode,city,timezone' 2>/dev/null || true)
  read -r cc tz city <<<"$(printf '%s' "$geo" | python3 -I -c '
import sys, json
try:
    d = json.load(sys.stdin)
except Exception:
    d = {}
ok = d.get("status") == "success"
print(d.get("countryCode") or "US" if ok else "US", d.get("timezone") or "UTC" if ok else "UTC", (d.get("city") or "?").replace(" ", "_") if ok else "?")')"
  [ -f "/usr/share/zoneinfo/$tz" ] || tz=UTC
  lang=$(lang_for "$cc")
  say "出口在 $city, $cc；时区 $tz；浏览器语言 $lang"
  if [ -z "$tok" ] && [ -t 0 ]; then
    read -r -p "Telegram Bot Token（不要日报就直接回车）: " tok || true
    if [ -n "$tok" ]; then read -r -p "Telegram Chat ID（你自己的数字 ID）: " chat || true; fi
  fi
  if [ -n "$tok" ] && ! [[ "$tok" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]]; then warn "Bot Token 格式不对，先留空"; tok=""; fi
  if [ -n "$chat" ] && ! [[ "$chat" =~ ^-?[0-9]+$ ]]; then warn "Chat ID 应该是数字，先留空"; chat=""; fi
  if [ -n "$proxy" ] && ! [[ "$proxy" =~ ^(socks5|http)://[A-Za-z0-9.:_\[\]-]+$ ]]; then warn "PROXY 只支持不带密码的 socks5://主机:端口 或 http://主机:端口，先留空"; proxy=""; fi
  ( umask 077
    cat > "$CONF" <<EOF
# meta-geo-fix 配置。改完运行 bash $OPT/meta-geo-fix.sh install 生效（只改 Telegram 两项不用重装）
# 安装时检测到的出口：$city, $cc

# 经代理出网（留空 = 用本机 IP）。只支持不带密码的 socks5://主机:端口 或 http://主机:端口
PROXY="$proxy"

# 用本机哪个地址出网：4 = 只用 IPv4（默认）；both = 浏览器自己挑（双栈机器上访问 Meta 多半走 IPv6，纠的就是 IPv6 了）
# 设了 PROXY 时这一项不起作用；出口检测报 ERR_NAME_NOT_RESOLVED（DNS 只有 IPv6）时改成 both
IP_FAMILY="4"

# 这个 IP 应该在的国家（两位代码）、所在地时区、浏览器语言
COUNTRY="$cc"
TIMEZONE="$tz"
LANGUAGE="$lang"

# 每天运行的时刻（上面 TIMEZONE 的当地时间，空格分开）和每次时长（秒）
RUN_TIMES="10:10 20:20"
RUN_SECONDS="300"

# 访问哪些 Meta 公开页面（网址空格分开）。PAGES 留空 = 默认：Instagram 本国地点目录 + Facebook 活动页
# EXTRA_PAGES = 在默认之外再加的，比如 IP 所在城市的市政府 / 球队 / 景点的 Facebook、Instagram 主页
PAGES=""
EXTRA_PAGES=""

# Telegram 日报（可选，两项都填才发）。机器人找 @BotFather 创建；Chat ID 可以问 @userinfobot
# 填好后先在 Telegram 里给你的机器人发一句 /start
TG_BOT_TOKEN="$tok"
TG_CHAT_ID="$chat"
REPORT_TIME="21:30"
REPORT_TZ="Asia/Shanghai"
LABEL="$(hostname)"

# 浏览器（留空自动找）；沙盒：auto = 起不来时自动关沙盒重试，0 = 一直开，1 = 一直关
CHROME=""
CHROME_NO_SANDBOX="auto"
EOF
  )
}

hardening() {
  cat <<'EOF'
UMask=0077
Environment=PYTHONDONTWRITEBYTECODE=1
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
LockPersonality=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
EOF
}

write_units() {
  local tz times rt rtz t oncal="" rcal af
  tz=$(conf_get TIMEZONE); times=$(conf_get RUN_TIMES); rt=$(conf_get REPORT_TIME); rtz=$(conf_get REPORT_TZ)
  [ -n "$tz" ] && [ -f "/usr/share/zoneinfo/$tz" ] || tz=""
  [ -n "$rtz" ] && [ -f "/usr/share/zoneinfo/$rtz" ] || rtz=""
  if [ -n "$tz$rtz" ] && ! systemd-analyze calendar "*-*-* 10:10:00 ${tz:-$rtz}" >/dev/null 2>&1; then
    warn "这个 systemd 不支持带时区的定时，改用服务器本地时间"; tz=""; rtz=""
  fi
  [ -n "$times" ] || times="10:10 20:20"
  for t in $times; do
    [[ "$t" =~ ^([01]?[0-9]|2[0-3]):[0-5][0-9]$ ]] || die "RUN_TIMES 里的 \"$t\" 不是 时:分"
    oncal+="OnCalendar=*-*-* $t:00${tz:+ $tz}"$'\n'
  done
  [[ "$rt" =~ ^([01]?[0-9]|2[0-3]):[0-5][0-9]$ ]] || rt="21:30"
  rcal="OnCalendar=*-*-* $rt:00${rtz:+ $rtz}"
  # 只放行一种地址族，浏览器就只能从那个地址出去（它的 IPv6 探测失败后会自动只用 IPv4，反之亦然）
  case "$(conf_get IP_FAMILY)" in
    both|auto|6) af="AF_INET AF_INET6 AF_UNIX AF_NETLINK" ;;
    *) af="AF_INET AF_UNIX AF_NETLINK" ;;
  esac
  [ -z "$(conf_get PROXY)" ] || af="AF_INET AF_INET6 AF_UNIX AF_NETLINK"

  { cat <<EOF
[Unit]
Description=meta-geo-fix (%i)：以本机 IP 访问 Meta 公开页面，记录 Meta 给这个 IP 的国家判定
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
User=$APP
Group=$APP
ExecStart=/usr/bin/python3 -I $OPT/meta_geo.py %i
StateDirectory=$APP
StateDirectoryMode=0700
RuntimeDirectory=$APP-%i
RuntimeDirectoryMode=0700
TimeoutStartSec=40min
MemoryMax=900M
TasksMax=512
CPUQuota=100%
Nice=10
RestrictAddressFamilies=$af
EOF
    hardening; } > "$U/$APP@.service"

  { cat <<EOF
[Unit]
Description=meta-geo-fix 日报：把最近的判定用 Telegram 发给你（一天最多一条）
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
User=$APP
Group=$APP
ExecStart=/usr/bin/python3 -I $OPT/meta_geo.py report
StateDirectory=$APP
StateDirectoryMode=0700
TimeoutStartSec=3min
MemoryMax=128M
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
EOF
    hardening; } > "$U/$APP-report.service"

  cat > "$U/$APP.timer" <<EOF
[Unit]
Description=meta-geo-fix：每天定时运行（时刻见 /etc/meta-geo-fix.conf 的 RUN_TIMES）

[Timer]
${oncal}RandomizedDelaySec=15min
AccuracySec=1min
Unit=$APP@run.service

[Install]
WantedBy=timers.target
EOF

  cat > "$U/$APP-report.timer" <<EOF
[Unit]
Description=meta-geo-fix：每天一次 Telegram 日报

[Timer]
$rcal
AccuracySec=1min
Unit=$APP-report.service

[Install]
WantedBy=timers.target
EOF
  chmod 644 "$U/$APP@.service" "$U/$APP-report.service" "$U/$APP.timer" "$U/$APP-report.timer"
}

cmd_install() {
  need_root
  install_deps
  id -u "$APP" >/dev/null 2>&1 || useradd --system --home-dir "$STATE" --no-create-home --shell /usr/sbin/nologin "$APP"
  write_program
  write_config
  chown root:"$APP" "$CONF"; chmod 640 "$CONF"
  write_units
  systemctl daemon-reload
  systemctl enable --now "$APP.timer" >/dev/null
  if [ -n "$(conf_get TG_BOT_TOKEN)" ] && [ -n "$(conf_get TG_CHAT_ID)" ]; then
    systemctl enable --now "$APP-report.timer" >/dev/null; say "Telegram 日报：已开启"
  else
    systemctl disable --now "$APP-report.timer" >/dev/null 2>&1 || true; say "Telegram 日报：没配置（想要就填 $CONF 里的 TG 两项，再运行 install）"
  fi
  say "装好了。定时器："
  systemctl list-timers "$APP*" --no-pager | sed -n '1,3p'
  say "下一步：bash $OPT/meta-geo-fix.sh quick  （试跑一次，约 1 分钟）"
}

start_and_show() {
  need_root; need_installed
  local unit="$APP@$1.service"
  [ "$1" = run ] && say "完整运行约 5～6 分钟，跑完显示结果（Ctrl+C 不会打断后台运行）…"
  systemctl start "$unit" || true
  { journalctl -u "$unit" -n 40 -o cat --no-pager | grep -E '^@@ ' | tail -n 1 | sed 's/^@@ //' || true; } | python3 -I -c '
import sys, json
for line in sys.stdin:
    r = json.loads(line)
    keys = ["when", "mode", "exit_ip", "exit_loc", "meta_cc", "lang", "tz", "webdriver", "sandbox", "pages", "secs", "skipped", "error"]
    for k in keys:
        if k in r and r[k] not in (None, "", []):
            print("  %-9s %s" % (k, r[k] if not isinstance(r[k], list) else ", ".join(r[k])))'
  echo "  （exit_loc = Cloudflare 看到的出口国家；meta_cc = Meta 认为这个 IP 在哪个国家）"
}

cmd_uninstall() {
  need_root
  systemctl disable --now "$APP.timer" "$APP-report.timer" >/dev/null 2>&1 || true
  systemctl stop "$APP@run.service" "$APP@quick.service" "$APP@check.service" "$APP-report.service" >/dev/null 2>&1 || true
  rm -f "$U/$APP@.service" "$U/$APP-report.service" "$U/$APP.timer" "$U/$APP-report.timer"
  systemctl daemon-reload
  rm -rf "$OPT"
  if [ "${1:-}" = purge ]; then
    rm -rf "$STATE" "/var/lib/private/$APP" "$CONF"
    id -u "$APP" >/dev/null 2>&1 && userdel "$APP" 2>/dev/null || true
    say "已全部删除（程序、定时器、配置、结果、系统用户）"
  else
    say "已停用并删除程序；配置 $CONF 和结果 $STATE 还在（彻底删除用 purge）"
  fi
}

case "${1:-}" in
  install)   cmd_install ;;
  quick|check|run) start_and_show "$1" ;;
  status)    need_root; need_installed; systemctl list-timers "$APP*" --no-pager | sed -n '1,3p'; echo; py status 12 ;;
  report)    need_root; need_installed
             case "${2:-}" in
               --dry-run) py report --dry-run ;;
               --force)   systemd-run --wait --pipe --collect --quiet -p User="$APP" -p Group="$APP" -p StateDirectory="$APP" \
                            -p PrivateTmp=yes -p ProtectSystem=strict -p ProtectHome=yes -p NoNewPrivileges=yes \
                            /usr/bin/python3 -I "$OPT/meta_geo.py" report --force ;;
               *)         systemctl start "$APP-report.service" || true
                          journalctl -u "$APP-report.service" -n 4 -o cat --no-pager | grep -v -E '^(Starting|Finished|.*Deactivated)' | tail -n 2 ;;
             esac ;;
  tg-test)   need_root; need_installed; py tg-test ${2:+"$2"} ;;
  uninstall) cmd_uninstall ;;
  purge)     cmd_uninstall purge ;;
  *)         sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//' ;;
esac
