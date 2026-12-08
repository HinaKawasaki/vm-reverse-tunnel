#!/usr/bin/env bash
# ============================================================================
#  tests/connect.sh —— 建连判定的单元级测试（**不需要 sshd，不需要 root**）
#
#  tunnel.sh 现在用「常驻 SSH 主连接 + ssh -O forward/cancel」管理隧道，
#  这里用一个假 ssh 精确模拟 mux 行为，覆盖：
#    C1 正常：主连接就绪 → 加转发成功 → 判定已建立
#    C2 首选端口被占：-O forward 同步失败 → 立刻回退到第二候选
#    C3 主连接建不起来：报错并重试，不会卡死
#    C4 所有候选都失败：明确汇总
#    C5 回退状态 + 首选空出：先加新转发再撤旧转发（不断线升级）
#    C6 主连接中途退出：判定断开并重连
#    C7 SIGTERM：收尸退出，日志有收尸记录
#
#  用法： bash tests/connect.sh [tunnel.sh 路径]
# ============================================================================
set -uo pipefail

TUNNEL="${1:-${TUNNEL_SH:-./tunnel.sh}}"
W="$(mktemp -d /tmp/vrt-connect.XXXXXX)"
LOG="$W/tun.log"
SVC_PORT="${SVC_PORT:-18091}"
TUN_PID=""
SVC_PID=""
pass=0; fail=0

ok()  { printf '  \033[32m✓\033[0m %s\n' "$*"; pass=$((pass+1)); }
bad() { printf '  \033[31m✗\033[0m %s\n' "$*"; fail=$((fail+1)); }
sec() { printf '\n\033[1m%s\033[0m\n' "$*"; }

cleanup() {
  stop_tunnel
  [ -n "$SVC_PID" ] && kill "$SVC_PID" 2>/dev/null
  rm -rf "$W"
}
trap cleanup EXIT INT TERM

[ -f "$TUNNEL" ] || { echo "找不到 $TUNNEL"; exit 2; }

# ── 假 ssh：模拟主连接 + mux 命令 ───────────────────────────────────────────
mkdir -p "$W/bin"
cat > "$W/bin/ssh" <<'SH'
#!/usr/bin/env bash
# 解析：-S <sock> / -O <cmd> / -R <spec> / -M；其余参数忽略
sock=""; op=""; rspec=""; has_M=0; last=""
while [ $# -gt 0 ]; do
  case "$1" in
    -S) sock="$2"; shift 2 ;;
    -O) op="$2"; shift 2 ;;
    -R) rspec="$2"; shift 2 ;;
    -M) has_M=1; shift ;;
    -o|-i|-p|-l|-F|-J|-e|-b|-c|-m|-W) shift 2 ;;
    -*) shift ;;
    *) last="$1"; shift ;;
  esac
done
port=""; [ -n "$rspec" ] && port="$(printf '%s' "$rspec" | cut -d: -f2)"

# 执行远程命令（host_port_state 探测）：只有包含 ss -tlnH 的调用走这里
case "$last" in
  *"ss -tlnH"*)
    p="$(printf '%s' "$last" | grep -oE '\[:\.\][0-9]+' | grep -oE '[0-9]+' | head -1)"
    if [ -n "$sock" ] && [ -f "$sock.hostports" ] && grep -qx "$p" "$sock.hostports" 2>/dev/null; then
      echo BUSY; exit 0
    fi
    echo FREE; exit 0 ;;
esac

case "$op" in
  check)   if [ -f "$sock.pid" ] && kill -0 "$(cat "$sock.pid")" 2>/dev/null; then exit 0; fi; exit 255 ;;
  forward) if [ "${FAKE_MODE:-ok}" = busy ] && { [ -z "${FAKE_BUSY_PORT:-}" ] || [ "$port" = "$FAKE_BUSY_PORT" ]; } && [ ! -f "$sock.released" ]; then
             printf 'mux_client_forward: forwarding request failed: remote port forwarding failed for listen port %s\n' "$port" >&2
             exit 255
           fi
           echo "$port" >> "$sock.ports"; exit 0 ;;
  cancel)  if [ -f "$sock.ports" ]; then grep -vx "$port" "$sock.ports" > "$sock.ports.tmp" 2>/dev/null; mv "$sock.ports.tmp" "$sock.ports"; fi; exit 0 ;;
  exit)    [ -f "$sock.pid" ] && kill "$(cat "$sock.pid")" 2>/dev/null; rm -f "$sock.pid" "$sock.ports" "$sock.hostports"; exit 0 ;;
