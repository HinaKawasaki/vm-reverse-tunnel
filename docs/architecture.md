# 架构与不变量

## 现在由哪几块组成

```
宿主机 host（sshd :2604）
  127.0.0.1:3080 / :3000   ← 隧道落地端口（候选顺序见 port-strategy.md）
        ▲ ssh -N -R（guest 主动拨出，宿主机不需要知道 guest 的 IP）
        │
guest（本机）
  ┌─ dsh-tunnel.service ─────────────────────┐
  │ tunnel.sh（bash）                         │
  │  等 LOCAL_PORT 就绪 → 建反向隧道 → 健康检查 │
  │  → 断线重连 → 回退端口时定期检查能否升级    │
  └───────────────┬──────────────────────────┘
                  │ 127.0.0.1:3080
  ┌─ dsh-web.service ────────────────────────┐
  │ dsh web --host 127.0.0.1 --port 3080      │
  └──────────────────────────────────────────┘

辅助：url.sh（取带 token 的登录 URL）、verify.sh（端到端体检）、
      switch-now.sh（从手动启动迁移到 systemd）、install-vm.sh / deploy.sh / uninstall.sh
```

## 状态机（tunnel.sh）

```
WAIT_SVC ──(本地端口可连)──▶ START_MASTER ──(ssh -O check 成功)──▶ TRY(候选端口 i)
   ▲                              │                                   │
   │                        主连接失败                        加转发成功 │
   │                              │                                   ▼
   │                              │                            ESTABLISHED
   │                              │                         (健康检查/升级/断开)
   │                              ▼                                   │
   └──────────────────────── RECONNECT ◀──────────────────────────────┘
                                 (RETRY_SEC)
                      TRY 里候选失败 → TRY(i+1) → 全失败 → RECONNECT
```

- `START_MASTER`：建 `ssh -N -M -S <sock>`，以 `-O check` 成功为就绪（不猜时间）。
- `TRY`：`ssh -O forward` 同步返回；非 0 即该端口不可用，换下一个候选。
- `ESTABLISHED` 期间：每 `HEALTH_CHECK_SEC` 探一次本地服务（不探宿主机端口）；
  落在非首选端口时每 `UPGRADE_CHECK_SEC` 查首选是否 `FREE`，是则**先加后撤**地升级。
- `RECONNECT`：`RETRY_SEC` 后回到 `WAIT_SVC`。

## 必须保持的不变量

改任何实现（包括将来换语言）都不能破坏这些：

1. **单实例**：`flock` 锁；两份同时跑会互抢落地端口。
2. **先等本地服务，再建隧道**：否则宿主机上会出现"端口开着但 502"。
3. **只绑回环**（默认 `HOST_ADDR=127.0.0.1`）：对外暴露必须显式开 `GatewayPorts`。
4. **候选顺序即优先级**：首选端口永远先试；回退只是让位，不是放弃。
5. **`UNKNOWN` 不触发任何动作**：探测失败 ≠ 端口空闲。
6. **SIGTERM 要收尸**：退出后不能留下孤儿 ssh 占着宿主机端口。
7. **端口被占的判定必须是确定性的**（读 sshd 的回绝，不靠"等几秒看它死没死"）。
8. **配置只有一份来源**：仓库默认值 + `local.conf`，安装时渲染成 `/etc/default/dsh-tunnel`。
9. **状态缓存只由 daemon 写**：`$XDG_STATE_HOME/vm-reverse-tunnel/state` 记录当前端口与
   mux 套接字；CLI 只读不写（token 缓存除外，由 `url.sh` 自行维护）。

## 单实例边界（现状，v0.5.1）

一个 `dsh-tunnel` 实例 = **一个本地服务 → 一台宿主机 → 一个落地端口**（候选端口只用于回退）。

先纠正一个常见误解：不是"把服务推给设备"。guest 主动拨出，在宿主机上**开一个监听端口**，
访问它就转发回 guest 的 `LOCAL_ADDR:LOCAL_PORT`；宿主机上不跑服务，只做转发。
**多个客户端可以同时访问同一个落地端口**——这不属于"多"，本来就是监听语义。

限制来自四处单数：

