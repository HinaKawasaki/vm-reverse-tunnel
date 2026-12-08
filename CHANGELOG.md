# Changelog

本项目遵循 [语义化版本](https://semver.org/lang/zh-CN/)，
格式参考 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)。

## [Unreleased]

## [0.5.0] - 2026-12-08

主题：**入口收拢 + 配置单源 + 测试提速**。

### Added

- **`bin/vmrt` 唯一入口**：`run / status / doctor / config / url / verify / install / switch / uninstall`。
  - `vmrt status`：一屏看清配置、服务、隧道（含状态缓存里的端口与 mux 套接字）、宿主机端口归属、本地服务；
  - `vmrt doctor`：部署前体检（依赖 / 配置 / 私钥 / 本地服务 / SSH 连通性 / 宿主机 ss+curl），
    探测复用 mux（~100ms）；
  - 安装布局：`/usr/local/bin/vmrt` + `/usr/local/lib/vmrt/`（脚本与 `lib/`），
    `dsh-tunnel.sh` / `vmrt-url` / `vmrt-verify` / `vmrt-status` / `vmrt-doctor` … 都是 3 行 shim；
  - systemd unit 改为 `ExecStart=/usr/local/bin/vmrt run`。
- `lib/common.sh`（日志/时间/状态读取/mux 复用）、`lib/config.sh`（配置唯一来源）。
- `tests/cli.sh`：vmrt 入口测试（help/未知子命令/config/status/doctor/分派，11 项断言）。

### Changed

- **配置改为生成物**：`install-vm.sh` 每次整份重写 `/etc/default/dsh-tunnel`
  （旧文件备份为 `.bak`，头部声明"勿手改"），`deploy.sh` 不再维护 awk 托管块，
  只把 `local.env` 追加到末尾。配置漂移这一类问题从根上去掉。
- **测试事件化**：`tests/lib.sh` 提供 `wait_until` / `wait_gone` / `wait_port_*`，
  e2e 里固定 `sleep` 从 32s 降到 ~11s，轮询粒度 200ms → 50ms；等待失败信息更早给出。

## [0.4.0] - 2026-12-08

主题：**把"猜"换成"同步判定"** —— 隧道改为常驻主连接 + 动态转发。

### Changed

- **`tunnel.sh` 重建连模型**：不再为每个候选起一条新的 `ssh -R` 再 `sleep READY_GRACE`
  猜结果，而是先建 `ssh -N -M -S` 主连接，之后用 `ssh -O forward` 加转发、
  `ssh -O cancel` 撤转发：
  - 端口被占：从"等 4 秒看它死没死"变成**同步返回**（实测 19ms），回退到 3000 的逻辑不变；
  - 升级回首选：从"断开重连（~10s、有断流）"变成**先加后撤**（实测 8ms、不断流）；
  - 探测（`host_port_state`）：复用主连接，450ms → 20ms；
  - 带回退的启动到可用：**~8s → 385ms**。
- `READY_GRACE` 废弃（仍可配置，但不再生效）；新增 `MASTER_WAIT_SEC`、`MUX_TIMEOUT_SEC`。
- 配置路径可用 `DSH_TUNNEL_CONF` 覆盖（测试与预演用）。

### Added

- **状态缓存**：`tunnel.sh` 把"当前落地端口 / mux 套接字 / pid"原子写入
  `$XDG_STATE_HOME/vm-reverse-tunnel/state`，退出时清除。
  - `url.sh` 命中状态直接给端口（不再建 SSH），并把验证过的 token 缓存下来：
    实测 **674 ms → 46 ms**（首次仍要扫一次 journal，111 ms）；
  - `verify.sh` 复用 mux 套接字做宿主机探测：实测 **798 ms → 401 ms**；
  - `tests/url.sh`：不需要 dsh/sshd 的快路径/慢路径测试（9 项断言）。
