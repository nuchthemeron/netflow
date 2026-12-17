#!/usr/bin/env bash
# vkit — 新 VPS 初始化工具 (Debian / Ubuntu)
#
# 用法:
#   vkit              打开菜单
#   vkit new          新机一条龙: 基础工具 → ZRAM → TCP 调优 (原版 BBR + fq, 不换内核; 问一次带宽)
#   vkit base         更新系统 + 装常用工具
#   vkit zram         配置 ZRAM 内存压缩 (内存一半, 最多 4G)
#   vkit tcp [Mbps]   TCP 调优 (调用 netflow; 带数字则直接按该带宽调)
#   vkit docker       安装 Docker + 日志自动轮转
#   vkit clean        系统清理 (apt 缓存 / 旧日志 / 悬空镜像)
#   vkit status       查看当前状态
#   vkit update       系统更新 (不动 Docker 镜像); --reboot 需要时自动重启, --dry-run 只看不动
#   vkit update --lowdisk   小盘机更新: 停容器删镜像腾空间 → 升级 → 按原版本拉回 (后台运行)
#   vkit docker-update      更新所有 compose 项目 (先记下旧版本); --dry-run 只看哪些有新版本
#   vkit docker-rollback    按上一次更新记录回到旧版本
#
# 每个模块都可以单独跑、重复跑；已经做过的会自动跳过或覆盖成同样的结果。
# 本仓库是公开的: 这里不放任何密钥 (Komari 等需要密钥的步骤手动做)。

set -uo pipefail
umask 022

VERSION="0.2"
RAW_BASE="${VKIT_RAW_BASE:-https://raw.githubusercontent.com/nuchthemeron/vkit/main}"
SELF_PATH="/usr/local/bin/vkit"
BASE_PKGS="curl wget nano git unzip htop sudo gnupg lsb-release ca-certificates"
export DEBIAN_FRONTEND=noninteractive

if [ -t 1 ]; then
  green=$'\033[0;32m'; red=$'\033[0;31m'; yellow=$'\033[0;33m'
  cyan=$'\033[0;36m';  dim=$'\033[2m';    bold=$'\033[1m'; plain=$'\033[0m'
else
  green=''; red=''; yellow=''; cyan=''; dim=''; bold=''; plain=''
fi
ok(){   printf '  %s✓%s %s\n' "$green" "$plain" "$*"; }
info(){ printf '  %s·%s %s\n' "$cyan"  "$plain" "$*"; }
warn(){ printf '  %s!%s %s\n' "$yellow" "$plain" "$*" >&2; }
die(){  printf '  %s✕%s %s\n' "$red"   "$plain" "$1" >&2; exit "${2:-1}"; }
step(){ printf '\n  %s%s%s\n' "$bold" "$*" "$plain"; }

need_root(){ [ "$(id -u)" = 0 ] || die "请用 root 运行"; }
need_apt(){ command -v apt-get >/dev/null 2>&1 || die "只支持 Debian / Ubuntu (没找到 apt-get)"; }
have_tty(){ : 2>/dev/null </dev/tty; }
ask(){ local a=""; printf '%s' "$1" >&2; read -r a 2>/dev/null </dev/tty || return 1; printf '%s' "$a"; }
yes_no(){ local a; a=$(ask "$1 [y/N]: ") || return 1; [[ "$a" =~ ^[Yy]$ ]]; }

virt_type(){
  command -v systemd-detect-virt >/dev/null 2>&1 && { systemd-detect-virt 2>/dev/null || echo none; return; }
  [ -d /proc/vz ] && { echo openvz; return; }
  grep -qa container=lxc /proc/1/environ 2>/dev/null && { echo lxc; return; }
  echo unknown
}
is_container(){ case "$(virt_type)" in openvz|lxc|lxc-libvirt|docker|podman|systemd-nspawn|wsl) return 0 ;; esac; return 1; }

self_install(){
  [ "$(id -u)" = 0 ] || return 0
  case "$0" in "$SELF_PATH") return 0 ;; esac
  if [ -f "$0" ] && [ -r "$0" ]; then
    cp -f "$0" "$SELF_PATH" && chmod 755 "$SELF_PATH"
  elif command -v curl >/dev/null 2>&1; then
    curl -fsSL --max-time 10 "$RAW_BASE/vkit.sh" -o "$SELF_PATH.tmp" 2>/dev/null &&
      head -n1 "$SELF_PATH.tmp" | grep -q '^#!' && mv -f "$SELF_PATH.tmp" "$SELF_PATH" && chmod 755 "$SELF_PATH"
    rm -f "$SELF_PATH.tmp"
  fi
  return 0
}

