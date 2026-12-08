# 重构计划（bash 内结构收敛）

原则：**每一步都能独立发布、独立回滚**；每一步先补测试再动代码；不引入新依赖。

## 步骤与状态

| # | 内容 | 收益 | 风险 | 状态 |
|---|---|---|---|---|
| 1 | 建连事件驱动：读 ssh stderr 判定端口被占，替代 `READY_GRACE` 固定等待 | 带回退的开机 −8s；每次尝试 4s → 0.4s | 低：判定逻辑集中在一个函数，有假 ssh 测试 | **已完成** |
| 2 | 配置单源：安装时把 `vmrt.conf` + `local.conf` 整份渲染成 `/etc/default/dsh-tunnel`，删掉 `deploy.sh` 的托管块 | 消灭"仓库与机器各改各的" | 中：现网手改过的配置会被覆盖 | 待做 |
| 3 | 探测复用：ControlMaster 复用连接（探测 450ms → 20ms），并让 `url.sh`/`verify.sh` 共用 | 命令响应快 20 倍 | 低：socket 路径与清理 | 待做 |
| 4 | 状态缓存：daemon 写 `/run/vmrt/state`（当前端口/token/时间），CLI 直接读 | `vmrt url` 743ms → <10ms | 低 | 待做 |
| 5 | 入口合并：`vmrt <verb>` + `lib/` 拆分 + 旧命令 shim | 可读性/可维护性 | 中：改动面广，需在 1–4 之后 | 待做 |
| 6 | 测试事件化：`tests/lib.sh` 的 `wait_until`，e2e 从 2–4 分钟降到 <60s | CI 与本地反馈速度 | 低 | 待做（本次新增 `tests/connect.sh` 是第一步） |

## 第 1 步的验收（本次）

- [x] 端口被占时在 **<1s** 内判定（旧实现固定 4s）
- [x] 判定依据是 sshd 的回绝信息，不是计时
- [x] 建立后立刻被回绝的情况仍能继续尝试下一个候选（不回到外层重连）
- [x] 日志带"哪个端口、原因、耗时 ms"
- [x] `tests/connect.sh` 覆盖四条路径：成功 / 被占 / 静默失败 / 建立后才被回绝
- [x] `bash -n` + `shellcheck` 干净
- [ ] `tests/e2e.sh` 的 S2/S3 在 CI 上通过（本机 sshd 不允许免密，需在 CI 验证）

## 回滚

- 每步一个独立 commit，`git revert <sha>` 即可；
- 已部署机器：`git checkout <上一个 tag> && sudo bash deploy.sh --restart`；
- 新旧行为差异只在**判定速度**，配置键保持向后兼容（`READY_GRACE` 仍可设，作为上限参考）。

## 不做的事

- 不换语言（理由见 [startup-budget.md](startup-budget.md)）；
- 不引入新依赖（仍是 bash + ssh + curl + flock + ss）；
- 不改宿主机侧（GatewayPorts/ufw 的开关仍只在 `install-host.sh` 里）；
- 不动 unit 名，避免已部署机器需要手工迁移。
