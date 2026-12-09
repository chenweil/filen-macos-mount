# 把 Filen 云盘挂成 macOS 本地目录（可复现 + 交给 agent 装）

不了解 Filen 是什么的先看另一帖：[Filen 是什么](https://linux.sb/topic/38444)

[Filen](https://filen.io) 是端到端加密网盘，桌面端只做双向同步，没有挂载。折腾一天后，我的 `~/Filen` 成了真正的本地目录：`ls`、`cp`、Finder、编辑器都能直接用，开机自动挂载，进程崩了还会自己爬起来。

环境：macOS 26.7.2 / Apple Silicon，FUSE-T 1.2.9（FSKit，无 kext），`@filen/cli` v0.0.39（npm 全局）。版本会变，判定标准不变：`/Applications/fuse-t.app` 在 + `pluginkit` 看得到 `org.fuset` + `filen --version` 不是 `0.0.0`。

代码和脚本：https://github.com/chenweil/filen-macos-mount

---

## 一、快速开始

```bash
cd ~ && git clone https://github.com/chenweil/filen-macos-mount.git && cd filen-macos-mount

bash filen-macos-setup.sh --dry-run     # 先看它要做什么
bash filen-macos-setup.sh               # 装 FUSE-T、装 CLI、登录、写自启
bash filen-mount-watchdog.sh --install  # 装看门狗，强烈建议
```

脚本幂等，装过的跳过，登录过的不会再问。下面是手动版和踩坑记录。

## 二、装 FUSE-T

```bash
brew install --cask fuse-t      # 会弹一次管理员密码
```

验证时**不要**去找 `/Library/Filesystems/fuse-t.fs`，新版走 FSKit，这个目录已经没有了：

```bash
ls -d /Applications/fuse-t.app
pluginkit -m -A | grep org.fuset        # 应看到 org.fuset.fskit-srv.module(0.1.3)
ls /usr/local/lib/libfuse-t.dylib
```

挂载时若报找不到 FUSE，去「系统设置 → 通用 → 登录项与扩展 → 文件系统扩展」放行 FUSE-T。

## 三、装 CLI：别用官方那条 curl

官方产品页第一条是 `curl -sL https://filen.io/cli.sh | bash`。实测它落下来的是 **Bun 打包的 `0.0.0` 构建**，`filen mount` 直接崩：

```
TypeError: Object is not a constructor (evaluating 'new H$.default({sdk:R,mountPoint:J.mountPoint})')
    at <anonymous> (src/app/featureInterfaces/driveMountingInterface.ts:33:30)
```

用 npm：

```bash
npm install -g @filen/cli
filen --version          # Filen CLI v0.0.39
```

npm 版是纯 JS，没有打包 interop 问题。两个相关坑：

- **`BUN_OPTIONS` 会连带打死 bun 版**：shell 里全局 export 过 `BUN_OPTIONS`（比如某些工具为压制日志加的 `--preload=...`），bun 单文件程序把它当位置参数，每条命令都报 `Unknown command or help topic: --preload=...`。换 npm 版可根治。
- **PATH 里旧二进制抢先**：`which -a filen` 有多个时，把坏的那个改名，软链到 npm 版：
  ```bash
  mv ~/.filen-cli/bin/filen ~/.filen-cli/bin/filen.0.0.0-broken-bak
  ln -s "$(npm config get prefix)/bin/filen" ~/.filen-cli/bin/filen
  ```
  顺手检查 rc 文件里有没有 `filen()` 包装函数，它会绕过 PATH，卸载后变死引用。

## 四、登录 + 挂载

```bash
filen whoami          # 输邮箱、密码、2FA，Save credentials? 选 y
```

挂载点**必须在 `$HOME` 之下**，用 `/tmp/filen` 会被拒（`Cannot mount to a directory outside of your user directory.`）：

```bash
mkdir -p ~/Filen
filen mount ~/Filen   # 前台常驻，长期用请配自启
```

另开终端验证，别只看 `ls`，写通道要回读才算数：

```bash
mount | grep -i filen
echo "hello $(date)" > ~/Filen/_t.txt
sleep 10
filen --skip-update cat /_t.txt        # 内容一致才算通
rm -f ~/Filen/_t.txt
```

写入后云端元数据有 5~10 秒缓存，这期间 `filen cat` 可能报 `No such cloud file`，`filen ls /` 刷新一下就有了，不是坏了。

## 五、开机自动挂载

把 `node <cli> mount ~/Filen` 交给 launchd 托管。先确认 node 用稳定路径（别用 nvm 的版本目录）：

```bash
command -v node          # /opt/homebrew/bin/node
npm config get prefix    # ← plist 里要把这个值拼进去，别照抄下面的示例
```

`~/Library/LaunchAgents/com.<你的用户名>.filen-mount.plist`：

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key><string>com.<你的用户名>.filen-mount</string>
	<key>ProgramArguments</key>
	<array>
		<string>/opt/homebrew/bin/node</string>
		<string>/Users/<你的用户名>/<npm前缀>/lib/node_modules/@filen/cli/build/index.js</string>
		<string>--skip-update</string>
		<string>mount</string>
		<string>/Users/<你的用户名>/Filen</string>
	</array>
	<key>RunAtLoad</key><true/>
	<!-- 只有非正常退出才重启，避免用户主动停掉又被秒拉起来 -->
	<key>KeepAlive</key>
	<dict><key>SuccessfulExit</key><false/></dict>
	<key>ThrottleInterval</key><integer>60</integer>
	<key>ProcessType</key><string>Background</string>
	<key>StandardOutPath</key><string>/Users/<你的用户名>/.filen-cli/mount.log</string>
	<key>StandardErrorPath</key><string>/Users/<你的用户名>/.filen-cli/mount.err.log</string>
</dict>
</plist>
```

```bash
launchctl bootout   gui/$(id -u)/com.<你的用户名>.filen-mount 2>/dev/null || true
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.<你的用户名>.filen-mount.plist
sleep 10 && mount | grep -i filen
```

预期 `state = running` 且 mount 表出现 `localhost:/Filen on .../Filen`。

**两个坑：**

1. **`launchctl` 在受限环境会被拦**：在受管终端、AI agent 沙箱里跑会报 `Blocked: launchctl submit/bootstrap is restricted...`。换普通 Terminal 窗口，或写进 `.command` 双击执行。这是策略限制，不是命令写错。
2. **停用顺序不能反**：先 `bootout` 再 `umount`。反过来 `umount` 之后 KeepAlive 会立刻拉回来。

## 六、看门狗：KeepAlive 不够用

实测两天 `filen mount` 崩了 42 次，全是 `ERR_UNHANDLED_ERROR`（CLI 内部 NFS socket 的 `error` 事件没捕获，休眠唤醒、网络切换都会触发）。KeepAlive 会重拉，但**有时拉起来的是“影子进程”**：进程活着、mount 表没记录、`~/Filen` 静默变空目录。更早的信号是 Finder 里写文件报 `Operation not permitted`。

所以每 300 秒查一次 mount 表，**连续 3 次**（15 分钟）都缺失才 kickstart，避开刚启动或正在重连：

```bash
bash filen-mount-watchdog.sh --install     # 装 LaunchAgent
bash filen-mount-watchdog.sh --status      # 状态 / 计数 / 最近日志
bash filen-mount-watchdog.sh --uninstall
```

| 情况 | 动作 |
|---|---|
| 挂载正常 | 计数清零，不做事 |
| 未挂载，计数 < 3 | 只记日志 |
| 未挂载，计数 ≥ 3 | `kickstart -k`，等最多 20s 验证 |
| 被守护服务已被手动 `bootout` | 不做事，尊重主动停用 |
| 上次检查未结束 | 跳过（锁超过 10 分钟视为残留） |

验证自愈（真卸再拉，约 15s）：

```bash
umount ~/Filen && FILEN_WATCH_THRESHOLD=1 bash filen-mount-watchdog.sh --check
mount | grep -i filen
```

## 七、报错对照

| 报错 / 症状 | 原因 | 解决 |
|---|---|---|
| `TypeError: Object is not a constructor ... driveMountingInterface` | curl 装到了 bun 的 `0.0.0` 构建 | 换 npm 版 |
| `Unknown command or help topic: --preload=...` | shell 里全局 `BUN_OPTIONS` | 换 npm 版，或 `env -u BUN_OPTIONS filen ...` |
| `which -a filen` 与实际执行不一致 | PATH 有多个 filen，或有 `filen()` 函数 | `type -a filen` 看清，留 PATH、删函数 |
| `Cannot mount to a directory outside of your user directory` | 挂载点不在 `$HOME` 下 | 用 `~/Filen` |
| `Blocked: launchctl ... restricted` | 受限环境 | 换普通终端 |
| mount 有记录但 `ls` 卡住 | 后端 `go-nfsv4` 死了，NFS stale | `kickstart -k`；不行 `umount -f` 后重新 bootstrap |
| mount 没记录、`~/Filen` 变空目录、CLI 进程还活着 | FSKit 卷被移除，CLI 空转 | 同上；先兆是 Finder 写文件报 `Operation not permitted` |
| 写后 `filen cat` 报 `No such cloud file` | 元数据缓存 5~10s | `filen ls /` 刷新 |
| 找不到 `/Library/Filesystems/fuse-t.fs` | 新版走 FSKit，没这个目录 | 用 `fuse-t.app` + `pluginkit` 判定 |
| 日志反复 `[DEP0190] DeprecationWarning` | CLI 内部 spawn 的 node 弃用提示 | 忽略 |

## 八、日常运维

```bash
mount | grep -i filen                                    # 状态
launchctl kickstart -k gui/$(id -u)/com.<你的用户名>.filen-mount   # 重启挂载
launchctl bootout gui/$(id -u)/com.<你的用户名>.filen-mount && umount ~/Filen   # 临时停用
bash filen-macos-setup.sh --uninstall                   # 卸自启和挂载（留 FUSE-T 与 CLI）
tail -f ~/.filen-cli/mount.err.log ~/.filen-cli/watchdog.log
```

## 九、剩下的活儿交给 agent

安装里只有三处必须人插手：FUSE-T 的 sudo 密码、Filen 登录、受限环境的 launchctl。其余都是判断加命令，适合交给 agent。所以仓库根目录放了一份 [AGENTS.md](https://github.com/chenweil/filen-macos-mount/blob/main/AGENTS.md)，写给 agent 看，不是写给人看的。

用法：把仓库地址丢给它，附一句：

```
按 https://github.com/chenweil/filen-macos-mount 的 AGENTS.md，在这台 Mac 上把 Filen 挂载装好。
装完把 7 条完成判据逐条验证完再回复我；需要我输密码或登录时停下来告诉我。
```

里面定死了这些约束：不许用 `curl ... | bash` 装 CLI（agent 最爱抄官方页第一条）、不许 `sudo npm`、不改 rc 文件、只碰 `com.<用户名>.filen-*` 两个 label、不碰凭据、launchctl 被拦就生成 `.command` 交回人类、失败先把启动项卸干净再报告。

它还会自己探测 `sudo -n true`、`filen whoami`、`launchctl print gui/$(id -u)`，只在真要人的时候停下来问一句。你实际只剩两件事：输一次管理员密码、登录一次 Filen。

## 参考

- 仓库（脚本 + AGENTS.md）：https://github.com/chenweil/filen-macos-mount
- 产品页：https://filen.io/products/cli
- 官方文档：https://docs.filen.io/docs/cli/ ，命令参考 https://docs.cli.filen.io/
- FUSE-T：https://www.fuse-t.org

> 不想用 FUSE 的话，CLI 还自带 `filen webdav`、`filen s3`、`filen sync` 三种形态，细节看官方文档。
