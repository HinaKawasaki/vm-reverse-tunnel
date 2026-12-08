#!/usr/bin/env bash
# ============================================================================
#  tests/deploy.sh —— 验证「仓库是唯一源，配置是生成物」
#
#  不需要 root：deploy.sh --dry-run --destdir 会把结果渲染到临时目录，这里断言：
#    1) 首次部署：unit / 脚本 / 配置都生成，配置带"生成物"头部
#    2) local.env 的值确实写进去了，非白名单键被忽略
#    3) 幂等：重复部署产出一模一样
#    4) 整份重写：手改内容会被覆盖（旧文件备份为 .bak），这是"单一来源"的代价
#    5) 自撞检测、远程同端口放行
#
#  用法： bash tests/deploy.sh
# ============================================================================
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d /tmp/vrt-deploy.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT

pass=0; fail=0
ok()  { printf '  \033[32m✓\033[0m %s\n' "$*"; pass=$((pass+1)); }
bad() { printf '  \033[31m✗\033[0m %s\n' "$*"; fail=$((fail+1)); }
sec() { printf '\n\033[1m%s\033[0m\n' "$*"; }

STAGE="$TMP/stage"
ENVF="$TMP/local.env"
CONF="$STAGE/etc/default/dsh-tunnel"
OUT="$TMP/out.log"

cat > "$ENVF" <<'EOF'
SSH_HOST=198.51.100.7
SSH_PORT=2604
SSH_USER=dsh-ssh
LOCAL_PORT=3080
SERVICE_LABEL="dsh web"
HOST_PORT_CANDIDATES="3080 3000"
HOST_ADDR=127.0.0.1
SVC_BIN=/bin/true
NOT_ALLOWED_KEY=should-be-ignored
EOF

deploy() { bash "$REPO/deploy.sh" --dry-run --destdir "$STAGE" --env "$ENVF" >"$OUT" 2>&1; }

sec "1. 首次部署：文件齐全、配置带生成物头部"
if deploy; then ok "deploy.sh --dry-run 成功"; else bad "deploy.sh 失败"; sed 's/^/      │ /' "$OUT"; fi
for f in etc/systemd/system/dsh-web.service etc/systemd/system/dsh-tunnel.service \
         etc/default/dsh-tunnel usr/local/bin/dsh-tunnel.sh usr/local/bin/vmrt-url \
         usr/local/bin/vmrt-verify usr/local/bin/vmrt-uninstall; do
  [ -e "$STAGE/$f" ] && ok "生成 $f" || bad "缺少 $f"
done
grep -q '本文件由 install-vm.sh / deploy.sh 生成' "$CONF" \
  && ok "配置头部声明了「生成物，勿手改」" || bad "缺少生成物头部"
grep -q '@SVC_USER@' "$CONF" && bad "配置里残留占位符" || ok "配置里没有残留占位符"

sec "2. local.env 的值写进了配置，非白名单键被忽略"
for kv in "SSH_HOST=198.51.100.7" "SSH_PORT=2604" "SSH_USER=dsh-ssh" \
          "HOST_PORT_CANDIDATES=\"3080 3000\"" "SERVICE_LABEL=\"dsh web\""; do
  [ "$(grep -cF "$kv" "$CONF")" -ge 1 ] && ok "配置含 $kv" || bad "配置缺 $kv"
done
[ "$(grep -cF 'SSH_HOST=198.51.100.7' "$CONF")" = "1" ] && ok "覆盖项没有重复" || bad "覆盖项重复了"
grep -q 'NOT_ALLOWED_KEY' "$CONF" && bad "非白名单键被写进了配置" || ok "非白名单键被忽略"
grep -q '^HOST_ADDR=127.0.0.1$' "$CONF" && ok "模板默认值仍在（局部覆盖而非整份替换）" || bad "模板默认值丢了"

sec "3. 幂等：跑两次产出完全一致"
before=$(md5sum "$CONF" | cut -d' ' -f1)
deploy
after=$(md5sum "$CONF" | cut -d' ' -f1)
[ "$before" = "$after" ] && ok "两次部署 md5 相同" || bad "两次部署结果不同"

sec "4. 整份重写：手改内容被覆盖，旧文件有 .bak 备份"
printf 'MY_CUSTOM_LINE=1\n' >> "$CONF"
deploy
grep -q '^MY_CUSTOM_LINE=1$' "$CONF" && bad "手改内容没有被清掉（会重新长出漂移）" || ok "手改内容已被整份重写覆盖"
[ -f "$CONF.bak" ] && ok "旧配置备份为 dsh-tunnel.bak" || bad "没有生成 .bak 备份"
grep -q '本文件由 install-vm.sh / deploy.sh 生成' "$CONF" && ok "重写后头部仍在" || bad "重写后头部丢了"

sec "5. 同一台机器上端口自撞要被拦住"
cat > "$ENVF" <<'EOF'
SSH_HOST=127.0.0.1
LOCAL_PORT=18080
HOST_PORT_CANDIDATES="13080 18080"
SVC_BIN=/bin/true
EOF
if deploy; then bad "自撞配置居然通过了"; else
  if grep -q 'SSH_HOST 是本机时' "$OUT"; then
    ok "正确拒绝（提示落点与 LOCAL_PORT 相同）"
  else
    bad "退出非零，但原因不对"; sed 's/^/      │ /' "$OUT"
  fi
fi

sec "6. 远程宿主机允许端口相同（默认形态）"
cat > "$ENVF" <<'EOF'
SSH_HOST=198.51.100.7
LOCAL_PORT=3080
HOST_PORT_CANDIDATES="3080 3000"
SVC_BIN=/bin/true
EOF
if deploy; then ok "虚拟机 3080 -> 宿主机 3080 正常放行"; else bad "误拦截了默认形态"; fi

sec "汇总"
printf '  通过 %d，失败 %d\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