# ── 1. 基础工具 ─────────────────────────────────────────────────────────────
mod_base(){
  need_apt; step "基础工具"
  apt-get update -q || die "apt-get update 失败"
  apt-get -y -q -o Dpkg::Options::=--force-confold upgrade || warn "系统升级有报错, 继续"
  # shellcheck disable=SC2086
  apt-get -y -q install $BASE_PKGS || die "常用工具安装失败"
  ok "系统已更新, 常用工具已装好"
}

# ── 2. ZRAM ────────────────────────────────────────────────────────────────
mod_zram(){
  need_apt; step "ZRAM 内存压缩"
  is_container && { warn "容器类 VPS ($(virt_type)) 不能用 ZRAM, 跳过"; return 0; }
  # 精简/云内核可能没带 zram 模块: 先确认, 没有就跳过, 不装没用的包
  if ! modinfo zram >/dev/null 2>&1 && [ ! -e /sys/class/zram-control ] && [ ! -e /sys/block/zram0 ]; then
    warn "当前内核 $(uname -r) 没有 zram 模块, 跳过"; return 0
  fi
  # 已有别的 ZRAM 方案 (systemd zram-generator) 时不叠加第二套
  local units; units=$(systemctl list-units --all --no-legend 2>/dev/null || true)
  if [ -f /etc/systemd/zram-generator.conf ] || [[ "$units" == *systemd-zram-setup@* ]]; then
    warn "检测到 systemd zram-generator 已在管理 ZRAM, 不再重复配置"; return 0
  fi
  modprobe zram num_devices=1 2>/dev/null || true
  dpkg -s zram-tools >/dev/null 2>&1 || {
    apt-get update -q && apt-get -y -q install zram-tools || die "zram-tools 安装失败"; }

  # 压缩算法: 优先 lz4 (快), 内核不支持就退到 zstd / lzo-rle
  local algo=lz4 avail=""
  [ -r /sys/block/zram0/comp_algorithm ] && avail=$(cat /sys/block/zram0/comp_algorithm)
  if [ -n "$avail" ] && [[ " ${avail//[\[\]]/} " != *" lz4 "* ]]; then
    for a in zstd lzo-rle lzo; do [[ " ${avail//[\[\]]/} " == *" $a "* ]] && { algo=$a; break; }; done
    info "内核不支持 lz4, 改用 $algo"
  fi

  local total size
  total=$(awk '/^MemTotal:/{printf "%d", $2/1024}' /proc/meminfo)
  size=$(( total / 2 )); [ "$size" -gt 4096 ] && size=4096
  cat > /etc/default/zramswap <<CONF
# 由 vkit 生成: 内存一半, 最多 4G
ALGO=$algo
SIZE=$size
PRIORITY=100
CONF

  # swappiness=1: 尽量不换页, 只在真正吃紧时才用 ZRAM
  # page-cluster=0: ZRAM 在内存里, 不需要磁盘式的成批预读, 一次只读一页延迟更低
  cat > /etc/sysctl.d/99-vkit-swappiness.conf <<CONF
vm.swappiness = 1
vm.page-cluster = 0
CONF
  rm -f /etc/sysctl.d/99-swappiness.conf   # 旧笔记手动建的同名设置, 合并到上面这个文件
  grep -qsE '^[[:space:]]*vm\.(swappiness|page-cluster)' /etc/sysctl.conf &&
    warn "/etc/sysctl.conf 里也写了 swappiness/page-cluster, 可能和这里冲突, 建议删掉那几行"
  sysctl -q -p /etc/sysctl.d/99-vkit-swappiness.conf || true

  systemctl enable zramswap >/dev/null 2>&1 || true
  systemctl restart zramswap || true
  # 结果核对: 没真正挂上就明确报错, 不假装成功
  local swaps; swaps=$(swapon --show=NAME --noheadings 2>/dev/null || true)
  if [[ "$swaps" == *zram* ]]; then
    ok "ZRAM ${size} MB ($algo, 优先级 100), swappiness=1"
  else
    warn "ZRAM 没有挂上, 最近日志:"; journalctl -u zramswap -n 10 --no-pager 2>/dev/null | sed 's/^/    /'
    return 1
  fi
  # 已有磁盘 swap 时说明一下: ZRAM 优先级更高, 先用 ZRAM, 磁盘 swap 只做兜底
  [ -n "$(printf '%s\n' "$swaps" | awk '!/zram/ && NF')" ] &&
    info "还有磁盘 swap, 优先级比 ZRAM 低, 只在 ZRAM 用满后才会用到"
  swapon --show 2>/dev/null | sed 's/^/    /'
}

# ── 3. TCP 调优 (netflow) ───────────────────────────────────────────────────
mod_tcp(){
  step "TCP 调优 (netflow)"
  local nf=/usr/local/bin/netflow
  if [ ! -x "$nf" ]; then
    curl -fsSL --max-time 20 "$RAW_BASE/netflow.sh" -o "$nf.tmp" && head -n1 "$nf.tmp" | grep -q '^#!' &&
      mv -f "$nf.tmp" "$nf" && chmod 755 "$nf" || { rm -f "$nf.tmp"; die "下载 netflow 失败"; }
  fi
  if [ -n "${1:-}" ]; then "$nf" "$1"; else "$nf"; fi
}

