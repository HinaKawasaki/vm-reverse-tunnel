#!/usr/bin/env bash
# ============================================================================
#  dsh-tunnel.sh — 在【虚拟机】内守护「宿主机 ⇠ 反向 SSH 隧道 ⇠ 虚拟机服务」
#
#   虚拟机 (guest)                                宿主机 (host, sshd)
#     本地服务 127.0.0.1:3080  ──ssh -R──▶     127.0.0.1:3080  （首选）
#                                              127.0.0.1:3000  （3080 被别的
#                                                               进程占用时回退）
#
#  行为：
#    1. 轮询虚拟机 127.0.0.1:LOCAL_PORT（bash /dev/tcp），服务没起来就等；
#    2. 建一条【常驻 SSH 主连接】（-M），之后用 `ssh -O forward/cancel` 在它上面
#       增删远程转发：
#         · 端口被占时 sshd 同步回绝，`-O forward` 立刻以非 0 退出 → 换下一个候选，
#           **不再**"连上后等几秒看它死没死"（旧实现的 READY_GRACE）；
#         · 升级回首选端口 = 先加新转发、再撤旧转发，**不断线**；
#         · 所有探测共用这条连接（实测 450ms → 20ms）；
#    3. 隧道存活期间每 HEALTH_CHECK_SEC 秒回探一次本地服务：服务挂了就主动
#       断开隧道触发重连，避免宿主机端口"假活着"（能连上但 502/refused）；
#    4. 主连接断开 → sleep RETRY_SEC → 回到第 1 步；
#    5. 若当前落在回退端口上，每 UPGRADE_CHECK_SEC 检查一次首选端口是否空出，
#       只在【确认为 FREE】时升级；探测失败（UNKNOWN）不动；
#    6. 单实例锁：同一台机器上重复启动会直接退出，不会两份互抢端口；
#    7. 收到 SIGTERM/SIGINT 时撤转发、关主连接、收尸退出（systemd stop 用）。
#
#  可覆盖配置：/etc/default/dsh-tunnel（见 dsh-tunnel.default）
#
#  不限于 dsh web：任何「只监听回环」的 TCP 服务都能用，只需把 LOCAL_PORT 指过去；
#  想要更强的健康判断（端口开着但服务没就绪）就设 HEALTH_URL。
#
#  设计说明见 docs/architecture.md 与 docs/port-strategy.md。
# ============================================================================
set -u

# ── 共用库：common.sh（日志/时间/工具）+ config.sh（唯一配置来源）───────────
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR=""
for _d in "$SELF_DIR/lib" "$SELF_DIR"; do
  if [ -r "$_d/common.sh" ] && [ -r "$_d/config.sh" ]; then LIB_DIR="$_d"; break; fi
done
[ -n "$LIB_DIR" ] || { echo "错误：找不到 lib/common.sh 与 lib/config.sh" >&2; exit 1; }
# shellcheck source=lib/common.sh
. "$LIB_DIR/common.sh"
# shellcheck source=lib/config.sh
. "$LIB_DIR/config.sh"
# shellcheck disable=SC2034  # 由 lib/common.sh 的 log() 使用
LOG_TAG=dsh-tunnel

SSH_OPTS=(
  -o ExitOnForwardFailure=yes
  -o ServerAliveInterval=5
  -o ServerAliveCountMax=3
  -o StrictHostKeyChecking=accept-new
  -o BatchMode=yes
  -o IdentitiesOnly=yes
  -o ConnectTimeout="$SSH_CONNECT_TIMEOUT"
  -i "$SSH_KEY"
  -p "$SSH_PORT"
)

MASTER_PID=""
CTL_SOCK=""         # 这条主连接的 ControlPath
MASTER_LOG=""       # 主连接的 stderr（诊断用）
CURRENT_PORT=""
MUX_ERR=""          # 最近一次 -O 操作的错误摘要

