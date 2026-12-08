#!/usr/bin/env bash
# ============================================================================
#  tests/connect.sh —— 建连判定的单元级测试（**不需要 sshd，不需要 root**）
#
#  用假 ssh 脚本模拟四种 ssh 行为，验证 tunnel.sh 的判定逻辑与回退顺序：
#    ok        ：连上后保持存活                     → 判定"已建立"
#    busy      ：立刻打印 remote port forwarding failed 并退出
#                                                    → 判定"被占用"，换下一个候选
#    dead      ：直接退出、无回访信息                → 判定"建立失败"，换下一个
#    busy_slow ：先存活一会儿再打印回绝并退出         → 建立后才暴露，仍要换下一个
#
#  为什么需要它：e2e 依赖真 sshd + 免密，很多机器（包括开发机）跑不了；
#  而这段判定逻辑的错误形式是"静默误判"，必须有能在任何机器上跑的测试。
#
#  用法：
#    bash tests/connect.sh [tunnel.sh 路径]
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
inf() { printf '  \033[33m•\033[0m %s\n' "$*"; }

cleanup() {
  stop_tunnel
  [ -n "$SVC_PID" ] && kill "$SVC_PID" 2>/dev/null
  rm -rf "$W"
}
trap cleanup EXIT INT TERM

[ -f "$TUNNEL" ] || { echo "找不到 $TUNNEL"; exit 2; }

# ── 假 ssh：按 FAKE_MODE 行为 ───────────────────────────────────────────────
mkdir -p "$W/bin"
cat > "$W/bin/ssh" <<'SH'
#!/usr/bin/env bash
# 从 -R 参数里取出落地端口，回绝信息里带上它（和真 ssh 的输出一致）
port=""
prev=""
for a in "$@"; do
  [ "$prev" = "-R" ] && { port="${a#*:}"; port="${port%%:*}"; }
  prev="$a"
done
msg() { printf 'Warning: remote port forwarding failed for listen port %s\n' "$port" >&2; }
# FAKE_BUSY_PORT 为空 = 所有端口都被占；指定了就只让该端口被占，其余正常
busy_here() { [ -z "${FAKE_BUSY_PORT:-}" ] || [ "$port" = "$FAKE_BUSY_PORT" ]; }
case "${FAKE_MODE:-ok}" in
  ok)        exec sleep 30 ;;
  busy)      if busy_here; then msg; exit 255; fi; exec sleep 30 ;;
  busy_slow) if busy_here; then sleep "${FAKE_DELAY:-0.8}"; msg; exit 255; fi; exec sleep 30 ;;
  dead)      exit 255 ;;
  *)         exit 255 ;;
esac
SH
chmod +x "$W/bin/ssh"

# ── 假后端：只为了 svc_ready 的 /dev/tcp 能连上 ─────────────────────────────
mkdir -p "$W/www" && printf 'ok\n' > "$W/www/index.html"
( cd "$W/www" && exec python3 -m http.server "$SVC_PORT" --bind 127.0.0.1 ) >/dev/null 2>&1 &
SVC_PID=$!
for _ in $(seq 1 40); do (exec 3<>/dev/tcp/127.0.0.1/"$SVC_PORT") 2>/dev/null && break; sleep 0.1; done

# ── 工具 ────────────────────────────────────────────────────────────────────
start_tunnel() {  # start_tunnel <FAKE_MODE> <候选端口串> [FAKE_DELAY] [FAKE_BUSY_PORT]
  : > "$LOG"
  env -i PATH="$W/bin:/usr/local/bin:/usr/bin:/bin" HOME="$HOME" DSH_TUNNEL_CONF=/dev/null \
      FAKE_MODE="$1" FAKE_DELAY="${3:-0}" FAKE_BUSY_PORT="${4:-}" \
      SSH_HOST=127.0.0.1 SSH_PORT=22 SSH_USER=test SSH_KEY=/dev/null \
      LOCAL_ADDR=127.0.0.1 LOCAL_PORT="$SVC_PORT" HOST_ADDR=127.0.0.1 \
      HOST_PORT_CANDIDATES="$2" \
      CONNECT_SETTLE_MS=200 RETRY_SEC=1 DSH_POLL_SEC=1 HEALTH_CHECK_SEC=1 \
      UPGRADE_CHECK_SEC=999 LOCK_FILE="$W/lock" \
      setsid bash "$TUNNEL" >>"$LOG" 2>&1 &
  TUN_PID=$!
  sleep 0.1
}