esac

# 主连接（-M）
if [ "$has_M" = 1 ]; then
  case "${FAKE_MASTER:-alive}" in
    dead) printf 'ssh: connect to host 127.0.0.1 port 22: Connection refused\n' >&2; exit 255 ;;
    die)  echo $$ > "$sock.pid"; sleep 1; exit 255 ;;
    *)    echo $$ > "$sock.pid"; exec sleep 30 ;;
  esac
fi
exit 255
SH
chmod +x "$W/bin/ssh"

# ── 假后端：只为了让 svc_ready 的 /dev/tcp 能连上 ───────────────────────────
mkdir -p "$W/www" && printf 'ok\n' > "$W/www/index.html"
( cd "$W/www" && exec python3 -m http.server "$SVC_PORT" --bind 127.0.0.1 ) >/dev/null 2>&1 &
SVC_PID=$!
for _ in $(seq 1 40); do (exec 3<>/dev/tcp/127.0.0.1/"$SVC_PORT") 2>/dev/null && break; sleep 0.1; done

# ── 工具 ────────────────────────────────────────────────────────────────────
start_tunnel() {  # start_tunnel <候选端口串> [UPGRADE_CHECK_SEC] [FAKE_MASTER]
  : > "$LOG"
  env -i PATH="$W/bin:/usr/local/bin:/usr/bin:/bin" HOME="$HOME" TMPDIR="$W" DSH_TUNNEL_CONF=/dev/null \
      FAKE_MODE="${FAKE_MODE:-ok}" FAKE_BUSY_PORT="${FAKE_BUSY_PORT:-}" FAKE_MASTER="${3:-alive}" \
      SSH_HOST=127.0.0.1 SSH_PORT=22 SSH_USER=test SSH_KEY=/dev/null \
      LOCAL_ADDR=127.0.0.1 LOCAL_PORT="$SVC_PORT" HOST_ADDR=127.0.0.1 \
      HOST_PORT_CANDIDATES="$1" UPGRADE_CHECK_SEC="${2:-999}" \
      RETRY_SEC=1 DSH_POLL_SEC=1 HEALTH_CHECK_SEC=1 MASTER_WAIT_SEC=3 LOCK_FILE="$W/lock" \
      STATE_DIR="$W/state" \
      setsid bash "$TUNNEL" >>"$LOG" 2>&1 &
  TUN_PID=$!
  sleep 0.15
}
stop_tunnel() {
  [ -n "$TUN_PID" ] || return 0
  kill -TERM -"$TUN_PID" 2>/dev/null
  for _ in $(seq 1 30); do kill -0 "$TUN_PID" 2>/dev/null || break; sleep 0.1; done
  kill -KILL -"$TUN_PID" 2>/dev/null
  wait "$TUN_PID" 2>/dev/null
  TUN_PID=""
}
wait_log() { local pat="$1" n=$(( ${2:-5} * 20 ))
  for _ in $(seq 1 "$n"); do grep -qE "$pat" "$LOG" 2>/dev/null && return 0; sleep 0.05; done; return 1; }
now_ms() { date +%s%3N; }
show_log() { sed -n '1,12p' "$LOG" | sed 's/^/      │ /'; }
sock() { ls "$W"/dsh-tunnel.*.sock.pid 2>/dev/null | head -1 | sed 's/\.pid$//'; }

# ── C1：正常建连 ────────────────────────────────────────────────────────────
sec "C1. 主连接就绪 + 转发成功 → 判定已建立"
t0=$(now_ms)
start_tunnel "19001 19002"
if wait_log "隧道已建立.*19001" 5; then
  dt=$(( $(now_ms) - t0 ))
  ok "建立了隧道（含主连接就绪）"
  [ "$dt" -lt 1500 ] && ok "从启动到判定建立 ${dt}ms（旧实现固定等 4s+）" || bad "太慢：${dt}ms"
else
  bad "5s 内没建立"; show_log
fi
grep -q "SSH 主连接就绪" "$LOG" && ok "日志区分了「主连接就绪」与「转发建立」" || bad "缺少主连接日志"
if [ -r "$W/state/state" ] && grep -qx 'STATE_PORT=19001' "$W/state/state"; then
  ok "状态缓存已写入（STATE_PORT=19001）"
else
  bad "没有写状态缓存"; sed -n '1,5p' "$W/state/state" 2>/dev/null
fi
stop_tunnel