- `docs/`：`architecture.md`（组件/状态机/不变量）、`port-strategy.md`（回退与升级规则）、
  `startup-budget.md`（耗时拆解与复测方法）、`refactor-plan.md`（分步计划与回滚）。
- `tests/connect.sh`：**不需要 sshd、不需要 root** 的建连判定测试，用假 ssh 模拟
  mux 语义，覆盖 7 个场景 / 17 项断言。

## [0.3.1] - 2026-10-25

在实际部署（`sudo bash deploy.sh`）后的核查中发现的回归，均为小修。

### Fixed

- **每次启动都往 journal 里喷一行 `/run/dsh-tunnel.lock: 权限不够`**：
  `acquire_lock` 原先"先硬试再回退"，重定向失败的报错会漏进日志（看着像出错，
  实际锁已正确退到 `/tmp/dsh-tunnel.<uid>.lock`）。改为先判断 `/run` 是否可写再选路径，
  并用子 shell 预创建、成功后才在当前进程 `exec 9>>`。
- **以 root 安装时 `Documentation=` 退化成 `file:…`**：`install-vm.sh` 用
  `git -C "$SRC_DIR" config` 读 remote，但仓库通常属于普通用户，root 执行会被
  git 以 "dubious ownership" 拒绝，导致静默回退到本地 README。
  现改为 `git -c safe.directory="$SRC_DIR" …`，推不出来时还会打印提示。

### Added

- `tests/e2e.sh` 新增 S9：未指定 `LOCK_FILE` 时日志不得出现权限报错，且锁落到 `/tmp`；
  整套扩到 9 个场景 / 35 项断言。
- `tests/units.sh` 新增：有 git remote 时断言 `Documentation=` 是推导出的 https 地址、
  且去掉了 `.git` 后缀（覆盖上面那个 root 安装的坑）。

## [0.3.0] - 2026-10-25

主题：**从"一个能跑的工具"变成"一套能维护的项目"** —— 配置收敛到单一来源、可守护任意服务、双语。

### Added

- `deploy.sh` + `local.env.example`：仓库只放通用值，本机差异写进 gitignored 的
  `local.env`，由 `deploy.sh` 渲染进 `/etc/default/dsh-tunnel` 的**托管块**
  （重跑整体替换，块外内容保留）。从此不会再出现"仓库和机器各改各的"。
- `SERVICE_LABEL`：日志里怎么称呼被守护的服务（不再硬编码 dsh web）。
- `HEALTH_URL`：用 HTTP 健康检查替代 TCP 连通性判断；端口开着但服务返回 5xx/404 时
  不会建立隧道（宁可不通，也不暴露半死服务）。
- `install-vm.sh` 现在会把辅助脚本装成 `vmrt-url` / `vmrt-verify` / `vmrt-setup-key` /
  `vmrt-uninstall`，删掉克隆目录后命令依然可用。
- `tests/deploy.sh`：21 项断言，覆盖托管块、幂等、块外内容保留、同机端口自撞检测。
- `tests/e2e.sh` 新增 S8：`HEALTH_URL` 不通过时拒绝建隧道（并从日志确认
  `SERVICE_LABEL` 生效）。整套 8 个场景 / 32 项断言。
- `README.en.md`：完整英文版；中文 README 顶部互链。

### Changed

- `url.sh` 的 `web-url.txt` 默认写到
  `$XDG_STATE_HOME/vm-reverse-tunnel/`（`~/.local/state/...`），装到 `/usr/local/bin`
  之后普通用户也能写。
- `uninstall.sh` 一并清理 `vmrt-*` 辅助命令。
- README 新增「守护别的服务（不限于 dsh web）」与 Jupyter 示例。
- CI 的离线校验 job 增加 `tests/deploy.sh`。

### Fixed

- `deploy.sh` 的 EXIT trap 在 `--destdir` 模式下会让脚本以非零码退出（自测时发现：
  清理函数最后一条 `[ -n "" ] && rm` 返回 1，把退出码带偏）。