# 本地服务是否可用。
#   默认：TCP 连通性（/dev/tcp，不依赖 ss/netstat）
#   HEALTH_URL 非空：改用 HTTP 探活（能识别"端口开着但服务 500/未就绪"）
svc_ready() {
  if [ -n "$HEALTH_URL" ]; then
    curl -fsS --max-time 3 -o /dev/null "$HEALTH_URL" 2>/dev/null
  else
    (exec 3<>"/dev/tcp/${LOCAL_ADDR}/${LOCAL_PORT}") >/dev/null 2>&1
  fi
}

# ── 状态缓存（供 CLI 工具读取）──────────────────────────────────────────────
# vmrt-url / vmrt-verify 每次自己建 SSH 连接要 450ms；这里把"隧道现在落在哪、
# 用哪条 mux 套接字"落盘，CLI 直接读，并可用套接字复用连接。
write_state() {
  local tmp
  mkdir -p "$STATE_DIR" 2>/dev/null || return 0
  tmp="$STATE_FILE.tmp.$$"
  { {
    printf '# 由 dsh-tunnel.sh 自动写入（%s），勿手改\n' "$(date '+%F %T')"
    printf 'STATE_TIME=%s\n'     "$(date +%s)"
    printf 'STATE_PID=%s\n'      "$$"
    printf 'STATE_SOCK=%s\n'     "${CTL_SOCK:-}"
    printf 'STATE_PORT=%s\n'     "${CURRENT_PORT:-}"
    printf 'STATE_HOST=%s\n'     "$SSH_HOST"
    printf 'STATE_SSH_PORT=%s\n' "$SSH_PORT"
    printf 'STATE_SSH_USER=%s\n' "$SSH_USER"
    printf 'STATE_LOCAL_PORT=%s\n' "$LOCAL_PORT"
    printf 'STATE_LABEL=%s\n'    "$SERVICE_LABEL"
  } >"$tmp"; } 2>/dev/null || { rm -f "$tmp"; return 0; }
  chmod 600 "$tmp" 2>/dev/null
  mv -f "$tmp" "$STATE_FILE" 2>/dev/null || rm -f "$tmp"
}
clear_state() { [ -n "${STATE_FILE:-}" ] && rm -f "$STATE_FILE" 2>/dev/null; return 0; }

# ── SSH 主连接与转发（见 docs/port-strategy.md）──────────────────────────────
master_alive() { [ -n "$MASTER_PID" ] && kill -0 "$MASTER_PID" 2>/dev/null; }

# 在已有主连接上执行一条 mux 命令（check/forward/cancel/exit）
mux_run() {
  local sub="$1"; shift
  timeout "$MUX_TIMEOUT_SEC" ssh -S "$CTL_SOCK" -O "$sub" "$@" "$SSH_USER@$SSH_HOST" 2>&1
}

# 加一条远程转发。返回 0=成功；非 0=该端口不可用（MUX_ERR 里是原因）。
forward_add() {
  local port="$1" out rc
  out=$(mux_run forward -R "${HOST_ADDR}:${port}:${LOCAL_ADDR}:${LOCAL_PORT}")
  rc=$?
  MUX_ERR=""
  if [ "$rc" -ne 0 ]; then
    MUX_ERR="$(printf '%s' "$out" | grep -iE 'fail|error|refus' | head -1)"
    [ -n "$MUX_ERR" ] || MUX_ERR="$(printf '%s' "$out" | head -1)"
    [ -n "$MUX_ERR" ] || MUX_ERR="rc=${rc}"
  fi
  return "$rc"
}

# 撤一条转发（失败只记日志，不影响主流程）
forward_del() {
  local port="$1" out
  if ! out=$(mux_run cancel -R "${HOST_ADDR}:${port}:${LOCAL_ADDR}:${LOCAL_PORT}"); then
    log "警告：撤销转发 ${port} 失败（${out:-无输出}）"
  fi
}

