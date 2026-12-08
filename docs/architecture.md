# 架构与不变量

## 现在由哪几块组成

```
宿主机 host (172.16.3.1, sshd :2604)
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
WAIT_SVC ──(本地端口可连)──▶ TRY(候选端口 i)
   ▲                              │
   │                    建立成功 ──┼──▶ ESTABLISHED ──(本地服务失联/ssh 退出/升级信号)──▶ RECONNECT
   │                              │                                    │
   └──(服务失联)◀─────────────────┘                                    │
                              候选失败 ──▶ TRY(i+1) ──(全部失败)──▶ RECONNECT
```

- `ESTABLISHED` 期间：每 `HEALTH_CHECK_SEC` 探一次本地服务（不是探宿主机端口）。
- `ESTABLISHED` 且落在非首选端口：`start_watchdog` 每 `UPGRADE_CHECK_SEC` 查首选是否 `FREE`。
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

## 已知的结构问题（重构要解决的）

| 问题 | 现状 | 目标 |
|---|---|---|
| 入口分散 | 9 个脚本，各自解析参数、各自检查依赖 | `vmrt <verb>` 单一入口 + `lib/` 共用 |
| 配置三层 | 脚本默认值 → `/etc/default` → `local.env` → `deploy.sh` 维护托管块 | 安装时渲染一次，运行时只读一个文件 |
| 判定靠等 | `READY_GRACE=4` 猜"连上没秒退" | 读 ssh stderr 的确定性信号 |
| 探测靠新连接 | 每次探测 fork 一个 ssh（450 ms） | ControlMaster 复用（20 ms） |
| 状态不可查 | CLI 要实时 SSH 才知道端口落哪 | daemon 写 `/run/vmrt/state`，CLI 直接读 |
| 迁移脚本常驻 | `switch-now.sh` 263 行一次性逻辑留在仓库 | 收进 `vmrt switch`，复用 `doctor` 预检 |

## 目标结构（重构完成后）

```
bin/vmrt              唯一入口，只做 dispatch
lib/common.sh         log/die/usage/wait_until
lib/config.sh         读配置 + 校验（唯一来源）
lib/tunnel.sh         状态机（现在的 main 循环）
lib/remote.sh         所有 ssh 调用（含 ControlMaster、端口探测）
lib/install.sh        install/switch/uninstall/unit 渲染
config/vmrt.conf      通用配置模板
tests/{lib,connect,e2e,install}.sh
compat/               旧命令名 shim（各 5 行）
```

对外只有：`vmrt install|switch|status|url|verify|doctor|uninstall|run`。

## 为什么暂时不换语言

见 [startup-budget.md](startup-budget.md)：启动收益 ~15 ms；真正的收益在测试速度、
分发、状态机可读性。这些可以先用 bash 拿到大部分（事件驱动 + 复用 + 状态缓存），
拿到之后再评估是否值得引入 Go 工具链。