stop_tunnel() {
  [ -n "$TUN_PID" ] || return 0
  kill -TERM -"$TUN_PID" 2>/dev/null
  for _ in $(seq 1 30); do kill -0 "$TUN_PID" 2>/dev/null || break; sleep 0.1; done
  kill -KILL -"$TUN_PID" 2>/dev/null
  wait "$TUN_PID" 2>/dev/null
  TUN_PID=""
}

wait_log() {  # wait_log <正则> <秒>
  local pat="$1" n=$(( ${2:-5} * 20 ))
  for _ in $(seq 1 "$n"); do grep -qE "$pat" "$LOG" 2>/dev/null && return 0; sleep 0.05; done
  return 1
}

now_ms() { date +%s%3N; }
show_log() { sed -n '1,15p' "$LOG" | sed 's/^/      │ /'; }

# ── C1：正常建连 ────────────────────────────────────────────────────────────
sec "C1. 连接正常 → 判定已建立，且要快"
t0=$(now_ms)
start_tunnel ok "19001 19002"
if wait_log "隧道已建立" 5; then
  dt=$(( $(now_ms) - t0 ))
  ok "建立了隧道"
  [ "$dt" -lt 1500 ] && ok "从启动到判定建立用了 ${dt}ms（旧实现固定等 4s+）" || bad "判定太慢：${dt}ms"
else
  bad "5s 内没有判定建立"; show_log
fi
stop_tunnel

# ── C2：首选端口被占 → 立刻换下一候选 ──────────────────────────────────────
sec "C2. 首选端口被占 → 快速识别并回退"
t0=$(now_ms)
start_tunnel busy "19001 19002" 0 19001
if wait_log "落地端口 19001 已被占用" 5; then
  dt=$(( $(now_ms) - t0 ))
  ok "识别出首选端口被占：$(grep -E '落地端口 19001 已被占用' "$LOG" | head -1 | sed 's/.*\[dsh-tunnel\] //')"
  [ "$dt" -lt 1200 ] && ok "判定只用了 ${dt}ms（<1.2s；旧实现 4s）" || bad "判定太慢：${dt}ms"
else
  bad "没有识别出端口被占"; show_log
fi
if wait_log "隧道已建立.*19002" 5; then ok "自动回退到 19002 并建立"; else bad "没有回退到第二个候选"; show_log; fi
stop_tunnel

# ── C3：连不上（无回绝信息）→ 也算失败，继续下一个 ─────────────────────────
sec "C3. ssh 静默失败（无回绝信息）→ 换下一个候选"
start_tunnel dead "19001 19002"
if wait_log "落地端口 19001 建立失败" 5; then ok "识别为建立失败（不是被占）"; else bad "没有识别失败"; show_log; fi
if wait_log "尝试反向隧道 127.0.0.1:19002" 5; then ok "继续尝试下一个候选"; else bad "没有继续尝试"; show_log; fi
if wait_log "候选端口全部失败" 5; then ok "两个候选都失败后汇总（不会无限静默）"; else bad "没有汇总"; show_log; fi
stop_tunnel

# ── C4：建立后才被回绝（慢链路抢跑）→ 仍要换下一个，不能卡在首选 ───────────
sec "C4. 建立后才暴露被占 → 仍按候选失败处理"
start_tunnel busy_slow "19001 19002" 0.8 19001
if wait_log "隧道已建立.*19001" 5; then ok "先（错误地）判定为建立"; else bad "没有先判定建立，场景未覆盖"; show_log; fi
if wait_log "落地端口 19001 实际已被占用" 5; then ok "随后识别出真实被占，撤销该候选"; else bad "没有纠正误判"; show_log; fi
if wait_log "隧道已建立.*19002" 5; then ok "最终落在第二个候选（没有卡死在首选）"; else bad "卡在首选端口了"; show_log; fi
stop_tunnel

# ── C5：全部候选都失败 → 汇总日志，而不是静默 ──────────────────────────────
sec "C5. 所有候选都失败 → 明确汇总"
start_tunnel busy "19001 19002"
if wait_log "候选端口全部失败" 5; then ok "打印了汇总，不会静默重试"; else bad "没有汇总日志"; show_log; fi
stop_tunnel

# ── 汇总 ────────────────────────────────────────────────────────────────────
sec "汇总"
printf '  通过 %d，失败 %d\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