# 建主连接：等 `-O check` 成功（认证完成、mux 就绪），而不是猜时间
start_master() {
  local start
  CTL_SOCK="${TMPDIR:-/tmp}/dsh-tunnel.$$.sock"
  rm -f "$CTL_SOCK"
  MASTER_LOG=$(mktemp "${TMPDIR:-/tmp}/dsh-tunnel.XXXXXX.log" 2>/dev/null) || MASTER_LOG=/dev/null
  start=$(now_ms)
  ssh -N -M -S "$CTL_SOCK" "${SSH_OPTS[@]}" "$SSH_USER@$SSH_HOST" >>"$MASTER_LOG" 2>&1 &
  MASTER_PID=$!

  for _ in $(seq 1 $(( MASTER_WAIT_SEC * 10 ))); do
    if ! kill -0 "$MASTER_PID" 2>/dev/null; then
      log "SSH 主连接失败（ssh 已退出）：$(tail -2 "$MASTER_LOG" 2>/dev/null | tr '\n' ' ')"
      return 1
    fi
    if mux_run check >/dev/null 2>&1; then
      log "SSH 主连接就绪（pid ${MASTER_PID}，$(( $(now_ms) - start ))ms）"
      return 0
    fi
    sleep 0.1
  done
  log "SSH 主连接 ${MASTER_WAIT_SEC}s 内没就绪"
  return 1
}

stop_master() {
  clear_state
  if [ -n "$CTL_SOCK" ]; then
    mux_run exit >/dev/null 2>&1
  fi
  if [ -n "$MASTER_PID" ]; then
    kill -TERM "$MASTER_PID" 2>/dev/null
    wait "$MASTER_PID" 2>/dev/null
  fi
  [ -n "$CTL_SOCK" ] && rm -f "$CTL_SOCK"
  [ -n "$MASTER_LOG" ] && rm -f "$MASTER_LOG"
  MASTER_PID=""; CTL_SOCK=""; MASTER_LOG=""
}

# ── 单实例锁：避免手动实例与 systemd 实例互抢端口 ───────────────────────────
acquire_lock() {
  local f="$LOCK_FILE"
  if [ -z "$f" ]; then
    if [ -w /run ]; then
      f=/run/dsh-tunnel.lock
    else
      # 非 root 时 /run 不可写：先判断再选，别在这里硬试——
      # 重定向失败的那行 "权限不够" 会漏进 journal，看着像出错。
      f="${TMPDIR:-/tmp}/dsh-tunnel.$(id -u).lock"
    fi
  fi
  # 先确认能创建（子 shell 里试，错误一并丢弃），成功后再把 fd 9 留在当前进程
  if ! ( : >>"$f" ) 2>/dev/null; then
    log "警告：无法创建锁文件 ${f}，跳过单实例保护"
    return 0
  fi
  exec 9>>"$f" || return 0
  if ! flock -n 9; then
    log "已有实例在运行（锁 ${f}），本实例退出"
    exit 0
  fi
}

# 宿主机上某端口的状态：BUSY / FREE / UNKNOWN
# 关键：ss 不存在、ssh 连不上、输出看不懂，一律 UNKNOWN —— 绝不当作 FREE，
#       否则会每 UPGRADE_CHECK_SEC 秒误拆一条健康的隧道。
host_port_state() {
  local port="$1" out muxopt=()
  [ -n "$CTL_SOCK" ] && muxopt=(-S "$CTL_SOCK")
  out=$(ssh -T "${SSH_OPTS[@]}" "${muxopt[@]}" -o ClearAllForwardings=yes "$SSH_USER@$SSH_HOST" \
    "if ! command -v ss >/dev/null 2>&1; then echo UNKNOWN; exit 0; fi
     if ss -tlnH 2>/dev/null | awk '{print \$4}' | grep -qE '[:.]${port}\$'; then echo BUSY; else echo FREE; fi" \
    2>/dev/null) || true
  case "$out" in
    BUSY) printf 'BUSY' ;;
    FREE) printf 'FREE' ;;
    *)    printf 'UNKNOWN' ;;
  esac
}

