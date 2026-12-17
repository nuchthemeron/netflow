# vkit · NetFlow

专为高延迟网络链路设计的确定性 Linux TCP 吞吐优化与流控工具。

基于 `tcpfit` (v0.5.9) 核心数学推导模型构建，彻底剥离第三方测速依赖，以固定 **220ms** 高延迟为 BDP 基准，通过单一带宽数值实现内核缓冲区计算与网卡队列调度的精准联动。

## 快速开始

在终端以 `root` 权限执行以下命令，唤出交互式面板并自动完成本地全局命令注册：

```
bash <(curl -fsSL https://raw.githubusercontent.com/nuchthemeron/vkit/main/netflow.sh)
```

> **提示**：若刚在仓库提交完代码更新，可在链接末尾追加 `?t=$(date +%s)` 绕过 GitHub CDN 缓存立即拉取最新版：
>
>
>
> ```
> bash <(curl -fsSL "https://raw.githubusercontent.com/nuchthemeron/vkit/main/netflow.sh?t=$(date +%s)")
> ```

## 日常快捷指令

首次运行后，脚本会自动安装至 `/usr/local/bin/netflow`。日常维护可直接通过终端快速调用：

| 指令 | 说明 |
| --- | --- |
| `netflow` | 唤出交互式管理主面板 |
| `netflow <Mbps>` | **二次调参**：直接按指定带宽计算内存并下发流控（如 `netflow 300` 或 `netflow 1000`） |
| `netflow status` | 查看当前内核核心参数、出厂基线同行对比及系统健康度 (Health) |
| `netflow check` | 逐项检查调优是否生效（内核参数、队列与限速、IPv4/IPv6 首包窗口、开机恢复），全部正常返回 0，适合更新或重启后跑一次 |
| `netflow rollback` | 一键还原至出厂默认状态，并在还原成功后自动重置基线快照 |
| `netflow uninstall` | 彻底卸载（先执行出厂还原，再清理全部配置文件与快捷命令） |
| `netflow help` | 查看命令行帮助指南 |

## 核心机制与分流策略

当你输入一个正整数目标带宽（单位 Mbps）时，系统将自动执行以下三层调优：

### 1. 动态内存推导与防 OOM 封顶

- **BDP 基准**：固定按 `220ms` 高延迟计算带宽时延积 (BDP=BW×220ms)。
- **单流最大缓冲 (`rmem_max` / `wmem_max`)**：取 2×BDP+2MB 余量，保底下限 `4MB`；同时受物理内存安全预算严格封顶（不超过 min(RAM/32,256MB)），确保多并发大流下绝不触发系统 OOM。
- **全局 TCP 内存池 (`tcp_mem`)**：严格按物理内存总页数的 `1/16`（低水位）、`1/8`（压力水位）、`1/4`（硬上限）推导。

### 2. 智能流控分水岭 (`1000 Mbps`)

- **精准限速模式 (`< 1000 Mbps`)**：自动挂载 `HTB` 令牌桶（突发桶容量按 4ms 线速动态推导，下限 32KB）配合底层 `fq` 叶子队列平滑发包 (Pacing)，精准压制晚高峰运营商 Policer 尾丢包。
- **满速释放模式 (`>= 1000 Mbps`)**：自动卸除 `HTB` 全局单核锁，切换为纯 `fq` 队列（自动识别并保护多核网卡的 `mq` 多队列硬件结构），零吞吐损耗释放 G 口物理上限。

### 3. 首包加速窗口 (`initcwnd`) 与自适应兼容

- **带宽分级**：`<= 100 Mbps` 保持系统默认窗口 (`10`)，防止首轮突发打穿小带宽令牌桶；`> 100 Mbps` 自动开启 `initcwnd / initrwnd = 32` 加速长距离连接爬坡，并自动探测 `systemd-networkd`、`networkd-dispatcher` 或 `systemd` 服务实现开机持久化。
- **IPv4 / IPv6 同一个值**：有哪条默认路由就设哪条，纯 IPv6 机器也覆盖。由商家路由通告 (RA) 自动下发的 IPv6 默认路由不修改，避免影响内核对它的刷新和 IPv6 连通性。
- **内核安全排雷**：使用原版 BBR + fq，不换内核；写入 `/etc/sysctl.d/99-netflow.conf` 时逐项试探内核支持度，对老旧或受限容器内核不支持的参数自动注释跳过，确保 `systemd-sysctl` 开机零报错。内核 6.6 及以上不再写入已失效的 `tcp_adv_win_scale`。

## 文件路径清单

| 路径 | 用途说明 |
| --- | --- |
| `/usr/local/bin/netflow` | 全局快捷命令本体 |
| `/var/lib/netflow/origin.snapshot` | 首次调优前锁定的纯净出厂基线快照 |
| `/etc/sysctl.d/99-netflow.conf` | 内核网络与缓冲区调优持久化配置 |
| `/usr/local/sbin/netflow-qdisc.sh` | TC 网卡队列整形执行脚本（仅 `< 1000 Mbps` 模式生成） |
| `/etc/systemd/system/netflow-qdisc.service` | 端口限速开机自启服务 |
| `/usr/local/sbin/netflow-initcwnd.sh` | 首包窗口恢复脚本（`> 100 Mbps` 时生成） |
| `/etc/systemd/system/netflow-initcwnd.service` | 首包窗口开机恢复服务（未由 networkd 接管时使用） |

---

# vkit · 新机初始化与日常维护

```
bash <(curl -fsSL https://raw.githubusercontent.com/nuchthemeron/vkit/main/vkit.sh)
```

第一次运行会装到 `/usr/local/bin/vkit`，之后直接敲 `vkit`。

| 指令 | 说明 |
| --- | --- |
| `vkit` | 菜单 |
| `vkit new 300` | 新机一条龙：基础工具 → ZRAM → TCP 调优(netflow 300，原版 BBR + fq，不换内核) |
| `vkit base` | apt 更新 + 常用工具 |
| `vkit zram` | ZRAM（内存一半，最多 4G，lz4，swappiness=1；会核对是否真的挂上） |
| `vkit tcp [Mbps]` | 调用 netflow |
| `vkit docker` | 装 Docker + 容器日志自动轮转（10M × 3） |
| `vkit update` | 系统更新（含 grub 盘编号自检）；`--reboot` 需要时重启，`--dry-run` 只看不动 |
| `vkit update --lowdisk` | 小盘机：停容器 → 删镜像腾空间 → 升级 → 按原版本拉回镜像；后台运行，日志 `/var/log/vkit-update.log` |
| `vkit docker-update` | 更新所有 compose 项目，先记录旧版本（digest）；`--dry-run` 只列出有新版本的 |
| `vkit docker-rollback` | 按上一次记录退回旧版本 |
| `vkit clean` | 清 apt 缓存、旧包、日志（>100M）、悬空镜像 |
| `vkit status` | 当前状态 |

本仓库公开，不放任何密钥：Komari 等需要密钥的步骤手动做；机器专属参数在运行时传入。
