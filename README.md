# meta-geo-fix · Meta IP 纠偏

每天定时用一个真实的 Chromium、以本机 IP 访问 Meta 的公开页面（不登录），并记录 Meta 给这个 IP 的国家判定。可选每天一条 Telegram 日报。

适用情况：各家 IP 库都显示正确的国家，Meta（Facebook / Instagram）却把这个 IP 判成别的国家，常见的是“送中”，即判成 CN。

> **效果未经验证。** Meta 判断一个 IP 在哪里，主要依据它自己的用户数据（用过这个 IP 的登录用户的定位、语言、时区），不看 IP 库。不登录的访问只能算弱信号。
>
> 作者自己一个被判成 CN 的 IP 从 2026-12-04 开始跑，到 12-07 共完整运行 5 次，判定仍然是 CN，目前没看到效果。
>
> 建议先把它当成“每天自动查一次 Meta 判定，顺带养一养 IP”的小工具，不要期望太高。如果跑出了效果，欢迎开 Issue 告诉我。

## 它做什么

- 每天运行两次（默认是 IP 所在地时间 10:10 和 20:20，每次随机延后 0～15 分钟），每次约 5 分钟
- 在 Xvfb 虚拟显示器里开一个真的 Chromium，先确认出口 IP
- 打开 Meta 广告库，读出 Meta 给这个 IP 的国家判定（页面里的 `AdsCurrentUser.countryCode`）
- 再用 IP 所在地的语言和时区访问几个 Meta 公开页面。默认是 Instagram 本国地点目录和 Facebook 活动页，也可以自己添加本地的主页
- 每次运行的结果记一行日志（`/var/lib/meta-geo-fix/runs.jsonl`）。可选每天一条 Telegram 日报，判定有变化时会响铃

## 它不做什么

- 不登录任何账号，不发送定位
- 不伪装成真人（`navigator.webdriver` 保持 true），访问频率也很低

## 要求

- Debian 11/12/13，或 Ubuntu 20.04 及以上（仅 amd64，会安装 Google Chrome 官方 deb。Ubuntu 的 Chromium 只有 snap 版，这里用不了）
- root、systemd
- 内存建议 1G 以上（浏览器单次峰值约 500M）
- 只用 Python 3.8+ 标准库，不需要 pip

## 安装

建议先打开脚本看一遍再运行：

```bash
wget -O meta-geo-fix.sh https://raw.githubusercontent.com/zhangjm88/meta-geo-fix/v1.0.0/meta-geo-fix.sh
echo "698d3a79e3a51188fd100316e915d073ea3aed17ee2845dcc9f542e6b95a1a28  meta-geo-fix.sh" | sha256sum -c
bash meta-geo-fix.sh install
bash /opt/meta-geo-fix/meta-geo-fix.sh quick
```

安装时会通过 ip-api.com 自动检测出口所在的国家、时区和语言，然后询问是否开启 Telegram 日报：需要就填 Bot Token 和你的 Chat ID，不需要直接回车。最后一行是试跑一次，约 1 分钟，会显示出口 IP 和 Meta 的判定。

也可以用环境变量预先填好，跳过交互：

```bash
TG_BOT_TOKEN="<你的 Bot Token>" TG_CHAT_ID="<你的 Chat ID>" bash meta-geo-fix.sh install
```

如果 python3、Xvfb 和 Chromium 已经自己装好，可以加 `SKIP_DEPS=1` 跳过 apt。

## 常用命令

安装完成后，脚本位于 `/opt/meta-geo-fix/meta-geo-fix.sh`：

| 命令 | 作用 |
| --- | --- |
| `quick` | 试跑一次（约 1 分钟，不计入日报） |
| `check` | 只查看 Meta 当前的判定（约 30 秒） |
| `run` | 完整运行一次（约 5 分钟） |
| `status` | 查看定时器和最近的结果 |
| `report --dry-run` | 预览日报内容 |
| `tg-test --send` | 检查 Telegram 配置，并发送一条测试消息 |
| `uninstall` | 停用并删除程序（保留配置和结果） |
| `purge` | 全部删除（程序、定时器、配置、结果、系统用户） |

## 配置

配置文件是 `/etc/meta-geo-fix.conf`。修改后再运行一次 `install` 即可生效；只改 Telegram 两项则不需要重装。

- `IP_FAMILY`：默认 `4`，只用 IPv4。双栈机器上，浏览器访问 Meta 多半走 IPv6；想纠正 IPv6 的判定，就改成 `both`
- `PROXY`：经代理出网，只支持不带密码的 `socks5://主机:端口` 或 `http://主机:端口`。可以用来在另一台机器上纠正落地机的 IP
- `COUNTRY` / `TIMEZONE` / `LANGUAGE`：安装时自动填好，一般不用改
- `RUN_TIMES` / `RUN_SECONDS`：每天几点运行（按 `TIMEZONE` 的当地时间）、每次运行多久
- `EXTRA_PAGES`：额外访问的页面，比如 IP 所在城市的市政府、球队、景点的 Facebook / Instagram 主页
- `TG_BOT_TOKEN` / `TG_CHAT_ID` / `REPORT_TIME` / `REPORT_TZ`：Telegram 日报，默认北京时间 21:30 发送

## 实现方式

- `meta-geo-fix.sh` 是单文件安装器，内嵌一个 Python 程序（安装到 `/opt/meta-geo-fix/meta_geo.py`），通过 `--remote-debugging-pipe` 用 DevTools 协议控制浏览器
- 程序以独立的系统用户 `meta-geo-fix` 运行，由 systemd 定时器触发。服务启用了 `ProtectSystem=strict`、`NoNewPrivileges` 等加固选项，内存上限 900M
- `IP_FAMILY="4"` 通过 systemd 的 `RestrictAddressFamilies` 禁用 IPv6 来实现

## 测试情况

已在 Debian 上测试过以下流程：安装 → 试跑 → 查看状态 → 预览日报 → `purge`（确认全部删除干净）。

Ubuntu 上安装 Google Chrome 的分支还没有在真机上测试过。如果遇到问题，欢迎提 Issue。

## 卸载

```bash
bash /opt/meta-geo-fix/meta-geo-fix.sh purge
```

## 许可证

[MIT](LICENSE)