cleanup() {
  log "收到停止信号，收尸退出（当前隧道端口：${CURRENT_PORT:-无}）"
  stop_master
  exit 0
}
trap cleanup TERM INT

# ── 主循环 ──────────────────────────────────────────────────────────────────
main() {
  local pref port tick upgrade_every t_fa
  acquire_lock
  if [ -n "$HEALTH_URL" ] && ! command -v curl >/dev/null 2>&1; then
    log "错误：设置了 HEALTH_URL 但没有 curl，无法做健康检查"
    exit 1
  fi
  pref=$(preferred_port)
  upgrade_every=$(( UPGRADE_CHECK_SEC / HEALTH_CHECK_SEC ))
  [ "$upgrade_every" -ge 1 ] || upgrade_every=1
  log "启动：${SSH_USER}@${SSH_HOST}:${SSH_PORT}  ←  落地端口候选 [${HOST_PORT_CANDIDATES}]  →  ${LOCAL_ADDR}:${LOCAL_PORT}（绑定 ${HOST_ADDR}）"

  while :; do
    while ! svc_ready; do
      log "等待${SERVICE_LABEL}就绪（${LOCAL_ADDR}:${LOCAL_PORT}${HEALTH_URL:+，健康检查 $HEALTH_URL}）..."
      sleep "$DSH_POLL_SEC"
    done

    if ! start_master; then
      log "无法与宿主机建立 SSH 主连接，${RETRY_SEC}s 后重试"
      stop_master
      sleep "$RETRY_SEC"
      continue
    fi

    # 选落地端口：`-O forward` 同步返回成功/失败，被占立刻换下一个候选
    port=""
    for p in $HOST_PORT_CANDIDATES; do
      t_fa=$(now_ms)
      if forward_add "$p"; then
        port="$p"
        break
      fi
      log "落地端口 ${p} 不可用（${MUX_ERR}，$(( $(now_ms) - t_fa ))ms），尝试下一个候选"
    done

    if [ -z "$port" ]; then
      log "候选端口全部失败 [${HOST_PORT_CANDIDATES}]，${RETRY_SEC}s 后重试"
      stop_master
      sleep "$RETRY_SEC"
      continue
    fi

    CURRENT_PORT=$port
    write_state
    log "隧道已建立（宿主机 ${HOST_ADDR}:${port} -> 本地服务 ${LOCAL_ADDR}:${LOCAL_PORT}）"

    tick=0
    while master_alive; do
      sleep "$HEALTH_CHECK_SEC"
      master_alive || break

      # 存活期健康检查：本地服务挂了就主动断开重连，别让宿主机端口"假活着"
      if ! svc_ready; then
        log "${SERVICE_LABEL} ${LOCAL_ADDR}:${LOCAL_PORT} 失联，主动断开隧道以触发重连"
        break
      fi

      [ "$CURRENT_PORT" = "$pref" ] && continue
      tick=$(( tick + 1 ))
      [ "$tick" -ge "$upgrade_every" ] || continue
      tick=0
      case "$(host_port_state "$pref")" in
        FREE)
          if forward_add "$pref"; then
            log "首选端口 ${pref} 已空出，升级（不断线）"
            forward_del "$CURRENT_PORT"
            CURRENT_PORT=$pref
            write_state
          else
            log "首选端口 ${pref} 探测为空但加转发失败（${MUX_ERR}），留在 ${CURRENT_PORT}"
          fi
          ;;
        BUSY)
          : ;;  # 首选仍被占，继续等
        *)
          log "无法确认首选端口 ${pref} 是否空出（探测失败），本轮不升级"
          ;;
      esac
    done

    log "隧道断开（主连接退出），${RETRY_SEC}s 后重连"
    CURRENT_PORT=""
    stop_master
    sleep "$RETRY_SEC"
  done
}

main "$@"