# ── C2：首选端口被占 → 同步失败并回退 ──────────────────────────────────────
sec "C2. 首选端口被占 → -O forward 同步失败 → 回退到第二候选"
FAKE_MODE=busy FAKE_BUSY_PORT=19001 start_tunnel "19001 19002"
if wait_log "落地端口 19001 不可用" 5; then
  ok "识别出首选端口被占：$(grep -oE '落地端口 19001 不可用（[^）]*）' "$LOG" | head -1)"
else
  bad "没有识别出被占"; show_log
fi
if wait_log "隧道已建立.*19002" 5; then ok "自动回退到 19002"; else bad "没有回退"; show_log; fi
stop_tunnel

# ── C3：主连接建不起来 ──────────────────────────────────────────────────────
sec "C3. 主连接建不起来 → 明确报错并重试"
start_tunnel "19001 19002" 999 dead
if wait_log "SSH 主连接失败" 5; then ok "报出了主连接失败原因"; else bad "没有报错"; show_log; fi
if wait_log "无法与宿主机建立 SSH 主连接" 5; then ok "走了重试路径（不是卡死）"; else bad "没有重试"; show_log; fi
stop_tunnel

# ── C4：所有候选都失败 ──────────────────────────────────────────────────────
sec "C4. 所有候选都失败 → 明确汇总"
FAKE_MODE=busy start_tunnel "19001 19002"
if wait_log "候选端口全部失败" 5; then ok "打印了汇总"; else bad "没有汇总"; show_log; fi
stop_tunnel

# ── C5：回退状态 + 首选空出 → 不断线升级 ────────────────────────────────────
sec "C5. 首选端口空出 → 先加新转发、再撤旧转发（不断线）"
FAKE_MODE=busy FAKE_BUSY_PORT=19001 start_tunnel "19001 19002" 1
if wait_log "隧道已建立.*19002" 5; then ok "先落在回退端口 19002"; else bad "没落到 19002"; show_log; fi
s=$(sock); [ -n "$s" ] && printf '19001\n' > "$s.hostports"   # 探测：首选仍被占
sleep 1.2
grep -q "升级" "$LOG" && bad "首选仍被占却升级了" || ok "首选 BUSY 时不升级"
rm -f "$s.hostports"; : > "$s.released"                    # 首选空出（假 ssh 不再回绝）
if wait_log "首选端口 19001 已空出，升级" 6; then ok "探测到 FREE 后升级"; else bad "没有升级"; show_log; fi
sleep 0.5
if [ -f "$s.ports" ] && grep -qx 19002 "$s.ports"; then bad "旧端口 19002 的转发没撤"; else ok "旧端口转发已撤（只留首选）"; fi
if grep -qx 'STATE_PORT=19001' "$W/state/state" 2>/dev/null; then ok "升级后状态缓存同步更新"; else bad "升级后状态没更新"; fi
stop_tunnel

# ── C6：主连接中途退出 → 判定断开并重连 ────────────────────────────────────
sec "C6. 主连接中途退出 → 判定断开并重连"
start_tunnel "19001 19002" 999 die
if wait_log "隧道已建立.*19001" 5; then ok "先建立"; else bad "没建立"; show_log; fi
if wait_log "隧道断开（主连接退出）" 6; then ok "识别出主连接退出"; else bad "没有识别断开"; show_log; fi
reconnected=0
for _ in $(seq 1 80); do
  [ "$(grep -c 'SSH 主连接就绪' "$LOG" 2>/dev/null)" -ge 2 ] && { reconnected=1; break; }
  sleep 0.1
done
[ "$reconnected" = 1 ] && ok "自动重连（第二次主连接就绪）" || { bad "没有重连"; show_log; }
stop_tunnel

# ── C7：SIGTERM 收尸 ────────────────────────────────────────────────────────
sec "C7. SIGTERM → 收尸退出"
start_tunnel "19001 19002"
wait_log "隧道已建立" 5 || true
kill -TERM -"$TUN_PID" 2>/dev/null
if wait_log "收到停止信号" 5; then ok "打印了收尸日志"; else bad "没有收尸日志"; show_log; fi
for _ in $(seq 1 30); do kill -0 "$TUN_PID" 2>/dev/null || break; sleep 0.1; done
kill -0 "$TUN_PID" 2>/dev/null && bad "进程没有退出" || ok "进程已退出"
[ -f "$W/state/state" ] && bad "退出后状态缓存没清" || ok "退出后状态缓存已清"
TUN_PID=""

# ── 汇总 ────────────────────────────────────────────────────────────────────
sec "汇总"
printf '  通过 %d，失败 %d\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