- `LOCK_FILE`：默认全局一把锁，第二份实例会被挡下（防止互抢落地端口）；
- `/etc/default/dsh-tunnel`：只有一组 `SSH_HOST` / `LOCAL_PORT` / `HOST_PORT_CANDIDATES`；
- `…/vm-reverse-tunnel/state`：只记一个端口 + 一个 mux 套接字；
- `dsh-tunnel.service`：单一 unit；`vmrt status/url/verify` 也按单隧道写的。

硬跑多份技术上可行（换 `DSH_TUNNEL_CONF` + `LOCK_FILE` + `STATE_DIR` + 不同落地端口），
但 unit、CLI、状态展示都不认它，属于"能跑但没人管"，不建议。

### 扩展路径（真要做时再选）

| 想要的“多” | 现状 | 改动量 | 关键点 |
|---|---|---|---|
| 多客户端访问同一端口 | 支持 | 0 | 端口是监听，天然多客户端 |
| 一台宿主机 → 多个服务 | 不支持 | **小**（半天到一天） | 一条 mux 连接可挂多个 `-O forward`；每个服务独立的候选/回退/升级；配置改成“服务名:本地端口:候选端口”列表，state 按服务一条，`vmrt status` 分组 |
| 一个服务 → 多台宿主机 | 不支持 | 中 | 每台一条主连接；配置按目标分组；unit 改模板 `dsh-tunnel@<host>.service`；状态按宿主聚合 |
| N 服务 × M 主机 | 不支持 | 大（supervisor 范围） | 配置/状态/CLI 都要重新设计；这时更该考虑 Go 单二进制 |

判断标准：只做 2–3 个服务，bash 扩一下够；要做矩阵 + 面板，再换语言。

## 已知的结构问题（重构要解决的）

| 问题 | 现状 | 目标 |
|---|---|---|
| 入口分散 | 9 个脚本，各自解析参数、各自检查依赖 | `vmrt <verb>` 单一入口 + `lib/` 共用 |
| 配置三层 | 脚本默认值 → `/etc/default` → `local.env` → `deploy.sh` 维护托管块 | 安装时渲染一次，运行时只读一个文件 |
| 判定靠等 | ~~`READY_GRACE=4` 猜"连上没秒退"~~ | **已解决**：主连接 + `-O forward` 同步判定 |
| 探测靠新连接 | ~~每次探测 fork 一个 ssh（450 ms）~~ | **已解决**：探测复用主连接（20 ms） |
| 状态不可查 | ~~CLI 要实时 SSH 才知道端口落哪~~ | **已解决**：daemon 写状态缓存，`url.sh` 直接读（674ms → 46ms） |
| 迁移脚本常驻 | `switch-now.sh` 263 行一次性逻辑留在仓库 | 收进 `vmrt switch`，复用 `doctor` 预检 |

## 目标结构（重构完成后）

```
bin/vmrt              唯一入口：dispatch + status/doctor/config
lib/common.sh         日志、时间、状态缓存读取、mux 复用
lib/config.sh         配置唯一来源（/etc/default/dsh-tunnel + 默认值）
tunnel.sh             守护进程本体（vmrt run → lib/daemon 逻辑）
url.sh / verify.sh    工具（vmrt url / verify 调它们）
switch-now.sh         vmrt switch（迁移）
deploy.sh / install-vm.sh / uninstall.sh / setup-key.sh
tests/{lib,connect,url,cli,units,deploy,e2e}.sh
```

对外只有：`vmrt run|status|doctor|config|url|verify|install|switch|uninstall`。
旧命令名（`dsh-tunnel.sh`、`vmrt-url` …）在安装时生成为 3 行 shim。

**为什么 url/verify 还留在独立脚本里**：它们已经是可单独运行、单独测试的工具，
强行并进 vmrt 只增加耦合；vmrt 只负责"入口 + 新能力（status/doctor）"。
将来若要彻底合并，再按同样方式加测试即可。

## 为什么暂时不换语言

见 [startup-budget.md](startup-budget.md)：启动收益 ~15 ms；真正的收益在测试速度、
分发、状态机可读性。这些可以先用 bash 拿到大部分（事件驱动 + 复用 + 状态缓存），
拿到之后再评估是否值得引入 Go 工具链。
