#!/usr/bin/env bash
# shellcheck disable=SC2034  # read_state 的 STATE_* 由调用方使用
# ============================================================================
#  lib/common.sh —— 共用的小工具（被 daemon / vmrt 等 source）
# ============================================================================

# 日志前缀：daemon 沿用 dsh-tunnel，CLI 用 vmrt
LOG_TAG="${LOG_TAG:-vmrt}"
log() { printf '%s [%s] %s\n' "$(date '+%F %T')" "$LOG_TAG" "$*"; }

now_ms() { date +%s%3N 2>/dev/null || printf '%s' $(( SECONDS * 1000 )); }

die() { printf '错误：%s\n' "$*" >&2; exit 1; }

need_cmd() {
  local missing=0 c
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || { printf '缺少命令：%s\n' "$c" >&2; missing=1; }
  done
  [ "$missing" -eq 0 ] || exit 2
}

default_gateway() { ip route show default 2>/dev/null | awk '{print $3; exit}'; }

# 读 daemon 写的状态缓存（端口 / mux 套接字 / pid）。返回 1 = 没有可用状态。
read_state() {
  STATE_FOUND=0 STATE_PORT="" STATE_SOCK="" STATE_PID="" STATE_TIME=""
  [ -r "${STATE_FILE:-}" ] || return 1
  local k v
  while IFS='=' read -r k v; do
    case "$k" in
      STATE_PORT) STATE_PORT="$v" ;;
      STATE_SOCK) STATE_SOCK="$v" ;;
      STATE_PID)  STATE_PID="$v" ;;
      STATE_TIME) STATE_TIME="$v" ;;
    esac
  done <"$STATE_FILE"
  case "${STATE_PID:-}" in
    ''|*[!0-9]*) return 1 ;;
  esac
  kill -0 "$STATE_PID" 2>/dev/null || return 1
  STATE_FOUND=1
  return 0
}

# ssh 探测宿主机时是否复用主连接（能省 450ms）
mux_opts() {
  if [ -n "${STATE_SOCK:-}" ] && [ -S "$STATE_SOCK" ] \
     && timeout 5 ssh -O check -S "$STATE_SOCK" "$SSH_USER@$SSH_HOST" >/dev/null 2>&1; then
    printf '%s\n' "-S" "$STATE_SOCK"
  fi
}