# ── 4. Docker ──────────────────────────────────────────────────────────────
mod_docker(){
  step "Docker"
  if command -v docker >/dev/null 2>&1; then
    ok "Docker 已安装: $(docker --version 2>/dev/null)"
  else
    curl -fsSL https://get.docker.com | sh || die "Docker 安装失败"
  fi
  # 容器日志自动轮转: 每个容器最多 3 个 10M 文件, 不用再手动 truncate
  if [ ! -s /etc/docker/daemon.json ]; then
    mkdir -p /etc/docker
    printf '{\n  "log-driver": "json-file",\n  "log-opts": { "max-size": "10m", "max-file": "3" }\n}\n' > /etc/docker/daemon.json
    systemctl restart docker && ok "已设容器日志轮转 (10M × 3), 对之后新建的容器生效"
  else
    info "/etc/docker/daemon.json 已存在, 不改动"
  fi
}

# ── 6. 系统清理 ─────────────────────────────────────────────────────────────
mod_clean(){
  step "系统清理"
  local before; before=$(df -m / | awk 'NR==2{print $4}')
  command -v apt-get >/dev/null 2>&1 && { apt-get -y -q autoremove --purge >/dev/null; apt-get -q clean; }
  command -v journalctl >/dev/null 2>&1 && journalctl --vacuum-size=100M >/dev/null 2>&1
  command -v docker >/dev/null 2>&1 && docker image prune -f >/dev/null 2>&1
  local after; after=$(df -m / | awk 'NR==2{print $4}')
  ok "清理完成, 释放约 $(( after - before )) MB (旧内核/无用包、apt 缓存、超过 100M 的日志、悬空镜像)"
}

# ── 7. 系统更新 ────────────────────────────────────────────────────────────
# 参数都可以用同名环境变量覆盖, 例如: DISK_RATIO=60 PULL_FIRST="node" vkit update --lowdisk
UPD_LOG=/var/log/vkit-update.log
VKIT_VAR=/var/lib/vkit
UPD_STATE=$VKIT_VAR/update-state              # 小盘模式记录: 项目|目录|配置文件|镜像|digest|大小MB
UPD_ENV=$VKIT_VAR/update.env                  # 小盘模式参数, 重启后续跑时读回
UPD_UNIT=/etc/systemd/system/vkit-update.service
LOWDISK_WARN_MB=${LOWDISK_WARN_MB:-500}       # 普通模式: 根分区可用低于它就建议改用 --lowdisk
LOWDISK_MIN_MB=${LOWDISK_MIN_MB:-300}         # 小盘模式: 停容器删镜像后至少要有这么多才升级
PULL_MARGIN_MB=${PULL_MARGIN_MB:-20}          # 小盘模式: 拉每个镜像时额外留的余量
DISK_RATIO=${DISK_RATIO:-100}                 # 小盘模式: 镜像实际占盘 ≈ 标称大小 × 这个百分比 (btrfs 压缩盘约 60)
PULL_FIRST=${PULL_FIRST:-}                    # 小盘模式: 先拉起哪些 compose 项目 (项目名或目录名, 空格分隔)
APT_O=(-o DPkg::Lock::Timeout=300 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)
UPD_BG=0

free_mb(){ sync; df -m / | awk 'NR==2{print $4}'; }
ulog(){
  if [ "$UPD_BG" = 1 ]; then printf '[%s] %s\n' "$(date '+%F %T')" "$*"
  else printf '[%s] %s\n' "$(date '+%F %T')" "$*" >>"$UPD_LOG"; info "$*"; fi
}

