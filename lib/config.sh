#!/usr/bin/env bash
# ============================================================================
#  lib/config.sh —— 配置只有一份来源
#
#  /etc/default/dsh-tunnel 是【生成物】（install-vm.sh 渲染模板 + deploy.sh 追加
#  local.env 的覆盖项），运行时只 source 它，再补齐默认值。
#  测试/预演可用 DSH_TUNNEL_CONF 指向别的文件（或 /dev/null）。
# ============================================================================

CONF="${DSH_TUNNEL_CONF:-/etc/default/dsh-tunnel}"
# shellcheck disable=SC1090
[ -r "$CONF" ] && . "$CONF"

SSH_HOST="${SSH_HOST:-$(default_gateway)}"                  # 宿主机地址（默认取默认网关）
SSH_PORT="${SSH_PORT:-22}"                                  # 宿主机 sshd 端口
SSH_USER="${SSH_USER:-$(id -un)}"                           # 宿主机登录账号
SSH_KEY="${SSH_KEY:-$HOME/.ssh/dsh-remote}"                 # 私钥（免密，方向：虚拟机 → 宿主机）
LOCAL_ADDR="${LOCAL_ADDR:-127.0.0.1}"                       # 虚拟机上本地服务的地址
LOCAL_PORT="${LOCAL_PORT:-3080}"                            # 虚拟机上本地服务的端口
HOST_ADDR="${HOST_ADDR:-127.0.0.1}"                         # 宿主机上隧道的绑定地址（局域网用 0.0.0.0）
HOST_PORT_CANDIDATES="${HOST_PORT_CANDIDATES:-3080 3000}"   # 宿主机落地端口，按优先级排列
RETRY_SEC="${RETRY_SEC:-3}"                                 # 重连间隔
UPGRADE_CHECK_SEC="${UPGRADE_CHECK_SEC:-60}"                # 回退状态下检查首选端口是否空出的间隔
HEALTH_CHECK_SEC="${HEALTH_CHECK_SEC:-3}"                   # 隧道存活期回探本地服务的间隔
SSH_CONNECT_TIMEOUT="${SSH_CONNECT_TIMEOUT:-10}"
MASTER_WAIT_SEC="${MASTER_WAIT_SEC:-8}"                     # 等 SSH 主连接就绪的上限
MUX_TIMEOUT_SEC="${MUX_TIMEOUT_SEC:-10}"                    # 单次 -O 操作的上限（防挂死）
DSH_POLL_SEC="${DSH_POLL_SEC:-2}"                           # 等本地服务就绪的轮询间隔
SERVICE_LABEL="${SERVICE_LABEL:-本地服务}"                    # 日志里怎么称呼被守护的服务
HEALTH_URL="${HEALTH_URL:-}"                                # 可选：用 HTTP 探活替代 TCP 连通性
LOCK_FILE="${LOCK_FILE:-}"                                  # 单实例锁文件；留空=自动挑一个可写路径
STATE_DIR="${STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/vm-reverse-tunnel}"
STATE_FILE="${STATE_FILE:-$STATE_DIR/state}"                # 给 CLI 读的运行时状态
READY_GRACE="${READY_GRACE:-}"                              # 已废弃（v0.4）：建连改为同步判定

preferred_port() { printf '%s\n' "${HOST_PORT_CANDIDATES%% *}"; }
