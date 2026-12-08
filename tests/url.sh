#!/usr/bin/env bash
# ============================================================================
#  tests/url.sh —— url.sh 的快路径/慢路径测试（**不需要 sshd，不需要 dsh**）
#
#  验证：
#    U1 有状态缓存 + 有效 token 缓存 → 不建 SSH、不扫 journal，直接给出端口与 URL
#    U2 token 缓存失效（401）→ 回落到 journal 扫描，并刷新缓存
#    U3 没有状态文件 → 回落到 SSH 探测端口（这里用假 ssh 返回 3000）
#
#  用法： bash tests/url.sh [url.sh 路径]
# ============================================================================
set -uo pipefail

URL="${1:-${URL_SH:-./url.sh}}"
W="$(mktemp -d /tmp/vrt-url.XXXXXX)"
SVC_PORT=18093
pass=0; fail=0
DPID=""

ok()  { printf '  \033[32m✓\033[0m %s\n' "$*"; pass=$((pass+1)); }
bad() { printf '  \033[31m✗\033[0m %s\n' "$*"; fail=$((fail+1)); }
sec() { printf '\n\033[1m%s\033[0m\n' "$*"; }
cleanup() { [ -n "$DPID" ] && kill "$DPID" 2>/dev/null; rm -rf "$W"; }
trap cleanup EXIT INT TERM

[ -f "$URL" ] || { echo "找不到 $URL"; exit 2; }

mkdir -p "$W/bin" "$W/state"
# 假 curl：按 URL 里的 token 返回 200/401（模拟"有效/失效 token"）
cat > "$W/bin/curl" <<'SH'
#!/usr/bin/env bash
url=""
for a in "$@"; do url="$a"; done
# 只有 tok123 / newtok 算有效，其余一律 401（与真实"旧 token 失效"一致）
case "$url" in
  *token=tok123*|*token=newtok*) printf '200' ;;
  *) printf '401' ;;
esac
SH
# 假 ssh：被调用就记一笔（U1/U2 不该被调用；U3 需要它返回端口）
cat > "$W/bin/ssh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${SSH_MARKER:-/dev/null}"
case " $* " in *" -O check "*) exit 255 ;; esac
echo 3000
SH
# 假 journalctl：只在慢路径被调用
cat > "$W/bin/journalctl" <<'SH'
#!/usr/bin/env bash
printf 'called\n' >> "${JOURNAL_MARKER:-/dev/null}"
echo 'dsh web: http://127.0.0.1:3080/?token=newtok'
SH
chmod +x "$W/bin/"*

sleep 30 & DPID=$!

run_url() {
  env -i PATH="$W/bin:/usr/local/bin:/usr/bin:/bin" HOME="$HOME" \
      SSH_HOST=127.0.0.1 SSH_PORT=22 SSH_USER=t DSH_TUNNEL_CONF=/dev/null \
      LOCAL_PORT="$SVC_PORT" STATE_DIR="$W/state" \
      SSH_MARKER="$W/ssh.called" JOURNAL_MARKER="$W/journal.called" \
      bash "$URL" 2>&1
}

# ── U1：状态 + token 缓存都在 → 快路径 ─────────────────────────────────────
sec "U1. 有状态缓存和有效 token → 不建 SSH、不扫 journal"
: > "$W/ssh.called"; : > "$W/journal.called"
{
  echo "STATE_TIME=$(date +%s)"
  echo "STATE_PID=$DPID"
  echo "STATE_SOCK="
  echo "STATE_PORT=3999"
  echo "STATE_LOCAL_PORT=$SVC_PORT"
} > "$W/state/state"
printf 'tok123\n' > "$W/state/token"
t0=$(date +%s%3N)
out=$(run_url)
dt=$(( $(date +%s%3N) - t0 ))
if printf '%s' "$out" | grep -q '127.0.0.1:3999.*token=tok123'; then ok "直接用状态里的端口 3999 和缓存 token"; else bad "输出不对：$(printf '%s' "$out" | head -3)"; fi
[ -s "$W/ssh.called" ] && bad "不该建 SSH 连接（$(head -1 "$W/ssh.called")）" || ok "没有建 SSH 连接"
[ -s "$W/journal.called" ] && bad "不该扫 journal" || ok "没有扫 journal"
[ "$dt" -lt 500 ] && ok "耗时 ${dt}ms（<500ms）" || bad "耗时 ${dt}ms，偏慢"

# ── U2：token 缓存失效 → 回落 journal 并刷新缓存 ───────────────────────────
sec "U2. token 缓存失效 → 回落 journal 扫描并刷新缓存"
: > "$W/journal.called"
printf 'old\n' > "$W/state/token"
out=$(run_url)
if printf '%s' "$out" | grep -q 'token=newtok'; then ok "回落到 journal 拿到新 token"; else bad "没有回落：$(printf '%s' "$out" | head -3)"; fi
[ -s "$W/journal.called" ] && ok "确实走了 journal 扫描" || bad "没有走慢路径"
[ "$(cat "$W/state/token" 2>/dev/null)" = "newtok" ] && ok "缓存已刷新为 newtok" || bad "缓存没刷新"

# ── U3：没有状态文件 → 回落 SSH 探测端口 ──────────────────────────────────
sec "U3. 没有状态文件 → 回落 SSH 探测端口"
rm -f "$W/state/state"; : > "$W/ssh.called"
printf 'tok123\n' > "$W/state/token"
out=$(run_url)
if printf '%s' "$out" | grep -q '127.0.0.1:3000'; then ok "回落到 SSH 探测并采用其返回的 3000"; else bad "回落失败：$(printf '%s' "$out" | head -3)"; fi
[ -s "$W/ssh.called" ] && ok "确实建了 SSH 连接" || bad "没有建 SSH"

# ── 汇总 ────────────────────────────────────────────────────────────────────
sec "汇总"
printf '  通过 %d，失败 %d\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