# 镜像对应的仓库 digest (repo@sha256:...); 本地构建的镜像没有, 返回空
img_digest(){
  local img=$1 repo tag d
  [[ "$img" == *@sha256:* ]] && { echo "$img"; return; }
  tag=${img##*:}; repo=$img; [[ "$img" == *:* && "$tag" != */* ]] && repo=${img%:*}
  for d in $(docker image inspect -f '{{range .RepoDigests}}{{.}} {{end}}' "$img" 2>/dev/null); do
    [ "${d%@*}" = "$repo" ] && { echo "$d"; return; }
  done
  docker image inspect -f '{{index .RepoDigests 0}}' "$img" 2>/dev/null || true
}

# 在 compose 项目里执行: compose_run 项目 目录 配置文件(逗号分隔) 子命令...
compose_run(){
  local proj=$1 dir=$2 cfg=$3 f a=(); shift 3
  local IFS=,; for f in $cfg; do a+=(-f "$f"); done; unset IFS
  (cd "$dir" && docker compose -p "$proj" "${a[@]}" "$@")
}

# 正在运行的 compose 容器: 项目|目录|配置文件|服务|容器名|镜像
running_compose(){
  docker ps --format '{{.Label "com.docker.compose.project"}}|{{.Label "com.docker.compose.project.working_dir"}}|{{.Label "com.docker.compose.project.config_files"}}|{{.Label "com.docker.compose.service"}}|{{.Names}}|{{.Image}}' 2>/dev/null
}

# grub 自检: 记录的安装盘不存在时 (换盘 / 克隆后盘编号变了) 改成当前系统盘, 否则 grub-pc 升级会失败
grub_check(){
  dpkg -s grub-pc >/dev/null 2>&1 || return 0
  local dev d missing="" disk now="" l
  dev=$(debconf-show grub-pc 2>/dev/null | awk -F': ' '/grub-pc\/install_devices:/{print $2}')
  [ -n "$dev" ] || return 0
  for d in ${dev//,/ }; do [ -e "$d" ] || missing="$missing $d"; done
  [ -z "$missing" ] && { ulog "grub 自检: $dev 存在"; return 0; }
  disk=$(lsblk -no pkname "$(findmnt -nvo SOURCE /)" 2>/dev/null | head -1)
  [ -n "$disk" ] || { ulog "!! grub 自检: 记录的盘$missing 不存在, 也找不到当前系统盘, 需要手动处理"; return 1; }
  for l in /dev/disk/by-id/*; do
    [[ "$l" == *-part* ]] && continue
    [ "$(readlink -f "$l")" = "/dev/$disk" ] && { now=$l; break; }
  done
  now=${now:-/dev/$disk}
  if [ "${1:-}" = dry ]; then ulog "grub 自检: 记录的盘$missing 不存在, 会改成 $now (dry-run, 没改)"; return 0; fi
  echo "grub-pc grub-pc/install_devices multiselect $now" | debconf-set-selections
  ulog "grub 自检: 记录的盘$missing 不存在, 已改成 $now"
}

mod_update(){
  local lowdisk=0 reboot=0 dry=0 a
  for a in "$@"; do case "$a" in
    --lowdisk) lowdisk=1 ;; --reboot) reboot=1 ;; --dry-run) dry=1 ;;
    *) die "update 不认识的参数: $a (可用: --lowdisk --reboot --dry-run)" ;;
  esac; done
  need_apt; mkdir -p "$VKIT_VAR"
  [ "$lowdisk" = 1 ] && { lowdisk_start "$dry"; return; }
  step "系统更新 (普通模式)"
  local free; free=$(free_mb)
  if [ "$free" -lt "$LOWDISK_WARN_MB" ]; then
    warn "根分区只剩 ${free} MB, 普通模式可能把盘写满; 小盘机建议用: vkit update --lowdisk"
    [ "$dry" = 1 ] || { yes_no "  仍用普通模式继续?" || die "已取消"; }
  fi
  if [ "$dry" = 1 ]; then
    info "dry-run: 用现有软件列表估算 (没有 apt update)"
    info "可升级 $(apt-get -s "${APT_O[@]}" full-upgrade 2>/dev/null | grep -c '^Inst') 个包, 根分区可用 ${free} MB"
    grub_check dry
    info "会执行: apt update → full-upgrade → autoremove --purge → clean; 不动 Docker 镜像"
    return 0
  fi
  local before; before=$(docker ps --format '{{.Names}}' 2>/dev/null | sort)
  ulog "===== 普通模式开始, 可用 ${free} MB"
  grub_check
  apt-get "${APT_O[@]}" update -q || die "apt update 失败"
  apt-get "${APT_O[@]}" -y -q full-upgrade || die "full-upgrade 失败, 看上面的报错"
  apt-get "${APT_O[@]}" -y -q autoremove --purge
  apt-get -q clean
  ulog "升级完成, 可用 $(free_mb) MB"
  if [ ! -f /var/run/reboot-required ]; then ok "系统已是最新, 不需要重启"; return 0; fi
  warn "需要重启: $(tr '\n' ' ' </var/run/reboot-required.pkgs 2>/dev/null)"
  [ "$reboot" = 1 ] || { info "确认后手动重启, 或下次用: vkit update --reboot"; return 0; }
  local after missing; after=$(docker ps --format '{{.Names}}' 2>/dev/null | sort)
  missing=$(comm -23 <(printf '%s\n' "$before") <(printf '%s\n' "$after") | grep . || true)
  if [ -n "$missing" ]; then
    warn "这些容器升级前在跑, 现在没在跑, 先不重启: $(echo $missing)"; return 1
  fi
  ulog "容器都在跑, 10 秒后重启"; sleep 10; systemctl reboot
}

# ── 小盘模式: 停容器 → 删镜像 → 升级 → 需要就重启 → 按原 digest 逐个拉回 ──
lowdisk_record(){   # 写 $UPD_STATE; 有拉不回来的容器就返回 1
  local proj dir cfg svc name img dig size bad=0
  : >"$UPD_STATE.new"
  while IFS='|' read -r proj dir cfg svc name img; do
    if [ -z "$proj" ] || [ -z "$dir" ]; then ulog "!! 容器 $name 不是 compose 启动的, 小盘模式拉不回来"; bad=1; continue; fi
    dig=$(img_digest "$img")
    [ -n "$dig" ] || { ulog "!! 容器 $name 的镜像 $img 是本地构建的, 删了拉不回来"; bad=1; continue; }
    size=$(docker image inspect -f '{{.Size}}' "$img" | awk '{printf "%d", $1/1048576+1}')
    echo "$proj|$dir|$cfg|$img|$dig|$size" >>"$UPD_STATE.new"
  done < <(running_compose)
  # 同一个项目同一个镜像只记一次
  awk '!seen[$0]++' "$UPD_STATE.new" >"$UPD_STATE"; rm -f "$UPD_STATE.new"
  return "$bad"
}

lowdisk_start(){
  local dry=$1
  step "系统更新 (小盘模式)"
  [ -x "$SELF_PATH" ] || die "$SELF_PATH 不存在, 先运行一次 vkit 让它装好自己"
  info "参数: LOWDISK_MIN_MB=$LOWDISK_MIN_MB PULL_MARGIN_MB=$PULL_MARGIN_MB DISK_RATIO=$DISK_RATIO PULL_FIRST=${PULL_FIRST:-无}"
  if [ "$dry" = 1 ]; then
    local free total=0 p d i g s UPD_STATE=$VKIT_VAR/update-state.dry
    free=$(free_mb)
    info "dry-run: 只看不动。根分区可用 ${free} MB"
    lowdisk_record || warn "上面的容器小盘模式处理不了, 真跑会中止"
    while IFS='|' read -r p d _ i g s; do
      g=${g##*@sha256:}; info "会停掉并按原 digest 拉回: $p ($d)  $i  ${g:0:12}  ${s} MB"
      total=$(( total + s * DISK_RATIO / 100 + PULL_MARGIN_MB ))
    done <"$UPD_STATE"
    rm -f "$UPD_STATE"
    info "拉回全部镜像约需 ${total} MB"
    info "可升级 $(apt-get -s "${APT_O[@]}" full-upgrade 2>/dev/null | grep -c '^Inst') 个包 (按现有软件列表估算)"
    grub_check dry
    [ -f /var/run/reboot-required ] && info "现在已有「需要重启」标记"
    info "真跑: vkit update --lowdisk (后台运行, SSH 断开不影响; 日志 $UPD_LOG)"
    return 0
  fi
  systemctl is-active -q vkit-update-run 2>/dev/null && die "已经有一次小盘更新在跑: tail -f $UPD_LOG"
  printf 'LOWDISK_MIN_MB=%q\nPULL_MARGIN_MB=%q\nDISK_RATIO=%q\nPULL_FIRST=%q\n' \
    "$LOWDISK_MIN_MB" "$PULL_MARGIN_MB" "$DISK_RATIO" "$PULL_FIRST" >"$UPD_ENV"
  systemd-run --unit=vkit-update-run --collect --no-block "$SELF_PATH" _lowdisk phase1 >/dev/null 2>&1 ||
    die "systemd-run 启动失败"
  ok "已在后台开始。容器会停几分钟, 需要时会自动重启并把容器拉回来"
  info "看进度: tail -f $UPD_LOG"
}

lowdisk_make_room(){   # 参数 kernels: 同时删掉不是当前运行的旧内核 (只在重启后做)
  ulog "腾空间前可用 $(free_mb) MB"
  apt-get -q clean >/dev/null 2>&1
  rm -f /var/cache/apt/*.bin
  rm -rf /var/lib/apt/lists/*; mkdir -p /var/lib/apt/lists/partial   # 软件列表, 下次 apt update 会重新下载
  docker image prune -f >/dev/null 2>&1
  docker builder prune -a -f >/dev/null 2>&1
  if [ "${1:-}" = kernels ]; then
    local k run; run=$(uname -r)
    for k in $(dpkg -l 'linux-image-[0-9]*' 2>/dev/null | awk '/^ii/{print $2}'); do
      [ "$k" = "linux-image-$run" ] || { ulog "删旧内核 $k"; apt-get "${APT_O[@]}" -y -q purge "$k" >/dev/null 2>&1; }
    done
  fi
  ulog "腾空间后可用 $(free_mb) MB"
}

lowdisk_bring_up(){
  ulog "===== 拉起容器"
  [ -s "$UPD_STATE" ] || { ulog "!! 没有记录文件 $UPD_STATE, 无法拉起"; return; }
  dpkg --audit 2>/dev/null | grep -q . && { ulog "有没装完的包, 先 dpkg --configure -a"; dpkg --configure -a >/dev/null 2>&1; }
  lowdisk_make_room "${1:-}"
  local order="" p d c i g s n w need have ok t
  for w in $PULL_FIRST; do
    order="$order $(awk -F'|' -v w="$w" '$1==w || $2 ~ "/"w"$" {print $1}' "$UPD_STATE" | head -1)"
  done
  order="$order $(cut -d'|' -f1 "$UPD_STATE" | awk '!s[$0]++')"
  for p in $(printf '%s\n' $order | awk 'NF && !s[$0]++'); do
    n=0
    while IFS='|' read -r _ d c i g s; do
      docker image inspect "$i" >/dev/null 2>&1 && continue
      need=$(( s * DISK_RATIO / 100 + PULL_MARGIN_MB )); have=$(free_mb)
      if [ "$have" -lt "$need" ]; then ulog "!! 空间不够拉 $i: 约需 ${need} MB, 只有 ${have} MB, 跳过"; n=1; continue; fi
      ulog "拉 $i (约 ${s} MB, 可用 ${have} MB): $g"
      ok=0
      for t in 1 2 3; do docker pull -q "$g" >/dev/null 2>&1 && { ok=1; break; }; ulog "  第 $t 次拉取失败, 20 秒后重试"; sleep 20; done
      if [ "$ok" = 1 ]; then docker tag "$g" "$i"; else ulog "!! 拉取 $i 失败"; n=1; fi
    done < <(awk -F'|' -v p="$p" '$1==p' "$UPD_STATE")
    [ "$n" = 1 ] && { ulog "!! 项目 $p 有镜像没拉回来, 不启动"; continue; }
    IFS='|' read -r _ d c _ < <(awk -F'|' -v p="$p" '$1==p' "$UPD_STATE" | head -1)
    if compose_run "$p" "$d" "$c" up -d --pull never >/dev/null 2>&1; then ulog "已拉起 $p (可用 $(free_mb) MB)"
    else ulog "!! compose up 失败: $p ($d)"; fi
  done
  sleep 15
  docker ps -a --format '{{.Names}} {{.Status}}' | while read -r l; do ulog "  $l"; done
  ulog "===== 拉起结束, 可用 $(free_mb) MB"
}

lowdisk_phase1(){
  ulog "===== 小盘模式阶段 1, 可用 $(free_mb) MB, 参数: LOWDISK_MIN_MB=$LOWDISK_MIN_MB PULL_MARGIN_MB=$PULL_MARGIN_MB DISK_RATIO=$DISK_RATIO PULL_FIRST=${PULL_FIRST:-无}"
  lowdisk_record || { ulog "!! 有容器拉不回来, 中止 (什么都没动)"; return 1; }
  sed 's/^/  记录: /' "$UPD_STATE"
  trap 'ulog "阶段 1 出错退出"; lowdisk_bring_up' EXIT
  grub_check || exit 1
  local p d c
  while IFS='|' read -r p d c; do compose_run "$p" "$d" "$c" down >/dev/null 2>&1; done < <(cut -d'|' -f1-3 "$UPD_STATE" | awk '!s[$0]++')
  ulog "容器已停"
  docker image prune -a -f >/dev/null; docker builder prune -a -f >/dev/null 2>&1
  apt-get -q clean; journalctl --vacuum-size=20M >/dev/null 2>&1
  ulog "镜像已删, 可用 $(free_mb) MB"
  [ "$(free_mb)" -ge "$LOWDISK_MIN_MB" ] || { ulog "!! 可用不足 ${LOWDISK_MIN_MB} MB, 不升级"; exit 1; }
  apt-get "${APT_O[@]}" update -q >/dev/null || { ulog "!! apt update 失败"; exit 1; }
  ulog "待升级 $(apt list --upgradable 2>/dev/null | tail -n +2 | grep -c .) 个, 可用 $(free_mb) MB"
  apt-get "${APT_O[@]}" -y -q full-upgrade || { ulog "!! full-upgrade 失败"; exit 1; }
  apt-get -q clean
  ulog "升级完成, 可用 $(free_mb) MB"
  trap - EXIT
  if [ -f /var/run/reboot-required ]; then
    printf '[Unit]\nDescription=vkit update: continue after reboot\nAfter=network-online.target docker.service\nWants=network-online.target\n[Service]\nType=oneshot\nExecStart=%s _lowdisk phase2\n[Install]\nWantedBy=multi-user.target\n' "$SELF_PATH" >"$UPD_UNIT"
    systemctl daemon-reload && systemctl enable -q vkit-update.service
    ulog "需要重启, 开机后自动续跑"; sync; systemctl reboot
  else
    lowdisk_phase2
  fi
}

lowdisk_phase2(){
  trap 'lowdisk_bring_up kernels; systemctl disable -q vkit-update.service 2>/dev/null; rm -f "$UPD_UNIT"; systemctl daemon-reload; rm -f "$UPD_ENV"' EXIT
  ulog "===== 阶段 2, 内核 $(uname -r)"
  local i; for i in 1 2 3 4 5 6; do docker info >/dev/null 2>&1 && break; sleep 10; done
}

lowdisk_internal(){   # 由 systemd 调用: vkit _lowdisk phase1|phase2|bring_up
  UPD_BG=1; exec >>"$UPD_LOG" 2>&1
  # shellcheck disable=SC1090
  [ -f "$UPD_ENV" ] && . "$UPD_ENV"
  case "${1:-}" in
    phase1) lowdisk_phase1 ;; phase2) lowdisk_phase2 ;; bring_up) lowdisk_bring_up ;;
    *) ulog "不认识的阶段: ${1:-}"; exit 1 ;;
  esac
}

# ── 8. Docker 更新 / 回滚 ──────────────────────────────────────────────────
# 记录格式: 项目|目录|配置文件|服务|容器名|镜像|digest
mod_docker_update(){
  local dry=0 a; for a in "$@"; do case "$a" in --dry-run) dry=1 ;; *) die "docker-update 不认识的参数: $a" ;; esac; done
  command -v docker >/dev/null 2>&1 || die "没装 Docker"
  step "Docker 项目更新$([ "$dry" = 1 ] && echo ' (dry-run, 只看不动)')"
  mkdir -p "$VKIT_VAR"
  local rows; rows=$(running_compose | awk -F'|' '$1!=""')
  [ -n "$rows" ] || { info "没有在跑的 compose 项目"; return 0; }
  local other; other=$(docker ps --format '{{.Label "com.docker.compose.project"}}|{{.Names}}' | awk -F'|' '$1==""{printf "%s ", $2}')
  [ -n "${other// /}" ] && info "不是 compose 启动的容器不处理: $other"
  local rec="$VKIT_VAR/docker-digests-$(date +%Y%m%d-%H%M%S).txt" p d c s n i g remote
  while IFS='|' read -r p d c s n i; do echo "$p|$d|$c|$s|$n|$i|$(img_digest "$i")"; done <<<"$rows" >"$rec.tmp"
  if [ "$dry" = 1 ]; then
    while IFS='|' read -r p d c s n i g; do
      remote=$(docker buildx imagetools inspect "$i" --format '{{.Manifest.Digest}}' 2>/dev/null || true)
      if [ -z "$g" ]; then a="本地构建, 跳过"
      elif [ -z "$remote" ]; then a="查不到远端版本"
      elif [ "${g##*@}" = "$remote" ]; then a="已是最新"
      else a="有新版本 ${remote:7:12}"; fi
      g=${g##*@sha256:}; info "$p / $s: $i  当前 ${g:0:12} → $a"
    done <"$rec.tmp"
    rm -f "$rec.tmp"
    info "真跑会: 清掉上次更新留下的旧镜像 → 记下当前 digest → 每个项目 pull + up -d --remove-orphans"
    return 0
  fi
  mv "$rec.tmp" "$rec"
  local freed; freed=$(docker image prune -f 2>/dev/null | awk '/reclaimed/{print $NF}')
  info "已清掉上次更新留下的旧镜像 (${freed:-0B})"
  local failed="" changed="" before after
  while IFS='|' read -r p d c; do
    before=$(docker ps -q --filter "label=com.docker.compose.project=$p" | xargs -r docker inspect -f '{{.Image}}' | sort | tr '\n' ' ')
    if ! compose_run "$p" "$d" "$c" pull -q --ignore-buildable; then warn "$p: 拉取失败, 跳过"; failed="$failed $p"; continue; fi
    if ! compose_run "$p" "$d" "$c" up -d --remove-orphans >/dev/null 2>&1; then warn "$p: 启动失败, 回滚用: vkit docker-rollback"; failed="$failed $p"; continue; fi
    after=$(docker ps -q --filter "label=com.docker.compose.project=$p" | xargs -r docker inspect -f '{{.Image}}' | sort | tr '\n' ' ')
    if [ "$before" = "$after" ]; then ok "$p: 已是最新"; else ok "$p: 已更新"; changed="$changed $p"; fi
  done < <(cut -d'|' -f1-3 "$rec" | awk '!s[$0]++')
  info "更新前的版本记在 $rec"
  [ -n "$changed" ] && info "有更新的项目:$changed; 有问题可回滚: vkit docker-rollback"
  [ -z "$failed" ] || { warn "失败的项目:$failed"; return 1; }
}

mod_docker_rollback(){
  command -v docker >/dev/null 2>&1 || die "没装 Docker"
  local rec=${1:-$(ls -1t "$VKIT_VAR"/docker-digests-*.txt 2>/dev/null | head -1)}
  [ -f "$rec" ] || die "没有找到更新记录 ($VKIT_VAR/docker-digests-*.txt)"
  step "Docker 回滚到 $(basename "$rec") 记录的版本"
  local p d c s n i g bad
  while IFS='|' read -r p d c; do
    bad=0
    while IFS='|' read -r _ _ _ s n i g; do
      [ -n "$g" ] || { info "$p / $s: 本地构建的镜像, 跳过"; continue; }
      if ! docker image inspect "$g" >/dev/null 2>&1; then docker pull -q "$g" >/dev/null || { warn "$p / $s: 拉不到 $g"; bad=1; continue; }; fi
      docker tag "$g" "$i"
    done < <(awk -F'|' -v p="$p" '$1==p' "$rec")
    [ "$bad" = 1 ] && { warn "$p: 有镜像拿不到, 不动它"; continue; }
    compose_run "$p" "$d" "$c" up -d --pull never >/dev/null 2>&1 && ok "$p: 已回到记录的版本" || warn "$p: 启动失败"
  done < <(cut -d'|' -f1-3 "$rec" | awk '!s[$0]++')
  info "注意: 下次 vkit docker-update 会再拉最新版; 想一直停在旧版, 在 compose 文件里写死版本"
}

# ── 状态 ───────────────────────────────────────────────────────────────────
mod_status(){
  step "当前状态"
  printf '    系统      %s\n' "$(. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-?}")"
  printf '    内核      %s (%s, 虚拟化 %s)\n' "$(uname -r)" "$(uname -m)" "$(virt_type)"
  printf '    拥塞控制  %s / 队列 %s\n' "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)" "$(sysctl -n net.core.default_qdisc 2>/dev/null)"
  printf '    ZRAM      %s\n' "$(swapon --show=NAME,SIZE --noheadings 2>/dev/null | awk '/zram/{s=$2; exit} END{print (s ? s : "未开启")}')"
  printf '    netflow   %s\n' "$([ -f /etc/sysctl.d/99-netflow.conf ] && sed -n 's/^# Target=\([0-9]*\)Mbps.*/已调优 \1 Mbps/p' /etc/sysctl.d/99-netflow.conf || echo 未调优)"
  printf '    Docker    %s\n' "$(docker --version 2>/dev/null || echo 未安装)"
  printf '    内存      %s\n' "$(free -m | awk '/Mem:/{printf "%s MB, 可用 %s MB", $2, $7}')"
}

# ── 新机一条龙 ─────────────────────────────────────────────────────────────
mod_new(){
  local bw="${1:-}"
  if [ -z "$bw" ] && have_tty; then
    bw=$(ask "  这台机的目标带宽 (Mbps, 如 300; 直连回国 240~300, 纯落地 1000): ") || bw=""
  fi
  case "$bw" in ''|*[!0-9]*) die "需要一个带宽数字, 例如: vkit new 300" ;; esac
  mod_base; mod_zram; mod_tcp "$bw"
  step "完成"
  mod_status
  info "Docker / Komari 按需另装: vkit docker"
}

menu(){
  have_tty || die "没有可交互的终端, 用法见: vkit help"
  while true; do
    printf '\n  %svkit%s 新 VPS 初始化  %sv%s%s\n' "$bold" "$plain" "$dim" "$VERSION" "$plain"
    printf '    1. 新机一条龙 (基础 → ZRAM → TCP)\n'
    printf '    2. 基础工具    3. ZRAM    4. TCP 调优\n'
    printf '    5. Docker      6. 系统清理    7. 查看状态\n'
    printf '    8. 系统更新    9. Docker 项目更新    0. 退出\n'
    case "$(ask '  选择: ')" in
      1) mod_new ;; 2) mod_base ;; 3) mod_zram ;; 4) mod_tcp ;;
      5) mod_docker ;; 6) mod_clean ;; 7) mod_status ;;
      8) mod_update ;; 9) mod_docker_update ;; *) exit 0 ;;
    esac
  done
}

usage(){ awk 'NR==1{next} /^#/{sub(/^# ?/,"  "); print; next} {exit}' "$0" 2>/dev/null || echo "  vkit help"; }

case "${1:-}" in
  help|-h|--help) usage; exit 0 ;;
esac
need_root
self_install
case "${1:-}" in
  "")      menu ;;
  new)     mod_new "${2:-}" ;;
  base)    mod_base ;;
  zram)    mod_zram ;;
  tcp)     mod_tcp "${2:-}" ;;
  docker)  mod_docker ;;
  clean)   mod_clean ;;
  status)  mod_status ;;
  update)  shift; mod_update "$@" ;;
  docker-update)   shift; mod_docker_update "$@" ;;
  docker-rollback) shift; mod_docker_rollback "$@" ;;
  _lowdisk) lowdisk_internal "${2:-}" ;;
  *)       warn "不认识的命令: $1"; usage; exit 1 ;;
esac
