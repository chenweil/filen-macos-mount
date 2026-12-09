# AGENTS.md

本仓库是「在 macOS 上把 Filen 云盘挂成本地目录」的可执行实现：`README.md` 给人看（原理、报错对照、替代方案），`filen-macos-setup.sh` 与 `filen-mount-watchdog.sh` 是实际干活的脚本。

你是执行安装的 agent。以下是完整规程，照做即可；人类读的是 README，不要把他们导向本文件里的命令细节。

## 完成判据

7 条同时为真才算装完：

```bash
ls -d /Applications/fuse-t.app                                                   # 1 FUSE-T 已装
pluginkit -m -A | grep org.fuset                                                 # 2 FSKit 扩展已注册
filen --version                                                                  # 3 不是 0.0.0
filen --skip-update whoami                                                       # 4 输出邮箱
mount | grep " on $HOME/Filen "                                                  # 5 挂载存在且为 nfs
launchctl print "gui/$(id -u)/com.$(id -un).filen-mount" | grep "state = running" # 6 自启在跑
bash filen-mount-watchdog.sh --status                                            # 7 看门狗已加载
```

再加一条写通道验证（只看 `ls` 证明不了能写）：

```bash
echo "agent-check $(date)" > ~/Filen/_agent_check.txt
sleep 10
filen --skip-update ls / | tr ' ' '\n' | grep _agent_check   # 列表里出现
filen --skip-update cat /_agent_check.txt                    # 内容一致
rm -f ~/Filen/_agent_check.txt
```

## 硬性禁止项

| 禁止 | 原因 | 正确做法 |
|---|---|---|
| `curl -sL https://filen.io/cli.sh \| bash` | 在 macOS 装出 bun 打包的 `0.0.0` 构建，`filen mount` 必崩 | `npm install -g @filen/cli` |
| `sudo npm` | 全局目录属主错乱 | 不加 sudo |
| 改 `~/.zshrc` / `~/.bashrc`，或写 `filen()` 包装函数 | 造成 PATH 之外的隐式依赖，卸载后变死引用 | 只确保 `$(npm config get prefix)/bin` 在 PATH |
| 在 `$HOME` 之外挂载 | CLI 硬限制，会报 `Cannot mount to a directory outside...` | `~/Filen` 或 `~/Cloud` |
| `umount` / `bootout` 非本项目对象 | 打断用户其它挂载与服务 | 只碰 `com.$(id -un).filen-mount`、`com.$(id -un).filen-mount-watchdog` |
| 代填 Filen 邮箱 / 密码 / 2FA | 凭据属于人 | 见「三处人介入」 |
| 把密码写进文件、日志或命令回显 | 泄露 | 让人类自己交互输入 |
| launchctl 报 `Blocked` 后仍宣称成功 | 假成功比失败更糟 | 见下节，停手交回人类 |

## 三处必须人介入

先探测，能自动化就自动化，不能就明确交回。

### 1) 管理员密码（装 FUSE-T 的 pkg）

```bash
sudo -n true 2>/dev/null && echo sudo-ok || echo sudo-needs-human
```

`sudo-needs-human` 时，请人类在终端执行 `brew install --cask fuse-t`（或直接跑 `bash filen-macos-setup.sh`），装完再继续。不要用 `expect`、`osascript ... with administrator privileges` 代输密码。

### 2) Filen 登录

```bash
filen --skip-update whoami >/dev/null 2>&1 && echo logged-in || echo needs-human-login
```

`needs-human-login` 时把这条命令交给人类，让他们在终端里交互完成（邮箱、密码、2FA，`Save credentials?` 选 `y`）。不要索取、转述或记录凭据。

### 3) launchctl 受限（agent 沙箱 / 受管 gateway）

```bash
launchctl print "gui/$(id -u)" >/dev/null 2>&1 && echo launchctl-ok || echo launchctl-blocked
```

`launchctl-blocked` 时不要重试、不要换写法绕过。生成一个人类可双击的文件并告知路径：

```bash
cat > ~/Desktop/filen-install.command <<'EOF'
#!/bin/bash
cd "$(dirname "$0")"
bash /绝对路径/filen-macos-setup.sh
bash /绝对路径/filen-mount-watchdog.sh --install
EOF
chmod +x ~/Desktop/filen-install.command
```

## 执行阶段

### 阶段 A：预检（只读）

```bash
uname -s; sw_vers -productVersion; uname -m
command -v brew node npm
command -v filen || echo "filen 未安装"
mount | grep -i filen || echo "当前无挂载"
```

`uname -s` 必须是 `Darwin`，否则停。`brew` 缺失就停并交回人类；`node`/`npm` 缺失可 `brew install node`。