- `deploy.sh` 曾错误地把"虚拟机端口 == 宿主机落地端口"判为自撞；两台机器上这是
  默认形态，只有 `SSH_HOST` 指向本机时才需要拦。

## [0.2.0] - 2026-10-25

主题：**让"能不能改"变成"敢改"** —— 补测试、补可观测性、修掉会误伤用户的边角。

### Added

- `tests/e2e.sh`：不需要 libvirt / 两台机器，单机即可端到端验证隧道状态机。
  覆盖 7 个场景：就绪等待、首选端口被占回退、空出后自动升级、**后端猝死后自愈**、
  SIGTERM 收尸、**宿主机探测失败不误拆**、**重复启动不抢端口**。
- `tests/units.sh`：无需 root，用 `DESTDIR` 预演安装并校验 unit 渲染 +
  `systemd-analyze verify`。
- `.github/workflows/ci.yml`：`bash -n`、`shellcheck`、unit 渲染、e2e 三个 job。
- `uninstall.sh`：一键卸载；`--purge-host` 可清掉宿主机侧的 GatewayPorts 与 ufw 规则。
- `tunnel.sh`：`HEALTH_CHECK_SEC`（默认 3s）存活期健康检查，后端失联即断开重连。
- `tunnel.sh`：`LOCK_FILE` 单实例锁（`flock`），非 root 时自动退到 `$TMPDIR`。
- `install-vm.sh`：支持 `DESTDIR` 预演安装（不需要 root、不碰系统）。
- README：新增「依赖清单」，明确虚拟机/宿主机各需要哪些命令。

### Fixed

- **unit 里的 `Documentation=` 不再是死链**：v0.1 的 `https://github.com/OWNER/…`
  是 `install-vm.sh` 漏替换的占位符，现在由 `@REPO_URL@` 从 `git remote` 推导，
  推不出来就回退到 `file:<本地 README>`；渲染后还会检查残留占位符并直接报错。
- **宿主机探测失败不再被当成"端口空闲"**：`host_port_busy` 改为
  `host_port_state`（BUSY/FREE/UNKNOWN）。`ss` 缺失、ssh 连不上、输出看不懂一律
  UNKNOWN，绝不触发"升级"，避免每 `UPGRADE_CHECK_SEC` 秒误拆一条健康隧道。
- **磁盘/服务假活**：隧道建立后本地服务崩溃，宿主机端口仍监听（能连上但 502），
  现在会在 `HEALTH_CHECK_SEC` 内主动断开并重连。
- **`switch-now.sh` 不再 `pkill -f "port 309[9]"`**：那是写死 3099 的调试残留，
  改 `PREFLIGHT_PORT` 就失效，还可能误杀无关进程；改为 `setsid` + 按进程组收尸。
- **`switch-now.sh` 清理残留隧道时限定 `-u "$SVC_USER"`** 并锚定脚本名：
  v0.1 的 `pgrep -f tunnel.sh` 在 root 下会连别的用户/别的项目的同名脚本一起杀。
- **`verify.sh` / `url.sh` 缺依赖时明确报错**；宿主机缺 `ss`/`curl` 时如实输出
  `NOSS` / `NOCURL`，而不是误报"无人监听"。
- **卸载不再留尾巴**：v0.1 只删 unit，`sshd_config.d/10-dsh-tunnel.conf` 与 ufw
  规则会残留（局域网仍然可达）。
- `switch-now.sh` 预检里的 `su -c` 命令对含空格的路径做了正确引用。

### Changed

- 日志措辞 `dsh web` → `本地服务`（同一套逻辑可服务任意回环服务）。
- `install-vm.sh` 开始前会校验 `systemd-analyze`，发现必填命令缺失直接提示。

## [0.1.0] - 2026-10-12

- 首个公开版本：虚拟机主动拨出的反向 SSH 隧道，systemd 托管，
  断线自愈 + 开机自启 + 宿主机首选/回退端口自动让位与升级。
