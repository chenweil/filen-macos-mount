#!/usr/bin/env bash
# =============================================================================
# filen-macos-setup.sh
#
# 在 macOS 上把 Filen 云盘挂载成本地目录（~/Filen），并设置开机自动挂载。
#
# 做三件事：
#   1. 安装 FUSE-T（Filen CLI 在 macOS 挂载所需的 FUSE 实现，FSKit 版，无 kext）
#   2. 安装 Filen CLI（npm 版 v0.0.39；curl 安装脚本可能拿到会崩的 bun 构建）
#   3. 写 LaunchAgent com.<user>.filen-mount，登录即自动挂载
#
# 用法：
#   bash filen-macos-setup.sh              # 安装 + 自启（默认挂载点 ~/Filen）
#   bash filen-macos-setup.sh ~/Cloud      # 指定挂载点（必须位于 $HOME 之下）
#   bash filen-macos-setup.sh --dry-run    # 只打印将执行的命令，不改系统
#   bash filen-macos-setup.sh --uninstall  # 停止自启 + 卸载挂载
#
# 注意：
#   - 第 1 步需要输入一次 Mac 管理员密码（brew cask 装 pkg）。
#   - launchctl 部分必须在普通终端里跑；在受管终端 / AI agent 沙箱等受限环境里会被拦截。
#   - 若 shell 里全局 export 了 BUN_OPTIONS（某些工具会这么干），curl 装的
#     bun 版会因它一条命令都跑不起来（--preload 被当位置参数）；本脚本用 npm 版不受影响。
# =============================================================================
set -euo pipefail

DRY_RUN=0
UNINSTALL=0
MOUNT_POINT="${HOME}/Filen"

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run)   DRY_RUN=1 ;;
    --uninstall) UNINSTALL=1 ;;
    -h|--help)   sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *)           MOUNT_POINT="$1" ;;
  esac
  shift
done

LABEL="com.$(id -un).filen-mount"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
DATA_DIR="$HOME/.filen-cli"          # 存在 ~/.filen-cli 时 CLI 优先使用它
LOG_OUT="$DATA_DIR/mount.log"
LOG_ERR="$DATA_DIR/mount.err.log"