已有旧挂载时，先 `launchctl bootout gui/$(id -u)/com.$(id -un).filen-mount` 再 `umount ~/Filen`。顺序不可反，反了 KeepAlive 会立刻重拉。

### 阶段 B：走脚本（首选）

脚本是幂等的，覆盖「装 FUSE-T → 装 CLI → 登录检查 → 写 LaunchAgent → 验证」：

```bash
bash filen-macos-setup.sh --dry-run     # 先看它打算做什么
bash filen-macos-setup.sh               # sudo 与登录都可用时执行
bash filen-mount-watchdog.sh --install  # 必须装，否则“影子进程”无人收拾
```

`--dry-run` 里出现 `[dry-run] brew install --cask fuse-t` 而 sudo 不可用，就先完成「人介入 1」，不要跑正式版。

### 阶段 C：手动兜底

逐步验证，每步过了再下一步：

1. FUSE-T：`brew install --cask fuse-t`，验证 `/Applications/fuse-t.app` + `pluginkit`。**不要**找 `/Library/Filesystems/fuse-t.fs`，新版走 FSKit，没有这个目录。
2. CLI：`npm install -g @filen/cli` → `filen --version`。若 `~/.filen-cli/bin/filen` 是真实文件且自报 `0.0.0`（早先 curl 装的 bun 版）：
   ```bash
   mv ~/.filen-cli/bin/filen ~/.filen-cli/bin/filen.0.0.0-broken-bak
   ln -sf "$(npm config get prefix)/bin/filen" ~/.filen-cli/bin/filen
   ```
   再用 `which -a filen` 确认没有别的东西抢先。
3. 登录：见「人介入 2」。
4. 挂载：`mkdir -p ~/Filen && filen mount ~/Filen`（前台进程，另起会话验证 `mount | grep filen`）。
5. 自启：写 `~/Library/LaunchAgents/com.$(id -un).filen-mount.plist`，模板见 `filen-macos-setup.sh`；node 固定 `/opt/homebrew/bin/node`，不要 nvm 路径。然后
   ```bash
   launchctl bootout "gui/$(id -u)/com.$(id -un).filen-mount" 2>/dev/null || true
   launchctl bootstrap "gui/$(id -u)" ~/Library/LaunchAgents/com.$(id -un).filen-mount.plist
   ```
6. 看门狗：`bash filen-mount-watchdog.sh --install`。

## 失败处置

| 症状 | 判定 | 动作 |
|---|---|---|
| `TypeError: Object is not a constructor ... driveMountingInterface` | 用了 curl 装的 bun 构建 | 按阶段 C-2 换 npm 版 |
| `Unknown command or help topic: --preload=...` | shell 里全局 `BUN_OPTIONS` | 换 npm 版；临时可 `env -u BUN_OPTIONS filen ...` |
| `Cannot mount to a directory outside of your user directory` | 挂载点不在 `$HOME` 下 | 改到 `~/Filen` |
| `Blocked: launchctl ... restricted` | 受限环境 | 见「人介入 3」，停手交回人类 |
| `state = running` 但 mount 表没有记录 | 影子进程 | `launchctl kickstart -k gui/$(id -u)/com.$(id -un).filen-mount`，等 10s 复查；连续 2 次不恢复就停 |
| mount 有记录但 `ls` 卡住 | 后端 `go-nfsv4` 死了 | `kickstart -k`；仍不行 `umount -f ~/Filen` 后重新 bootstrap |
| 写后 `filen cat` 报 `No such cloud file` | 元数据缓存 5~10s | `filen ls /` 刷新后重试，不要当失败 |
| 日志有 `[DEP0190] DeprecationWarning` | 无害 | 忽略，不要“修” |

任何阶段失败：先卸干净启动项（`bash filen-macos-setup.sh --uninstall` + `bash filen-mount-watchdog.sh --uninstall`）再报告，不要留下无人看守的挂载。

## 交付报告

装完或中止后只输出这段，不写长篇：

```
结果: 成功 | 部分成功 | 未完成（原因）
已完成: FUSE-T / CLI / 登录 / 挂载 / 自启 / 看门狗   ← 只留真正完成的
验证: 7 条判据逐条 pass/fail，写通道 pass/fail
挂载点: ~/Filen
卸载: bash filen-macos-setup.sh --uninstall && bash filen-mount-watchdog.sh --uninstall
需人类处理: <具体命令，可为空>
日志: ~/.filen-cli/mount.log / mount.err.log / watchdog.log
```

报告里不要出现密码、token 或邮箱以外的账号信息。
