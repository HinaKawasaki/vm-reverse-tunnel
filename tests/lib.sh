#!/usr/bin/env bash
# ============================================================================
#  tests/lib.sh —— 测试共用的等待工具（被 e2e.sh / connect.sh 等 source）
#
#  原则：**等条件，不等时间**。固定 sleep 是测试变慢和"偶发失败"的主要来源：
#  条件早就满足了还在睡，或者没满足就断言。
# ============================================================================

now_ms() { date +%s%3N 2>/dev/null || printf '%s' $(( SECONDS * 1000 )); }

# wait_until <超时毫秒> <命令...>：条件成立即返回 0，超时返回 1。50ms 轮询。
wait_until() {
  local timeout_ms="${1:-5000}"; shift
  local deadline=$(( $(now_ms) + timeout_ms ))
  while :; do
    "$@" >/dev/null 2>&1 && return 0
    [ "$(now_ms)" -ge "$deadline" ] && return 1
    sleep 0.05
  done
}

# wait_gone <超时毫秒> <命令...>：条件"持续不成立"才算成功（用于等进程/端口消失）
wait_gone() {
  local timeout_ms="${1:-5000}"; shift
  local deadline=$(( $(now_ms) + timeout_ms ))
  while :; do
    "$@" >/dev/null 2>&1 || return 0
    [ "$(now_ms)" -ge "$deadline" ] && return 1
    sleep 0.05
  done
}

port_listening() { ss -tlnH 2>/dev/null | grep -qE ":$1\b"; }
port_free()      { ! port_listening "$1"; }

wait_port_up()   { wait_until "${2:-5000}" port_listening "$1"; }
wait_port_free() { wait_gone  "${2:-5000}" port_listening "$1"; }

# wait_log <文件> <正则> <超时秒>：日志出现即返回
wait_log() {
  local f="$1" pat="$2" secs="${3:-10}"
  wait_until $(( secs * 1000 )) grep -qE "$pat" "$f"
}
