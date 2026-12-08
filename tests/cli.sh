#!/usr/bin/env bash
# ============================================================================
#  tests/cli.sh —— vmrt 入口测试（不需要 sshd / 不需要 root / 不碰系统）
#
#  用假 ssh / systemctl / curl + 一份状态缓存，验证：
#    L1  help 列出子命令，未知子命令退出码 2
#    L2  config 打印生效配置
#    L3  status 能读状态、区分端口归属、显示本地服务
#    L4  doctor 全部通过
#    L5  url / verify 经由 vmrt 分派（用 shim 脚本的行为验证 exec 目标）
#
#  用法： bash tests/cli.sh [vmrt 路径]
# ============================================================================
set -uo pipefail

VMRT="${1:-${VMRT:-./bin/vmrt}}"
W="$(mktemp -d /tmp/vrt-cli.XXXXXX)"
pass=0; fail=0
DPID=""
ok()  { printf '  \033[32m✓\033[0m %s\n' "$*"; pass=$((pass+1)); }
bad() { printf '  \033[31m✗\033[0m %s\n' "$*"; fail=$((fail+1)); }
sec() { printf '\n\033[1m%s\033[0m\n' "$*"; }
cleanup() { [ -n "$DPID" ] && kill "$DPID" 2>/dev/null; rm -rf "$W"; }
trap cleanup EXIT INT TERM

[ -f "$VMRT" ] || { echo "找不到 $VMRT"; exit 2; }

mkdir -p "$W/bin" "$W/state"
cat > "$W/bin/ssh" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *"-O check"*) exit 0 ;;
  *"command -v"*) printf 'ss yes\ncurl yes\n'; exit 0 ;;
  *"bash -s"*)    printf '3999 OURS\n3998 ABSENT\n'; exit 0 ;;
  *) exit 0 ;;
esac
SH
cat > "$W/bin/systemctl" <<'SH'
#!/usr/bin/env bash
case "$1" in
  is-active)  echo active ;;
  is-enabled) echo enabled ;;
  *) exit 0 ;;
esac
SH
cat > "$W/bin/curl" <<'SH'
#!/usr/bin/env bash
printf '200'
SH
chmod +x "$W/bin/"*

sleep 30 & DPID=$!
{
  echo "STATE_TIME=$(date +%s)"
  echo "STATE_PID=$DPID"
  echo "STATE_SOCK="
  echo "STATE_PORT=3999"
} > "$W/state/state"

run_vmrt() {
  env -i PATH="$W/bin:/usr/local/bin:/usr/bin:/bin" HOME="$HOME" \
      DSH_TUNNEL_CONF=/dev/null SSH_HOST=127.0.0.1 SSH_PORT=22 SSH_USER=t \
      SSH_KEY=/dev/null LOCAL_PORT=18095 HOST_PORT_CANDIDATES="3999 3998" \
      STATE_DIR="$W/state" STATE_FILE="$W/state/state" \
      bash "$VMRT" "$@" 2>&1
}

sec "L1. help 与未知子命令"
out=$(run_vmrt --help); rc=$?
{ printf '%s' "$out" | grep -q 'vmrt status' && [ "$rc" -eq 0 ]; } \
  && ok "help 列出了 status" || bad "help 输出不对（rc=$rc）"
out=$(run_vmrt no-such-verb); rc=$?
{ printf '%s' "$out" | grep -q '未知子命令' && [ "$rc" -eq 2 ]; } \
  && ok "未知子命令退出码 2 并给提示" || bad "未知子命令处理不对（rc=$rc）"

sec "L2. config 打印生效配置"
out=$(run_vmrt config)
printf '%s' "$out" | grep -q '^SSH_HOST *=127.0.0.1$' \
  && ok "config 反映了环境变量覆盖" || bad "config 没反映覆盖：$(printf '%s' "$out" | head -3)"

sec "L3. status 读状态 + 端口归属 + 本地服务"
out=$(run_vmrt status)
printf '%s' "$out" | grep -q 'pid '"$DPID" && ok "读到了状态里的 pid" || bad "状态没读出来"
printf '%s' "$out" | grep -q '3999 *我们的隧道' && ok "3999 判定为我们的隧道" || bad "端口归属判定不对"
printf '%s' "$out" | grep -q '3998 *空闲' && ok "3998 判定为空闲" || bad "空闲端口判定不对"
printf '%s' "$out" | grep -q 'HTTP 200' && ok "本地服务状态已展示" || bad "本地服务状态缺失"

sec "L4. doctor 全绿"
out=$(run_vmrt doctor); rc=$?
{ [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q '结果：通过'; } \
  && ok "doctor 通过（rc=0）" || bad "doctor 未通过（rc=$rc）"
printf '%s' "$out" | grep -q '宿主机有 ss' && ok "doctor 报告了宿主机依赖" || bad "doctor 没报告宿主机依赖"

sec "L5. url / verify 分派"
mkdir -p "$W/lib"
cat > "$W/lib/url.sh" <<'SH'
#!/usr/bin/env bash
echo "URL-CALLED $*"
SH
cat > "$W/lib/verify.sh" <<'SH'
#!/usr/bin/env bash
echo "VERIFY-CALLED $*"
SH
# 用一份"安装布局"的 vmrt 指向假实现，验证 dispatch 真的 exec 到对应脚本
mkdir -p "$W/prefix/bin" "$W/prefix/lib/vmrt/lib"
cp "$VMRT" "$W/prefix/bin/vmrt"
cp "$W/lib/url.sh" "$W/lib/verify.sh" "$W/prefix/lib/vmrt/"
{ echo '#!/usr/bin/env bash'; } > "$W/prefix/lib/vmrt/lib/common.sh"
{ echo '#!/usr/bin/env bash'; } > "$W/prefix/lib/vmrt/lib/config.sh"
{ echo '#!/usr/bin/env bash'; echo 'true'; } > "$W/prefix/lib/vmrt/tunnel.sh"
run_prefixed() { env -i PATH="$W/bin:/usr/bin:/bin" HOME="$HOME" bash "$W/prefix/bin/vmrt" "$@" 2>&1; }
out=$(run_prefixed url --all); printf '%s' "$out" | grep -q 'URL-CALLED --all' \
  && ok "url 分派到 url.sh 并透传参数" || bad "url 分派不对：$out"
out=$(run_prefixed verify); printf '%s' "$out" | grep -q 'VERIFY-CALLED' \
  && ok "verify 分派到 verify.sh" || bad "verify 分派不对：$out"

sec "汇总"
printf '  通过 %d，失败 %d\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
