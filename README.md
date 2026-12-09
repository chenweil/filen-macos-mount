# 把 Filen 云盘挂成 macOS 本地目录

不了解 Filen 是什么的先看另一帖：[Filen 是什么](https://linux.sb/topic/38444)

[Filen](https://filen.io) 是端到端加密网盘，桌面端只做双向同步，没有挂载功能。折腾一天后，我的 `~/Filen` 成了真正的本地目录：`ls`、`cp`、Finder、编辑器都能直接用，开机自动挂载，进程崩了会自己爬起来。

环境：macOS 26.7.2 / Apple Silicon，FUSE-T 1.2.9（FSKit，无 kext），`@filen/cli` v0.0.39。脚本和细节都在 https://github.com/chenweil/filen-macos-mount

---

## 一、装（两条路，任选）

### 路线 A：丢给 AI agent

安装里只有三处必须人插手：FUSE-T 的 sudo 密码、Filen 登录、受限环境里的 launchctl，其余都能自动化。仓库根目录的 [AGENTS.md](https://github.com/chenweil/filen-macos-mount/blob/main/AGENTS.md) 就是写给 agent 的：

```
按 https://github.com/chenweil/filen-macos-mount 的 AGENTS.md，在这台 Mac 上把 Filen 挂载装好。
装完把 7 条完成判据逐条验证完再回复我；需要我输密码或登录时停下来告诉我。
```

它会自己探测 `sudo -n true`、`filen whoami`、`launchctl print`，只在真要人的时候停下问一句。你实际只剩两件事：输一次管理员密码、登录一次 Filen。里面还定死了几条护栏：不许用 `curl ... | bash` 装 CLI（agent 最爱抄官方页第一条，抄了必崩）、不许 `sudo npm`、不改 rc 文件、只碰 `com.<用户名>.filen-*` 两个 label、不碰凭据、失败先把启动项卸干净再报告。

### 路线 B：跑脚本

```bash
cd ~ && git clone https://github.com/chenweil/filen-macos-mount.git && cd filen-macos-mount

bash filen-macos-setup.sh --dry-run     # 先看它要做什么
bash filen-macos-setup.sh               # 装 FUSE-T、装 CLI、登录、写自启
bash filen-mount-watchdog.sh --install  # 看门狗，强烈建议装
```

幂等，装过的跳过，登录过的不会再问。装坏了卸掉：`bash filen-macos-setup.sh --uninstall`。

---

## 二、装完怎么用

`~/Filen` 就是普通目录，Finder、编辑器、`cp -r` 都照常。侧边栏里那个带弹出按钮的 Filen 就是挂上来的卷：

![Finder 侧边栏里的 Filen 挂载卷](docs/images/finder-demo.png)

配额看 `df -h ~/Filen`，或者选中卷按 ⌘I——格式是 NFS，容量就是账号配额：

![Filen 卷的简介：NFS、53.69 GB](docs/images/finder-info.png)

| 操作 | 命令 |
|---|---|
| 状态 | `mount \| grep -i filen` |
| 重启挂载 | `launchctl kickstart -k gui/$(id -u)/com.<用户名>.filen-mount` |
| 临时停用 | `launchctl bootout gui/$(id -u)/com.<用户名>.filen-mount && umount ~/Filen` |
| 日志 | `tail -f ~/.filen-cli/mount.err.log ~/.filen-cli/watchdog.log` |
| 卸掉自启和挂载 | `bash filen-macos-setup.sh --uninstall` |
| 看门狗状态 | `bash filen-mount-watchdog.sh --status` |

一个要注意的点：通过挂载点写入后，云端元数据有 5~10 秒缓存，这期间 `filen cat` 可能报 `No such cloud file`，`filen ls /` 刷新一下就有，不是坏了。

---

## 三、手动安装（想自己掌控流程）

**1. FUSE-T**

```bash
brew install --cask fuse-t      # 弹一次管理员密码
ls -d /Applications/fuse-t.app
pluginkit -m -A | grep org.fuset        # org.fuset.fskit-srv.module(0.1.3)
```

别去找 `/Library/Filesystems/fuse-t.fs`，新版走 FSKit，这个目录已经没有了。挂载若报找不到 FUSE，去「系统设置 → 通用 → 登录项与扩展 → 文件系统扩展」放行。

**2. CLI：别用官方那条 curl**

官方首页第一条 `curl -sL https://filen.io/cli.sh | bash` 在 macOS 上装出的是 Bun 打包的 `0.0.0` 构建，`filen mount` 必崩（`TypeError: Object is not a constructor ... driveMountingInterface.ts:33`）。用 npm：

```bash
npm install -g @filen/cli && filen --version    # v0.0.39
```

若之前跑过 curl 脚本，`which -a filen` 可能还指向那个坏二进制，把 PATH 顺序理清或软链过去。

**3. 登录**

```bash
filen whoami        # 邮箱、密码、2FA，Save credentials? 选 y
```

**4. 挂载**

挂载点必须在 `$HOME` 之下，`/tmp/filen` 会被拒（`Cannot mount to a directory outside of your user directory.`）：

```bash
mkdir -p ~/Filen && filen mount ~/Filen    # 前台常驻，长期用配自启
```

另开终端验证，写通道要回读才算通：

```bash
echo "hello $(date)" > ~/Filen/_t.txt
sleep 10 && filen --skip-update cat /_t.txt && rm -f ~/Filen/_t.txt
```

**5. 开机自启**

把 `node <cli> mount ~/Filen` 交给 launchd。plist 模板在仓库 `filen-macos-setup.sh` 里，关键三点：node 用 `/opt/homebrew/bin/node`（别用 nvm 路径）、`KeepAlive` 用 `SuccessfulExit=false`（只有非正常退出才重启）、`--skip-update` 要带上。加载：

```bash
launchctl bootout   gui/$(id -u)/com.<你的用户名>.filen-mount 2>/dev/null || true
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.<你的用户名>.filen-mount.plist
```

两个坑：`launchctl` 在受管终端 / agent 沙箱里会报 `Blocked: launchctl ... restricted`，换普通 Terminal 跑；停用顺序必须先 `bootout` 再 `umount`，反了 KeepAlive 会立刻拉回来。

---

## 四、踩坑记录（不看也能用）

- **curl 装的 bun 版会崩**，见上。另一个连带问题是 shell 里全局 export 过 `BUN_OPTIONS` 时，bun 单文件程序把它当位置参数，每条命令都报 `Unknown command or help topic: --preload=...`。换 npm 版两个问题一起消失。
- **CLI 两天崩了 42 次**，全是 `ERR_UNHANDLED_ERROR`（内部 NFS socket 的 `error` 事件没捕获，休眠唤醒、网络切换都会触发）。KeepAlive 会重拉，但**有时拉起来的是“影子进程”**：进程活着、mount 表没记录、`~/Filen` 静默变空目录，Finder 写文件报 `Operation not permitted`。所以配了看门狗：每 300 秒查一次 mount 表，连续 3 次（15 分钟）都缺失才 kickstart，避开刚启动或正在重连。
- **后端 `go-nfsv4` 死了**会表现为 mount 有记录但 `ls` 卡住，NFS stale，同样靠 kickstart 收拾。

| 报错 / 症状 | 原因 | 解决 |
|---|---|---|
| `TypeError: Object is not a constructor ... driveMountingInterface` | curl 装到了 bun 的 `0.0.0` 构建 | 换 npm 版 |
| `Unknown command or help topic: --preload=...` | shell 里全局 `BUN_OPTIONS` | 换 npm 版，或 `env -u BUN_OPTIONS filen ...` |
| `which -a filen` 与实际执行不一致 | PATH 有多个 filen，或有 `filen()` 函数 | `type -a filen` 看清，留 PATH、删函数 |
| `Blocked: launchctl ... restricted` | 受限环境 | 换普通终端 |
| mount 有记录但 `ls` 卡住 | `go-nfsv4` 死了 | `kickstart -k`；不行 `umount -f` 后重新 bootstrap |
| mount 没记录、`~/Filen` 变空、CLI 进程还活着 | FSKit 卷被移除，CLI 空转 | 同上 |
| 日志反复 `[DEP0190] DeprecationWarning` | CLI 内部 spawn 的 node 弃用提示 | 忽略 |

---

## 参考

- 仓库（脚本 + AGENTS.md）：https://github.com/chenweil/filen-macos-mount
- 产品页：https://filen.io/products/cli
- 官方文档：https://docs.filen.io/docs/cli/ ，命令参考 https://docs.cli.filen.io/
- FUSE-T：https://www.fuse-t.org

> 不想用 FUSE 的话，CLI 还自带 `filen webdav`、`filen s3`、`filen sync` 三种形态，细节看官方文档。
