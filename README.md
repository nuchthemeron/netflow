# NetFlow

新 VPS 初始化与 TCP 调优工具（Debian / Ubuntu）。一个命令，全部功能都在菜单里。

## 快速开始

以 `root` 运行：

```
bash <(curl -fsSL https://raw.githubusercontent.com/nuchthemeron/netflow/main/netflow.sh)
```

第一次运行会装到 `/usr/local/bin/netflow`，之后直接敲 `netflow` 打开菜单。

> 刚提交完更新想立刻拉到最新版，可在链接后加 `?t=$(date +%s)` 绕过 GitHub CDN 缓存。

## 菜单

| 菜单项 | 说明 |
| --- | --- |
| 1. 新机初始化 | 问一次带宽，依次做：系统升级 + 常用工具 → Docker（官方脚本 + 容器日志轮转 10M × 3）→ ZRAM（内存一半，最多 4G，swappiness=1）→ TCP 调优 |
| 2. TCP 调优 | 设定带宽并优化 / 检查是否生效 / 查看参数与出厂对比 / 还原出厂 |
| 3. 系统更新 | 普通更新（升级后清理旧包、apt 缓存、日志只留 100M；含 grub 盘编号自检，需要时问是否重启）/ 小盘模式（后台：停容器 → 删镜像腾空间 → 升级 → 按原版本拉回）/ 只看不动 |
| 4. Docker 项目 | compose 项目检查新版本 / 全部更新（先记下旧版本）/ 回滚到上次更新前 / 小盘模式更新（后台：逐个项目停 → 删旧镜像 → 拉最新，拉不到就按旧版本拉回；已是最新或仓库连不上的项目不停） |

给自动化脚本用的非交互入口写在 `netflow.sh` 开头的注释里，平时不用记。

## TCP 调优原理

当你输入一个正整数目标带宽（单位 Mbps）时，系统将自动执行以下三层调优：

### 1. 动态内存推导与防 OOM 封顶

- **BDP 基准**：固定按 `220ms` 高延迟计算带宽时延积 (BDP=BW×220ms)。
- **单流最大缓冲 (`rmem_max` / `wmem_max`)**：取 2×BDP+2MB 余量，保底下限 `4MB`；同时受物理内存安全预算严格封顶（不超过 min(RAM/32,256MB)），确保多并发大流下绝不触发系统 OOM。
- **全局 TCP 内存池 (`tcp_mem`)**：严格按物理内存总页数的 `1/16`（低水位）、`1/8`（压力水位）、`1/4`（硬上限）推导。

### 2. 智能流控分水岭 (`1000 Mbps`)

- **精准限速模式 (`< 1000 Mbps`)**：自动挂载 `HTB` 令牌桶（突发桶容量按 4ms 线速动态推导，下限 32KB）配合底层 `fq` 叶子队列平滑发包 (Pacing)，精准压制晚高峰运营商 Policer 尾丢包。
- **满速释放模式 (`>= 1000 Mbps`)**：自动卸除 `HTB` 全局单核锁，切换为纯 `fq` 队列（自动识别并保护多核网卡的 `mq` 多队列硬件结构），零吞吐损耗释放 G 口物理上限。

### 3. 首包加速窗口 (`initcwnd`) 与自适应兼容

- **带宽分级**：`<= 100 Mbps` 保持系统默认窗口 (`10`)，防止首轮突发打穿小带宽令牌桶；`> 100 Mbps` 自动开启 `initcwnd / initrwnd = 32` 加速长距离连接爬坡，并自动探测 `systemd-networkd`、`networkd-dispatcher` 或 `systemd` 服务实现开机持久化。开机服务会等默认路由出现（最多 90 秒），避免比 DHCP 早跑完而落空；用 dhcpcd / dhclient 的机器另装一个续租钩子，DHCP 重建默认路由后再设一次。
- **IPv4 / IPv6 同一个值**：有哪条默认路由就设哪条，纯 IPv6 机器也覆盖。由商家路由通告 (RA) 自动下发的 IPv6 默认路由不修改，避免影响内核对它的刷新和 IPv6 连通性。
- **内核安全排雷**：使用原版 BBR + fq，不换内核；写入 `/etc/sysctl.d/99-netflow.conf` 时逐项试探内核支持度，对老旧或受限容器内核不支持的参数自动注释跳过，确保 `systemd-sysctl` 开机零报错。内核 6.6 及以上不再写入已失效的 `tcp_adv_win_scale`。

## 文件路径清单

| 路径 | 用途说明 |
|
| `/etc/sysctl.d/99-netflow-zram.conf` | ZRAM 配套的 swappiness / page-cluster |
| `/var/lib/netflow/docker-digests-*.txt` | Docker 项目更新前记下的版本，用于回滚 |
| `/var/log/netflow-update.log` | 系统更新日志（小盘模式在后台运行，看这里） |


本仓库公开，不放任何密钥：Komari 等需要密钥的步骤手动做；机器专属参数在运行时传入。
