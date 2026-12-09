#!/bin/bash
# =============================================================================
# filen-mount-watchdog.sh —— Filen 挂载看门狗（带防抖）
#
# 背景：filen mount 进程在休眠唤醒 / 网络切换 / 服务端断连时，会因内部 NFS
# socket 的未捕获 error 事件以 exit 1 退出；launchd 的 KeepAlive 会重拉，但
# 有时拉起来的是「影子进程」——进程活着、mount 表里却没有挂载。
# 本脚本由 launchd 每 5 分钟跑一次，发现挂载缺失且**连续 N 次**都缺失才动手。
#
# 用法：
#   bash filen-mount-watchdog.sh --install     # 装 LaunchAgent（每 300s 检查一次）
#   bash filen-mount-watchdog.sh --uninstall   # 停用并删除 LaunchAgent
#   bash filen-mount-watchdog.sh --status      # 看状态、计数、最近日志
#   bash filen-mount-watchdog.sh               # 单次检查（launchd 就是调这个）
#
# 防抖：StartInterval=300 × THRESHOLD=3 → 连续 15 分钟没挂载才 kickstart，
#       避免刚启动/正在重连时被反复打断；kickstart 后计数清零，下次再动手
#       至少又是 15 分钟以后。
#
# 环境变量（调试用，正常不需要改）：
#   FILEN_WATCH_LABEL     要守护的 LaunchAgent 标签，默认 com.<user>.filen-mount
#   FILEN_WATCH_MOUNT     挂载点，默认 ~/Filen
#   FILEN_WATCH_THRESHOLD 连续失败阈值，默认 3
# =============================================================================
set -uo pipefail

MOUNT_POINT="${FILEN_WATCH_MOUNT:-$HOME/Filen}"
WATCH_LABEL="${FILEN_WATCH_LABEL:-com.$(id -un).filen-mount}"
THRESHOLD="${FILEN_WATCH_THRESHOLD:-3}"

DATA_DIR="$HOME/.filen-cli"
STATE="$DATA_DIR/watchdog.fails"
LOG="$DATA_DIR/watchdog.log"
LOCK="$DATA_DIR/watchdog.lock"
PLIST="$HOME/Library/LaunchAgents/com.$(id -un).filen-mount-watchdog.plist"
WATCH_LABEL_FULL="com.$(id -un).filen-mount-watchdog"
SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"

log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$LOG"; }

# 挂载表里是否真有这个挂载点（用 awk 的 index，避免路径含空格/正则元字符时误判）
is_mounted() {
  mount | awk -v p=" on $MOUNT_POINT (" 'index($0, p) { found = 1 } END { exit !found }'
}

# 服务是否还加载着。用户主动 bootout 时不该被看门狗偷偷拉起
service_loaded() {
  launchctl print "gui/$(id -u)/$WATCH_LABEL" >/dev/null 2>&1
}

trim_log() {
  [ -f "$LOG" ] || return 0
  [ "$(wc -l <"$LOG")" -gt 400 ] || return 0
  tail -200 "$LOG" >"$LOG.tmp" && mv "$LOG.tmp" "$LOG"
}

# 上一次检查还没结束（或崩溃）时留下的锁，超过 10 分钟视为残留
acquire_lock() {
  if ! mkdir "$LOCK" 2>/dev/null; then
    if [ -n "$(find "$LOCK" -maxdepth 0 -mmin +10 2>/dev/null)" ]; then
      rmdir "$LOCK" 2>/dev/null
      mkdir "$LOCK" 2>/dev/null || return 1
    else
      return 1
    fi
  fi
  return 0
}
release_lock() { rmdir "$LOCK" 2>/dev/null || true; }

