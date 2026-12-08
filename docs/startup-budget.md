# 启动与响应耗时预算

结论先说：**换实现语言对"启动快"的贡献是毫秒级，真正的大头是固定等待和 SSH 协议本身。**
下面是拆解和复测方法，用来判断每次优化该往哪儿使劲。

## 测量环境

| 项 | 值 |
|---|---|
| guest | KVM 虚拟机，Debian 13，bash 5.x |
| host | 172.16.3.1，sshd 端口 2604，OpenSSH 10.2p1 |
| 网络 | RTT 0.19–0.28 ms（`ping`） |
| 客户端 | OpenSSH 10.0p2 Debian |

## 一、进程与解释器冷启动

30 次取平均，从 bash 里 fork+exec：

| 目标 | 耗时 | 说明 |
|---|---|---|
| `/bin/true` | 1.8 ms | 纯 fork+exec 的地板价 |
| `bash -c ':'` | 3.6 ms | 其中约 1.8 ms 是解释器初始化 |
| `sh -c ':'` | 2.2 ms | dash 更轻 |
| `perl -e0` | 4.8 ms | |
| `python3 -c pass` | 30.3 ms | 比 bash 慢 ~8 倍 |
| `node -e ''` | 59.7 ms | 比 bash 慢 ~16 倍 |
| Go / Rust 静态二进制 | 预计 2–3 ms | fork 1.8 + 运行时 <1 |

**含义**：把 bash 换成 Go，daemon 启动只省 1–2 ms；换成 Python/Node 反而慢
一个数量级。语言不是启动慢的原因。

## 二、一次 SSH 连接的成本

| 操作 | 实测 | 拆解 |
|---|---|---|
| `ssh -N`（只建连接，不开 session） | 118 / 122 / 118 ms | TCP+KEX+认证；其中 KEX+认证完成在 82 ms |
| `ssh host 'true'`（开 session 执行命令） | 454 / 477 / 479 ms | 比上面多 **~336 ms**：服务端建 session channel + PAM/logind |
| 复用已建立的连接执行命令（ControlMaster） | 20–26 ms | 只剩本地 IPC + 进程启动 |

`ssh -vvv` 打点（一次 `ssh host true`）：

```
0.000s  Connecting / Connection established
0.001s  KEXINIT 已交换（mlkem768x25519）
0.008s  KEX_ECDH_REPLY 收到，host key 校验完
0.082s  Authenticated（publickey）
0.392s  channel open confirmation  ← 中间 310ms 是服务端在开 session
0.399s  命令结束
```

**含义**：
- 隧道本身（`-N`）建连只要 ~120 ms，和语言无关；
- 所有"执行一条命令去探测"的操作（`url.sh`、`verify.sh`、`host_port_state`）
  要多付 ~336 ms 的**服务端会话初始化**。Go 里 `exec` 一条命令同样要开 session，
  同样付这笔钱 —— 只有**复用连接**能把它摊掉。

## 三、真实开机时间线

`journalctl -u dsh-tunnel.service -b`，一次带端口冲突的真实启动：

```
08:24:50  服务启动，开始等 dsh-web
08:24:57  dsh web 就绪（HTTP 起来）           ← 7.0s：被守护服务自己的启动时间
08:24:58  尝试 3080
08:25:02  3080 失败                            ← READY_GRACE 4s
08:25:02  尝试 3000
08:25:06  隧道已建立                            ← READY_GRACE 4s
```

| 阶段 | 耗时 | 归因 |
|---|---|---|
| systemd → bash 进程 | ~4 ms | 语言 |
| 读配置 + 加锁 + 首条日志 | ~14 ms | 实现 |
| 等 dsh-web 就绪 | 7.0 s | 被守护服务 |
| `READY_GRACE` × 2 | **8.0 s** | 设计（猜测式等待） |
| SSH 建连 | ~0.12 s | 协议 |
| 合计 | ≈15 s | 与 README 的"开机 15s 可用"吻合 |

## 四、命令响应耗时

| 命令 | 实测 | 组成 |
|---|---|---|
| `url.sh` | 743 ms | 110 ms（bash + journalctl + 最多 10 次 curl 验 token）+ 450 ms（一次 ssh 执行命令） |
| `verify.sh` | 798 ms | 106 ms 本地 + 450 ms ssh + 若干 HTTP 探测 |

## 五、优化手段的收益排序

| 手段 | 收益 | 需要换语言吗 |
|---|---|---|
| 建连改成同步判定（主连接 + `-O forward`） | 每次尝试 4 s → ~20 ms；带回退的开机 −8 s | 否 |
| 状态缓存（daemon 把"当前落地端口/mux 套接字"写状态文件，CLI 直接读） | `vmrt url` 674 ms → **46 ms**（实测） | 否 |
| 连接复用（ControlMaster） | 每次探测 450 ms → 20 ms；`verify.sh` 798 → 401 ms（实测） | 否 |
| 缩短 `RETRY_SEC` / `UPGRADE_CHECK_SEC` | 重连/升级快 2–4 倍 | 否 |
| 换 Go（内嵌 SSH） | 启动 −15 ms；探测若不 exec 可省 336 ms | 是 |

前三项是换语言的 100–300 倍，且都在 bash 里可做。

## 六、v0.4 改造后的实测（主连接 + mux）

| 指标 | 改造前 | 改造后 |
|---|---|---|
| 主连接就绪 | — | 123 ms（`ssh -O check` 就绪即返回，不猜时间） |
| 加一条转发（成功） | 4 s（`READY_GRACE`） | 19 ms |
| 端口被占的判定 | 4 s 后才发现 | 19 ms（同步返回值） |
| 带回退的启动到可用 | ~8 s | **385 ms** |
| 首选空出 → 升级回首选 | 断开重连，~10 s 且有断流 | **8 ms，不断流** |
| 一次探测（`host_port_state`） | 450 ms | 20 ms（复用主连接） |

剩下的大头只有两项，且都动不了：被守护服务自己的启动时间、SSH 握手（~120 ms，协议决定）。

## 复测方法

```bash
# 解释器启动
for i in $(seq 30); do bash -c ':'; done   # 用 time 包住整段，除以 30

# 三种 SSH 成本
time ssh -N -f -o ControlMaster=yes -o ControlPath=/tmp/m1 <host> ; ssh -O exit -o ControlPath=/tmp/m1 <host>
time ssh <host> true
time ssh -o ControlPath=/tmp/m1 <host> true     # 复用

# 开机时间线
journalctl -u dsh-tunnel.service -b --no-pager

# 建连耗时（新实现会打印"用时 N ms"）
journalctl -u dsh-tunnel.service -n 20 --no-pager | grep -E '已被占用|已建立|建立失败'
```
