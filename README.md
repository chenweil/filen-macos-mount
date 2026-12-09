# 把 Filen 云盘挂成 macOS 本地目录：从踩坑到开机自动挂载

不了解 Filen 是什么的可以先看另一帖：[Filen 是什么](https://linux.sb/topic/38444)

[Filen](https://filen.io) 是端到端加密网盘，官方桌面端只做双向同步，没有“挂载”这个选项。折腾了一天之后，现在我的 `~/Filen` 是一个真正的本地目录：`ls`、`cp`、Finder、编辑器直接打开都行，还能开机自动挂载，进程崩了会自己爬起来。

这篇把每一步、每个报错原文和背后的原因都写下来，照着做可以复现。配套两个脚本（安装 + 看门狗）附在帖子末尾的链接里。

---

## 一、最终效果与验证环境

| 项 | 值 |
|---|---|
| 系统 | macOS 26.7.2（Apple Silicon） |
| FUSE 实现 | FUSE-T 1.2.9（FSKit 版，无 kext），扩展 `org.fuset.fskit-srv.module(0.1.3)` |
| Filen CLI | `@filen/cli` v0.0.39（npm 全局安装） |
| 挂载形态 | `localhost:/Filen on ~/Filen (nfs, nodev, nosuid)` |
| 登录凭据缓存 | `~/.filen-cli/.filen-cli-keep-me-logged-in` |
| 自启动 | LaunchAgent `com.<你的用户名>.filen-mount` |
| 自愈 | 看门狗 LaunchAgent，每 5 分钟查一次挂载 |

版本号以后会变，但判断标准不变：`/Applications/fuse-t.app` 存在 + `pluginkit` 能看到 `org.fuset` + `filen --version` 不是 `0.0.0`。

前置条件：

- macOS 15 及以上（FUSE-T 走 FSKit；更老的系统可以用 macFUSE，本文未覆盖）
- Homebrew、Node.js + npm
- 一个 Filen 账号（免费 10 GB）
- 一次 Mac 管理员密码（安装 FUSE-T 的 pkg）

---

## 二、快速开始

先把两个脚本拿下来（仓库里只有这几个文件，clone 到哪都行）：

```bash
cd ~
git clone https://github.com/chenweil/filen-macos-mount.git
cd filen-macos-mount
```

不想用 git 就直接存两个文件到同一个目录：

```bash
mkdir -p ~/filen-macos-mount && cd ~/filen-macos-mount
curl -LO https://raw.githubusercontent.com/chenweil/filen-macos-mount/main/filen-macos-setup.sh
curl -LO https://raw.githubusercontent.com/chenweil/filen-macos-mount/main/filen-mount-watchdog.sh
chmod +x filen-macos-setup.sh filen-mount-watchdog.sh
```

**本节和后面所有 `bash filen-macos-*.sh` / `bash filen-mount-watchdog.sh` 都在这个目录里执行。** 不想看过程就这样：

```bash
bash filen-macos-setup.sh --dry-run     # 先看会执行什么，不改系统
bash filen-macos-setup.sh               # 正式安装：装 FUSE-T、装 CLI、登录、写 LaunchAgent
bash filen-mount-watchdog.sh --install  # 装看门狗（强烈建议）
```

可选参数：

```bash
bash filen-macos-setup.sh ~/Cloud       # 换挂载点，必须在 $HOME 之下
bash filen-macos-setup.sh --uninstall   # 停自启 + 卸载挂载
bash filen-mount-watchdog.sh --status   # 看挂载状态 / 失败计数 / 最近日志
```

脚本是幂等的：装过的跳过，登录过的不会再问。下面是每一步手动版，以及“为什么必须这么写”。如果觉得自己一步步来更放心，可以完全跳过脚本，从第三节开始手写。

---

## 三、安装 FUSE-T

```bash
brew install --cask fuse-t
```

这一步会弹 sudo 密码（cask 里是 `.pkg`，装到 `/Applications` 和 `/usr/local/lib`）。

验证时注意：**不要**去找 `/Library/Filesystems/fuse-t.fs`，新版 FUSE-T 走 FSKit，已经没有这个目录了。

```bash
ls -d /Applications/fuse-t.app                    # 应存在
pluginkit -m -A | grep org.fuset                  # 应看到 org.fuset.fskit-srv.module(0.1.3)
ls /usr/local/lib/libfuse-t.dylib                 # 应存在
```

如果挂载时报找不到 FUSE，去「系统设置 → 通用 → 登录项与扩展 → 文件系统扩展」确认 FUSE-T 已放行。

---

## 四、安装 Filen CLI（别用官方 curl 脚本）

官方产品页给的第一条命令是：

```bash
curl -sL https://filen.io/cli.sh | bash     # 在 macOS 上可能装到会崩的构建
```

实测这条脚本落下来的是 **Bun 打包的 `0.0.0` 构建**（`~/.filen-cli/bin/filen`，arm64 Mach-O，约 80 MB），`filen mount` 直接崩：

```
TypeError: Object is not a constructor (evaluating 'new H$.default({sdk:R,mountPoint:J.mountPoint})')
    at <anonymous> (src/app/featureInterfaces/driveMountingInterface.ts:33:30)
```

改用 npm：

```bash
npm install -g @filen/cli
filen --version          # 期望 Filen CLI v0.0.39
```

npm 版是纯 JS（`build/index.js`），没有打包 interop 的问题。

**还有一种“版本号对、却什么都跑不起来”的情况**：bun 单文件可执行程序会把 shell 里全局 `export` 的 `BUN_OPTIONS` 当成位置参数，于是每条命令都失败：

```
Unknown command or help topic: --preload=/path/to/xxx.js
```

临时绕过用 `env -u BUN_OPTIONS filen --version`；根治办法就是换 npm 版（node 脚本，完全不读 `BUN_OPTIONS`）。

**PATH 冲突**：如果之前跑过 curl 脚本，`~/.filen-cli/bin` 可能排在 PATH 前面，`filen` 仍然指向那个坏二进制：

```bash
which -a filen
mv ~/.filen-cli/bin/filen ~/.filen-cli/bin/filen.0.0.0-broken-bak
ln -s "$(npm config get prefix)/bin/filen" ~/.filen-cli/bin/filen
filen --version
```

顺带检查 shell 配置里有没有 `filen()` 包装函数：它会绕过 PATH 查找，卸载 CLI 之后变成死引用。

---

## 五、登录

数据目录规则：存在 `~/.filen-cli` 就优先用它，否则 macOS 用 `~/Library/Application Support/filen-cli`。本文统一按 `~/.filen-cli` 写。

```bash
filen whoami
```

按提示依次输入：

1. Filen 邮箱
2. 密码
3. 2FA 码（启用的话）
4. `Save credentials?` → 选 **y**（否则每次挂载都要重新登录）

验证：

```bash
filen --skip-update whoami       # 输出邮箱即成功
ls -a ~/.filen-cli               # 应看到 .filen-cli-keep-me-logged-in
```

---

## 六、挂载和读写验证

**挂载点必须在 `$HOME` 之下**，这是 CLI 的硬性限制，用 `/tmp/filen` 会被拒：

```
Error: Cannot mount to a directory outside of your user directory.
```

所以：

```bash
mkdir -p ~/Filen
filen mount ~/Filen
```

`filen mount` 是前台常驻进程，长期用要配自启（下一节）。临时测试就另开一个终端：

```bash
mount | grep -i filen
# localhost:/Filen on /Users/<你的用户名>/Filen (nfs, nodev, nosuid, mounted by <你的用户名>)

ls ~/Filen | head
df -h ~/Filen | tail -1
# localhost:/Filen    50Gi   2.1Gi    48Gi     5%     ← 50Gi 是账号配额
```

读写验证建议做一遍，只看 `ls` 证明不了写通道正常：

```bash
head -5 ~/Filen/某个小文件.md             # 读：应输出真实内容
echo "hello $(date)" > ~/Filen/_t.txt     # 写：走本地挂载
sleep 10
filen --skip-update cat /_t.txt           # 云端回读：内容应一致
filen --skip-update ls / | tr ' ' '\n' | grep _t
rm -f ~/Filen/_t.txt
```

注意：通过挂载点写入后，云端元数据有 5~10 秒缓存。这期间 `filen cat` 可能报 `No such cloud file`，先 `filen ls /` 强制刷新再读就有了，不是坏了。

---

## 七、开机自动挂载

思路是把 `node <cli> mount ~/Filen` 交给 launchd 托管：登录即跑，非正常退出就重拉。

先确认 node 用的是稳定路径（不要用 nvm 的版本目录，升级后就失效）：

```bash
command -v node          # 推荐 /opt/homebrew/bin/node
npm config get prefix    # npm 全局目录，例如 ~/.local
```

写入 `~/Library/LaunchAgents/com.<你的用户名>.filen-mount.plist`。下面模板里的 `<你的用户名>` 和 `.npm-global` **都是占位符**，换成你自己的：`echo $USER` 和 `npm config get prefix`（默认可能是 `~/.npm-global`、`~/.local` 或 `/opt/homebrew`，别照抄）：

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key><string>com.<你的用户名>.filen-mount</string>

	<key>ProgramArguments</key>
	<array>
		<string>/opt/homebrew/bin/node</string>
		<string>/Users/<你的用户名>/.npm-global/lib/node_modules/@filen/cli/build/index.js</string>
		<string>--skip-update</string>
		<string>mount</string>
		<string>/Users/<你的用户名>/Filen</string>
	</array>

	<key>RunAtLoad</key><true/>

	<!-- 只有非正常退出才重启，避免“用户主动停掉又被秒拉起来” -->
	<key>KeepAlive</key>
	<dict><key>SuccessfulExit</key><false/></dict>

	<key>ThrottleInterval</key><integer>60</integer>
	<key>ProcessType</key><string>Background</string>

	<key>StandardOutPath</key><string>/Users/<你的用户名>/.filen-cli/mount.log</string>
	<key>StandardErrorPath</key><string>/Users/<你的用户名>/.filen-cli/mount.err.log</string>
</dict>
</plist>
```

加载：

```bash
launchctl bootout   gui/$(id -u)/com.<你的用户名>.filen-mount 2>/dev/null || true
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.<你的用户名>.filen-mount.plist
sleep 10
launchctl print gui/$(id -u)/com.<你的用户名>.filen-mount | grep -E 'state|pid'
mount | grep -i filen
```

预期 `state = running`，mount 表里出现 `localhost:/Filen on .../Filen`，日志里是：

```
Mounting network drive for <你的邮箱> at /Users/<你的用户名>/Filen
Mounted
```

**常驻进程用哪份 node，只看 plist**。launchd 不读你的 shell 配置，`npm install -g` 用的是 shell 里那份 node（可能报 engine 警告），运行时用的是 plist 里那份，两者不必一致，以 plist 为准核对：

```bash
plutil -p ~/Library/LaunchAgents/com.<你的用户名>.filen-mount.plist | grep -A6 ProgramArguments
ps -o command= -p "$(launchctl print gui/$(id -u)/com.<你的用户名>.filen-mount | awk '/pid =/{print $3; exit}')"
```

### 两个必须知道的坑

1. **`launchctl bootstrap` 在受限环境里会被拦**。在受管终端、AI agent 沙箱之类环境里执行会直接报 `Blocked: launchctl submit/bootstrap is restricted...`。换普通 Terminal 窗口跑（或写进 `.command` 文件双击执行）即可。这是策略限制，不是命令写错。
2. **停用顺序不能反**：先 `bootout` 再 `umount`。反过来 `umount` 之后 KeepAlive 会立刻把挂载进程重新拉起来。

---

## 八、看门狗：KeepAlive 不够用

实测两天里 `filen mount` 崩了 42 次，错误都是 `ERR_UNHANDLED_ERROR`（CLI 内部 NFS socket 的 `error` 事件没被捕获，休眠唤醒、网络切换、服务端断连都会触发），日志长这样：

```
Error [ERR_UNHANDLED_ERROR]: Unhandled error. (ErrorEvent { type: 'error', ... })
```

KeepAlive 会把它拉起来，但**有时拉起来的是“影子进程”**：进程活着，`mount` 表里却没有挂载，`~/Filen` 静默变成一个本地空目录。更早的信号是 Finder 里写文件报 `Operation not permitted`。

所以加一个看门狗：每 300 秒查一次 `mount` 表，**连续 3 次**（15 分钟）都缺失才 `kickstart`，避免刚启动或正在重连时被打断。

```bash
bash filen-mount-watchdog.sh --install     # 装 LaunchAgent，每 300s 检查
bash filen-mount-watchdog.sh --status      # 状态 / 计数 / 最近日志
bash filen-mount-watchdog.sh --uninstall   # 停用
```

行为：

| 情况 | 动作 |
|---|---|
| 挂载正常 | 失败计数清零，不做事 |
| 未挂载，计数 < 3 | 只记日志，继续观察 |
| 未挂载，计数 ≥ 3 | `launchctl kickstart -k`，等最多 20s 验证是否恢复，计数清零 |
| 被守护的服务已被手动 `bootout` | 不做事，尊重主动停用 |
| 上一次检查还没结束 | 跳过（`~/.filen-cli/watchdog.lock`，超过 10 分钟视为残留） |

日志在 `~/.filen-cli/watchdog.log`（超过 400 行自动截到 200 行），launchd 自身的 stdout 在 `~/.filen-cli/watchdog.launchd.log`。

验证自愈能力（会真的卸载再拉起，约 15 秒）：

```bash
umount ~/Filen
FILEN_WATCH_THRESHOLD=1 bash filen-mount-watchdog.sh --check
mount | grep -i filen      # 应重新出现
```

---

## 九、常见错误对照表

| 报错 / 症状 | 原因 | 解决 |
|---|---|---|
| `TypeError: Object is not a constructor ... driveMountingInterface.ts:33` | Bun 打包的 `0.0.0` 构建 mount 模块坏了 | 换 npm 版 `@filen/cli`（第四节） |
| `Unknown command or help topic: --preload=...` | shell 里全局 `export BUN_OPTIONS`，bun 单文件程序把它当参数 | `env -u BUN_OPTIONS filen ...`，或换 npm 版；`.zshrc` 里的包装函数记得删 |
| `which -a filen` 与实际执行的不是同一个 | PATH 里有多个 filen，或有 `filen()` shell 函数抢先 | `type -a filen` 看清，删函数、留 PATH |
| `Cannot mount to a directory outside of your user directory` | 挂载点不在 `$HOME` 下 | 用 `~/Filen`、`~/Cloud` 之类 |
| `Blocked: launchctl ... restricted` | 在受管/沙箱进程里调 launchctl | 换普通终端（第七节） |
| mount 表有挂载，但 `ls` 卡住或超时 | 后端 `go-nfsv4` 进程死了，NFS 变 stale | `launchctl kickstart -k gui/$(id -u)/<label>`；不行再 `umount -f ~/Filen` 后重新 bootstrap |
| 挂载整个消失：mount 里没记录、`~/Filen` 变空目录，而 CLI 进程还活着 | FSKit 卷被移除（`diskarbitrationd: removed disk`），CLI 失去子进程后空转 | `kickstart -k`，等 10s 验证；写个文件再 `filen cat` 回读。先兆是 Finder 写入报 `Operation not permitted` |
| `mount.err.log` 里反复 `ERR_UNHANDLED_ERROR` 然后退出 | NFS socket 的 `error` 事件未捕获 | 靠 KeepAlive + 看门狗（第八节） |
| 挂载失败，日志说找不到 FUSE | FSKit 扩展未放行 | 系统设置 → 通用 → 登录项与扩展 → 文件系统扩展 → 允许 FUSE-T |
| 找不到 `/Library/Filesystems/fuse-t.fs` 就以为没装上 | 新版 FUSE-T 走 FSKit，没有这个目录 | 用 `/Applications/fuse-t.app` + `pluginkit` 判定（第三节） |
| 写入后云端 `cat` 报 `No such cloud file` | 元数据缓存 5~10 秒 | 等几秒并 `filen ls /` 刷新 |
| 每次启动日志都有 `[DEP0190] DeprecationWarning: ... shell option true` | CLI 内部 spawn 子进程的 node 弃用提示 | 忽略，不影响挂载 |

---

## 十、日常运维

```bash
# 状态
mount | grep -i filen
launchctl print gui/$(id -u)/com.<你的用户名>.filen-mount | grep -E 'state|pid'
bash filen-mount-watchdog.sh --status

# 临时停用（必须先 bootout，否则会被 KeepAlive 拉起）
launchctl bootout gui/$(id -u)/com.<你的用户名>.filen-mount
umount ~/Filen

# 重新启用
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.<你的用户名>.filen-mount.plist

# 重启挂载进程
launchctl kickstart -k gui/$(id -u)/com.<你的用户名>.filen-mount

# 彻底卸掉自启和挂载（保留 FUSE-T 与 CLI）
bash filen-macos-setup.sh --uninstall

# 清掉 curl 版留下的 80MB 坏构建备份（确认不回滚再删）
rm -f ~/.filen-cli/bin/filen.0.0.0-broken-bak

# 连 FUSE-T 和 CLI 一起卸
brew uninstall --cask fuse-t
npm uninstall -g @filen/cli

# 日志
tail -f ~/.filen-cli/mount.log ~/.filen-cli/mount.err.log
tail -f ~/.filen-cli/watchdog.log
```

---

## 十一、附录 A：不用 mount 的替代方案

### WebDAV 镜像（不需要 FUSE，适合服务器或想限制暴露面）

```bash
filen webdav --w-hostname 127.0.0.1 --w-port 8088 \
             --w-user <自定用户名> --w-password <自定密码>

curl -u <用户>:<密码> -X PROPFIND -H "Depth: 1" http://127.0.0.1:8088/
```

- 默认 `--w-hostname 0.0.0.0`（局域网可见），**建议改成 127.0.0.1**
- `--w-user/--w-password` 是你新设的，不是 Filen 账号密码
- 多账号对外服务用 `webdav-proxy`，客户端用 Filen 账号登录，密码格式 `password=xxx&twoFactorAuthentication=xxx`
- Finder 里 ⌘K → `http://127.0.0.1:8088` 也能当网盘挂

### S3 镜像

```bash
filen s3 --s3-access-key-id <AK> --s3-secret-access-key <SK> --s3-port 9000
```

客户端必须开 `s3ForcePathStyle`，region 设成 `filen`。

### 同步（与桌面端同引擎）

```bash
filen sync ~/Documents:twoWay:/Documents --continuous
# 模式缩写：tw / ltc / lb / ctl / cb
```

批量配置写 `~/.filen-cli/syncPairs.json`，支持 `alias`、`ignore`、`excludeDotFiles`。

---

## 十二、附录 B：常用 CLI 命令

| 命令 | 说明 |
|---|---|
| `filen whoami` | 当前账号邮箱 |
| `filen ls [--long]` / `cat` / `head` / `tail` | 读 |
| `filen upload <本地> [云路径]` / `download <云路径> [本地]` | 传 |
| `filen mkdir` / `mv` / `cp` / `rm [--no-trash]` / `stat` / `statfs` | 管理 |
| `filen trash` / `trash restore` / `trash empty` | 回收站 |
| `filen links` | 公开分享链接 |
| `filen export-api-key` | 导出给 rclone 用 |
| `filen`（不带参数） | 交互式 REPL：`cd` / `ls` / `exit` |
| `filen --json <cmd>` | 机器可读输出，适合脚本 |

全局参数：`-q` 静音、`-v` 详细、`--log-file <f>`、`--skip-update`、`--data-dir <dir>`。

---

## 十三、剩下的活儿交给 agent

安装里只有三处必须人插手：FUSE-T 的 sudo 密码、Filen 账号登录、受限环境里的 launchctl。其余全是判断加命令，交给 agent 很合适。所以仓库里放了一份 [AGENTS.md](https://github.com/chenweil/filen-macos-mount/blob/main/AGENTS.md)，专门写给 agent 看，不是写给人看的。

用法：把仓库地址丢给 agent，附一句：

```
按 https://github.com/chenweil/filen-macos-mount 的 AGENTS.md，在这台 Mac 上把 Filen 挂载装好。
装完把 7 条完成判据逐条验证完再回复我；需要我输密码或登录时停下来告诉我。
```

`AGENTS.md` 里让 agent 认了这些约束：

| 约束 | 为什么写进文件 |
|---|---|
| 不许用 `curl ... \| bash` 装 CLI | agent 最爱抄官方页第一条命令，抄了必崩 |
| 不许 `sudo npm`、不改 shell 配置、不加 `filen()` 函数 | agent 为了让命令“能跑”很爱动 PATH 和 rc 文件 |
| 挂载点必须在 `$HOME` 之下 | 省掉一次硬报错 |
| 只碰 `com.<用户名>.filen-*` 两个 label | 防止它顺手 `bootout` 掉你别的自启 |
| 不代填、不记录、不回显 Filen 凭据 | 密码不该进任何文件 |
| launchctl 被拦时生成 `.command` 文件交回人类 | 避免它为了“成功”去绕沙箱 |
| 失败要先把启动项卸干净再报告 | 不留无人值守的半挂载 |
| 结尾按固定格式交报告（判据 pass/fail） | 你能一眼看出它到底装到哪了 |

它还会自己探测 `sudo -n true`、`filen whoami`、`launchctl print gui/$(id -u)`，只在真需要人的时候弹一句“到你了”，不抢密码、不刷屏。

所以你实际只需要做两件事：输一次管理员密码、登录一次 Filen。剩下的包括自启配置、看门狗安装、写通道回读验证、失败回滚，都由它跑完。

> 如果 agent 跑在沙箱里（第七节坑 1），它会停在 launchctl 那一步，生成 `~/Desktop/filen-install.command` 让你双击。这不是它偷懒，是策略限制。

---

## 十四、参考

- 配套脚本与本文最新版：https://github.com/chenweil/filen-macos-mount （网页版 https://chenweil.github.io/filen-macos-mount/）
- 给 agent 的安装规程：https://github.com/chenweil/filen-macos-mount/blob/main/AGENTS.md
- 产品页：https://filen.io/products/cli
- 官方文档：https://docs.filen.io/docs/cli/
- 命令参考（v0.0.39）：https://docs.cli.filen.io/
- FUSE-T：https://www.fuse-t.org

---

## 附：为什么是这个顺序

1. **先 FUSE-T 再 CLI**：CLI 安装时不检查 FUSE，但 `mount` 直接依赖它；先装完能在第一次挂载时就暴露问题。
2. **挂载点先定在 `$HOME` 内**：省掉一次 `Cannot mount to a directory outside...`。
3. **自启放最后**：`launchctl` 一加载就抢着挂载，手工排查阶段先别让它常驻，否则容易互相干扰（旧挂载还在时会报 mount point busy）。
4. **写测试 + 云端回读**：只看 `ls` 无法证明写通道正常，必须 `cat` 一次云端；缓存延迟容易被误判成失败。
