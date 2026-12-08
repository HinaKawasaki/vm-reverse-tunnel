# 重构计划（bash 内结构收敛）

原则：**每一步都能独立发布、独立回滚**；每一步先补测试再动代码；不引入新依赖。

## 步骤与状态

| # | 内容 | 收益 | 风险 | 状态 |
|---|---|---|---|---|
| 1 | 建连改为同步：常驻主连接 + `ssh -O forward/cancel`，替代 `READY_GRACE` 固定等待 | 带回退的开机 −8s；每次尝试 4s → 20ms；升级不断线 | 低：判定是同步返回值，有假 ssh 测试 | **已完成** |
| 2 | 配置单源：安装时把 `vmrt.conf` + `local.conf` 整份渲染成 `/etc/default/dsh-tunnel`，删掉 `deploy.sh` 的托管块 | 消灭"仓库与机器各改各的" | 中：现网手改过的配置会被覆盖 | 待做 |
| 3 | 探测复用：隧道侧随主连接完成；`verify.sh` 复用 mux 套接字（798ms → 401ms），`url.sh` 直接读状态（674ms → 46ms） | url/verify 快 2–15 倍 | 低：socket 路径与清理 | **已完成** |
| 4 | 状态缓存：daemon 写 `…/vm-reverse-tunnel/state`（端口/mux 套接字/pid），CLI 直接读 | `vmrt url` 674ms → 46ms | 低 | **已完成** |
| 5 | 入口合并：`vmrt <verb>` + `lib/` 拆分 + `status`/`doctor` + 旧命令 shim | 可读性/可维护性 | 中：改动面广 | **已完成** |
| 6 | 测试事件化：`tests/lib.sh` 的 `wait_until`，e2e 固定 sleep 32s → ~11s | CI 与本地反馈速度 | 低 | **已完成**（e2e 需 CI 实测） |

## 第 1 步的验收（本次）

- [x] 端口被占时在 **<1s** 内判定（旧实现固定 4s；实测 19ms，回退全程 466ms）
- [x] 判定来自 `ssh -O forward` 的同步返回值，不是计时
- [x] 主连接失败与端口被占分开报，不会互相混淆
- [x] 升级回首选是"先加后撤"，不断流（实测 8ms）
- [x] 日志带"哪个端口、原因、耗时 ms"
- [x] `tests/connect.sh` 覆盖 7 个场景（成功/被占/主连接失败/全失败/升级/断线重连/收尸）
- [x] `bash -n` + `shellcheck` 干净
- [x] 真实宿主机 + 真实 sshd 在备用端口验证（建立 385ms、回退 466ms、升级 8ms）
- [ ] `tests/e2e.sh` 在 CI 上通过（本机 sshd 不允许免密，无法本地跑）

## 回滚

- 每步一个独立 commit，`git revert <sha>` 即可；
- 已部署机器：`git checkout <上一个 tag> && sudo bash deploy.sh --restart`；
- 新旧行为差异只在**判定速度**，配置键保持向后兼容（`READY_GRACE` 仍可设，作为上限参考）。

## 不做的事

- 不换语言（理由见 [startup-budget.md](startup-budget.md)）；
- 不引入新依赖（仍是 bash + ssh + curl + flock + ss）；
- 不改宿主机侧（GatewayPorts/ufw 的开关仍只在 `install-host.sh` 里）；
- 不动 unit 名，避免已部署机器需要手工迁移。