do_check() {
  mkdir -p "$DATA_DIR"
  trim_log
  if ! acquire_lock; then
    log "上一次检查未结束，跳过"
    return 0
  fi
  trap release_lock EXIT

  if ! service_loaded; then
    log "服务 $WATCH_LABEL 未加载（视为主动停用），跳过"
    return 0
  fi

  if is_mounted; then
    if [ -f "$STATE" ]; then
      rm -f "$STATE"
      log "已挂载，失败计数清零"
    fi
    return 0
  fi

  local fails
  fails=$(( $(cat "$STATE" 2>/dev/null || echo 0) + 1 ))
  if [ "$fails" -lt "$THRESHOLD" ]; then
    echo "$fails" >"$STATE"
    log "未挂载（连续 ${fails}/${THRESHOLD}），继续观察"
    return 0
  fi

  rm -f "$STATE"
  log "未挂载（连续 ${fails} 次 ≥ ${THRESHOLD}），kickstart ${WATCH_LABEL}"
  if ! launchctl kickstart -k "gui/$(id -u)/$WATCH_LABEL" 2>>"$LOG"; then
    log "kickstart 失败"
    return 1
  fi

  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do
    sleep 2
    if is_mounted; then
      log "恢复成功（约 $((i * 2))s）"
      return 0
    fi
  done
  log "kickstart 后 20s 仍未挂载，等下一轮再试"
  return 1
}

do_install() {
  mkdir -p "$HOME/Library/LaunchAgents" "$DATA_DIR"
  cat >"$PLIST" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$WATCH_LABEL_FULL</string>

	<key>ProgramArguments</key>
	<array>
		<string>/bin/bash</string>
		<string>$SELF</string>
	</array>

	<key>StartInterval</key>
	<integer>300</integer>

	<key>RunAtLoad</key>
	<true/>

	<key>ProcessType</key>
	<string>Background</string>

	<key>StandardOutPath</key>
	<string>$DATA_DIR/watchdog.launchd.log</string>
	<key>StandardErrorPath</key>
	<string>$DATA_DIR/watchdog.launchd.log</string>
</dict>
</plist>
PLIST_EOF
  launchctl bootout "gui/$(id -u)/$WATCH_LABEL_FULL" 2>/dev/null || true
  launchctl bootstrap "gui/$(id -u)" "$PLIST" || { echo "bootstrap 失败（在受限环境里会被拦，请换普通终端）"; return 1; }
  echo "已安装：$PLIST"
  echo "  每 300s 检查一次，连续 $THRESHOLD 次（15 分钟）没挂载才 kickstart"
  echo "  日志：$LOG"
}

do_uninstall() {
  launchctl bootout "gui/$(id -u)/$WATCH_LABEL_FULL" 2>/dev/null || true
  rm -f "$PLIST" "$STATE"
  echo "已停用并删除看门狗（${WATCH_LABEL_FULL}）"
}

do_status() {
  echo "挂载点     : $MOUNT_POINT"
  if is_mounted; then echo "挂载状态   : 已挂载"; else echo "挂载状态   : 未挂载"; fi
  if service_loaded; then echo "被守护服务  : 已加载 ($WATCH_LABEL)"; else echo "被守护服务  : 未加载 ($WATCH_LABEL)"; fi
  if launchctl print "gui/$(id -u)/$WATCH_LABEL_FULL" >/dev/null 2>&1; then
    echo "看门狗本身  : 已加载 ($WATCH_LABEL_FULL)"
  else
    echo "看门狗本身  : 未加载"
  fi
  echo "连续失败计数: $(cat "$STATE" 2>/dev/null || echo 0)/$THRESHOLD"
  echo "--- 最近 8 条日志 ---"
  tail -8 "$LOG" 2>/dev/null || echo "(暂无)"
}

case "${1:---check}" in
  --install)   do_install ;;
  --uninstall) do_uninstall ;;
  --status)    do_status ;;
  --check|"")  do_check ;;
  -h|--help)   sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//' ;;
  *)           echo "未知参数：$1（--install / --uninstall / --status / --check）" >&2; exit 2 ;;
esac