log()  { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[33m[warn]\033[0m %s\n' "$*"; }
die()  { printf '\033[31m[error]\033[0m %s\n' "$*" >&2; exit 1; }
run()  { if [ "$DRY_RUN" = 1 ]; then echo "[dry-run] $*"; else "$@"; fi; }

# ---------------------------------------------------------------- 卸载路径 ----
if [ "$UNINSTALL" = 1 ]; then
  log "停止并移除 LaunchAgent: $LABEL"
  run launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
  [ -f "$PLIST" ] && run rm -f "$PLIST"
  log "卸载挂载点 $MOUNT_POINT"
  run umount "$MOUNT_POINT" 2>/dev/null || true
  echo "已卸载自启配置。FUSE-T 与 Filen CLI 仍保留（可用 brew uninstall --cask fuse-t / npm uninstall -g @filen/cli 移除）。"
  exit 0
fi

# ---------------------------------------------------------------- 环境检查 ----
log "环境检查"
[ "$(uname -s)" = "Darwin" ] || die "本脚本仅适用于 macOS"
echo "macOS $(sw_vers -productVersion) / $(uname -m)"
command -v brew >/dev/null || die "缺少 Homebrew：https://brew.sh"
command -v node >/dev/null || die "缺少 Node.js：brew install node"
command -v npm  >/dev/null || die "缺少 npm（随 Node.js 安装）"

# 挂载点必须在 $HOME 之内 —— CLI 硬性限制，否则报
# "Cannot mount to a directory outside of your user directory."
case "$MOUNT_POINT" in
  "$HOME"/*) : ;;
  *) die "挂载点必须在 $HOME 之下（收到: ${MOUNT_POINT}）" ;;
esac

# ------------------------------------------------------------ 1) FUSE-T ----
log "1/4 安装 FUSE-T（需要管理员密码）"
if [ -d /Applications/fuse-t.app ]; then
  echo "已安装：/Applications/fuse-t.app，跳过"
else
  run brew install --cask fuse-t
  [ "$DRY_RUN" = 1 ] || [ -d /Applications/fuse-t.app ] || die "FUSE-T 安装失败"
fi
# FSKit 扩展（macOS 15+ 用 FSKit 而非 kext），应能看到一条 org.fuset.fskit-srv.module
# 注意：不要把 pluginkit | grep -q 直接接管道 —— pipefail 下 grep 提前退出会让
# pluginkit 收到 SIGPIPE，整条管道被误判为失败。
if command -v pluginkit >/dev/null; then
  PLUGINS="$(pluginkit -m -A 2>/dev/null || true)"
  case "$PLUGINS" in
    *org.fuset*)
      echo "FSKit 扩展已注册：$(printf '%s\n' "$PLUGINS" | grep -o 'org\.fuset[^[:space:]]*' | head -1)" ;;
    *)
      warn "未检测到 org.fuset 扩展；若挂载失败，去 系统设置 → 通用 → 登录项与扩展 里放行 FUSE-T" ;;
  esac
fi

# --------------------------------------------------------- 2) Filen CLI ----
log "2/4 安装 Filen CLI（npm 版）"
NPM_GLOBAL_OUT="$(npm ls -g --depth=0 2>/dev/null || true)"
case "$NPM_GLOBAL_OUT" in
  *@filen/cli*)
    echo "已安装：$(printf '%s\n' "$NPM_GLOBAL_OUT" | awk '/@filen\/cli/ {print $2; exit}')" ;;
  *)
    run npm install -g @filen/cli ;;
esac

NPM_PREFIX="$(npm config get prefix)"
CLI_JS="$NPM_PREFIX/lib/node_modules/@filen/cli/build/index.js"
[ "$DRY_RUN" = 1 ] || [ -f "$CLI_JS" ] || die "找不到 CLI 入口: $CLI_JS"

# 处理历史坑：官方 curl 脚本装出的 bun 打包版（自报 0.0.0）在 macOS 上
# `filen mount` 会抛 "TypeError: Object is not a constructor"。
# 若 ~/.filen-cli/bin/filen 是真实文件而非软链，且版本为 0.0.0，就把它换成 npm 版。
if [ -f "$DATA_DIR/bin/filen" ] && [ ! -L "$DATA_DIR/bin/filen" ]; then
  BUN_VER="$("$DATA_DIR/bin/filen" --version 2>/dev/null | head -1 || true)"
  case "$BUN_VER" in
    *" 0.0.0"*)
      log "检测到会崩的 bun 构建（${BUN_VER}），替换为 npm 版"
      run mv "$DATA_DIR/bin/filen" "$DATA_DIR/bin/filen.0.0.0-broken-bak"
      run ln -sf "$NPM_PREFIX/bin/filen" "$DATA_DIR/bin/filen"
      ;;
  esac
fi

# 只换文件不等于「用户敲的 filen 已修好」：PATH 里可能还排着别的 filen，
# 或 shell 配置里留着 filen() 包装函数（绕过 PATH，卸载 CLI 后变成死引用）。
if [ "$DRY_RUN" = 0 ]; then
  RESOLVED="$(command -v filen 2>/dev/null || true)"
  if [ "$RESOLVED" = "$NPM_PREFIX/bin/filen" ]; then
    echo "filen 解析正常：$RESOLVED"
  elif [ -n "$RESOLVED" ]; then
    warn "filen 解析到 ${RESOLVED}（非 npm 版 ${NPM_PREFIX}/bin/filen）；用 which -a filen 查 PATH 顺序"
  else
    warn "PATH 里找不到 filen，请把 $NPM_PREFIX/bin 加进 PATH"
  fi
  for RC in "$HOME/.zshrc" "$HOME/.bashrc" "$HOME/.bash_profile"; do
    [ -f "$RC" ] || continue
    if grep -qE '^[[:space:]]*(function[[:space:]]+)?filen[[:space:]]*\(\)' "$RC" 2>/dev/null; then
      warn "$RC 里有 filen() shell 函数，会覆盖 PATH 查找（卸载 CLI 后变成死引用），建议删掉"
    fi
  done
fi

log "3/4 检查登录状态"
FILEN_BIN="$(command -v filen 2>/dev/null || true)"
[ -n "$FILEN_BIN" ] || FILEN_BIN="$NPM_PREFIX/bin/filen"
if [ "$DRY_RUN" = 1 ]; then
  echo "[dry-run] $FILEN_BIN --skip-update whoami"
elif ! "$FILEN_BIN" --skip-update whoami >/dev/null 2>&1; then
  echo "尚未登录。下面会提示输入 Filen 邮箱 / 密码（+2FA），问是否保存时请选 y。"
  "$FILEN_BIN" --skip-update whoami || die "登录失败，请手动运行 filen 完成登录后重跑本脚本"
fi

# ------------------------------------------------- 4) 挂载点 + LaunchAgent ----
log "4/4 配置开机自动挂载"
run mkdir -p "$MOUNT_POINT"
run mkdir -p "$DATA_DIR"

# mount 表里查本挂载点；用 awk 而不是 `mount | grep -q`（pipefail + grep 提前退出会误判）
mount_line() { mount | awk -v p=" on $MOUNT_POINT " 'index($0, p) { print; exit }'; }

if [ -f "$PLIST" ]; then
  echo "已存在 ${PLIST}，将覆盖"
fi

# node 用 brew 的稳定软链，避免 nvm/版本升级后路径失效
NODE_BIN="$(command -v node)"
[ -x /opt/homebrew/bin/node ] && NODE_BIN=/opt/homebrew/bin/node

if [ "$DRY_RUN" = 1 ]; then
  echo "[dry-run] 写入 $PLIST (node=$NODE_BIN, mount=$MOUNT_POINT)"
else
  cat > "$PLIST" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$LABEL</string>

	<key>ProgramArguments</key>
	<array>
		<string>$NODE_BIN</string>
		<string>$CLI_JS</string>
		<string>--skip-update</string>
		<string>mount</string>
		<string>$MOUNT_POINT</string>
	</array>

	<key>RunAtLoad</key>
	<true/>

	<key>KeepAlive</key>
	<dict>
		<key>SuccessfulExit</key>
		<false/>
	</dict>

	<key>ThrottleInterval</key>
	<integer>60</integer>

	<key>ProcessType</key>
	<string>Background</string>

	<key>StandardOutPath</key>
	<string>$LOG_OUT</string>
	<key>StandardErrorPath</key>
	<string>$LOG_ERR</string>
</dict>
</plist>
PLIST_EOF
fi

run launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
run launchctl bootstrap "gui/$(id -u)" "$PLIST"

# 等待挂载就绪
if [ "$DRY_RUN" = 0 ]; then
  for _ in $(seq 1 20); do
    [ -n "$(mount_line)" ] && break
    sleep 2
  done
fi

# ------------------------------------------------------------------ 验证 ----
log "验证"
if [ "$DRY_RUN" = 1 ]; then
  echo "[dry-run] mount | grep \" on $MOUNT_POINT \"; ls \"$MOUNT_POINT\""
  exit 0
fi

launchctl print "gui/$(id -u)/$LABEL" 2>/dev/null | awk '/^[[:space:]]+(state|pid) =/ {print; if (++n==2) exit}' || true
MLINE="$(mount_line)"
if [ -n "$MLINE" ]; then
  echo "✅ 已挂载：$MLINE"
  df -h "$MOUNT_POINT" | tail -1
  echo "--- 目录内容（前 8 项）---"
  ls "$MOUNT_POINT" | head -8
else
  warn "尚未挂载，检查日志："
  tail -5 "$LOG_OUT" 2>/dev/null || true
  tail -5 "$LOG_ERR" 2>/dev/null || true
  die "挂载失败"
fi

cat <<EOF

完成。日常使用：
  查看挂载      mount | grep -i filen
  临时停用      launchctl bootout gui/\$(id -u)/$LABEL && umount "$MOUNT_POINT"
  重新启用      launchctl bootstrap gui/\$(id -u) "$PLIST"
  彻底卸载      bash "$0" --uninstall
  日志          $LOG_OUT / $LOG_ERR
EOF
