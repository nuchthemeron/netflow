#!/usr/bin/env bash
# NetFlow — 新 VPS 初始化与 TCP 调优 (Debian / Ubuntu)
#
# 用法: 直接运行 netflow 打开菜单, 所有功能都在菜单里。
#   bash <(curl -fsSL https://raw.githubusercontent.com/nuchthemeron/netflow/main/netflow.sh)
# 第一次运行会装到 /usr/local/bin/netflow, 之后敲 netflow 即可。
#
# TCP 调优算法源自 tcpfit (v0.5.9): 固定 220ms 跨国 BDP 基准, 原版 BBR + fq, 不换内核;
# 带宽 <1000 Mbps 用 HTB 限速 + fq, >=1000 用纯 fq。
#
# 给自动化脚本用的非交互入口 (菜单里都有同样的功能, 平时不用记):
#   netflow <Mbps>               按带宽做 TCP 调优
#   netflow check                检查 TCP 调优是否生效 (全部正常返回 0)
#   netflow status | rollback    TCP 参数与出厂对比 / 还原出厂
#   netflow new <Mbps>           新机初始化: 系统升级 + 常用工具 → Docker → ZRAM → TCP
#   netflow update [--lowdisk] [--reboot] [--dry-run]
#   netflow docker-update [--lowdisk] [--dry-run] | docker-rollback [记录文件]
#   netflow sni-scan <落地机IP> [--16|--asn]      REALITY SNI: 在扫描机上扫同机房网段并清洗
#   netflow sni-check --nets "<网段>" <域名...>    REALITY SNI: 在落地机上体检并打分
#
# 本仓库是公开的: 这里不放任何密钥 (Komari 等需要密钥的步骤手动做)。

set -uo pipefail
umask 022

VERSION="2.2"
FIXED_RTT=220
FIXED_ROLE="proxy"
SHAPE_MAX_BW=1000

# GitHub Raw 直链：支持 bash <(curl ...) 运行时自动安装或更新 /usr/local/bin/netflow
SELF_RAW_URL="${NETFLOW_RAW_URL:-https://raw.githubusercontent.com/nuchthemeron/netflow/main/netflow.sh}"

STATE_DIR="/var/lib/netflow"
SNAPSHOT="$STATE_DIR/origin.snapshot"
SYSCTL_FILE="/etc/sysctl.d/99-netflow.conf"
BBR_MODULE_FILE="/etc/modules-load.d/netflow-bbr.conf"
QDISC_SCRIPT="/usr/local/sbin/netflow-qdisc.sh"
QDISC_UNIT="/etc/systemd/system/netflow-qdisc.service"
ROUTE_HOOK="/etc/networkd-dispatcher/routable.d/50-netflow-initcwnd"
INITCWND_UNIT="/etc/systemd/system/netflow-initcwnd.service"
INITCWND_SCRIPT="/usr/local/sbin/netflow-initcwnd.sh"
INITCWND_DHCPCD_HOOK="99-netflow-initcwnd"                       # 放进 dhcpcd 的 hooks 目录
INITCWND_DHCLIENT_HOOK="/etc/dhcp/dhclient-exit-hooks.d/netflow-initcwnd"
INITCWND_BOOT_WAIT=90                                           # 开机时最多等默认路由出现多少秒
NETWORKD_DIR="/etc/systemd/network"
INITCWND_DROPIN_NAME="50-netflow-initcwnd.conf"
INITCWND_MARKER="$STATE_DIR/initcwnd.owned"
INITCWND_VALS="$STATE_DIR/initcwnd.vals"
ZRAM_SYSCTL="/etc/sysctl.d/99-netflow-zram.conf"
SELF_PATH="/usr/local/bin/netflow"
LOCK_FILE="/var/lock/netflow.lock"
BASE_PKGS="curl wget nano git unzip htop sudo gnupg lsb-release ca-certificates"
export DEBIAN_FRONTEND=noninteractive


# ── 视觉与排版 (Apple 极简风) ───────────────────────────────────────────────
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
rule(){ printf '  %s──────────────────────────────────────────────────────%s\n' "$dim" "$plain"; }

# CJK 中英文混合显示宽度计算 (确保双列对齐严丝合缝，不依赖 gawk)
_dispw(){
  printf '%s' "$1" | LC_ALL=C od -An -tu1 2>/dev/null | awk '
    {for(i=1;i<=NF;i++){b=$i
       if(b<128)            n++
       else if(b<192)       continue
       else if(b<224)       n++
       else if(b==226){ nx=$(i+1); if(nx==148||nx==149){ n++; i+=2; continue } n+=2 }
       else                 n+=2
    }} END{print n+0}'
}
kv(){
  local w; w=$(_dispw "$1")
  local pad=$(( 18 - w )); [ "$pad" -lt 1 ] && pad=1
  printf '  %s%s%*s%s%s\n' "$dim" "$1" "$pad" "" "$plain" "$2"
}

need_root(){ [ "$(id -u)" = 0 ] || die "请使用 root 权限运行"; }
have_tty(){ : 2>/dev/null </dev/tty; }

prompt_input(){
  local msg="$1" var=""
  printf '%s' "$msg" >&2
  read -r var 2>/dev/null </dev/tty || return 1
  printf '%s' "$var"
}

pause_return(){
  echo
  drain_tty
  printf "  %s按任意键返回主面板...%s" "$dim" "$plain" >&2
  read -rsn1 2>/dev/null </dev/tty || read -r 2>/dev/null </dev/tty || true
  echo
}

# 原生字符串匹配函数 (避免在 set -o pipefail 下使用 grep -q 引发 SIGPIPE 141 错误)
starts_with(){ case "$1" in "$2"*) return 0 ;; *) return 1 ;; esac; }
has_word(){
  case "$1" in
    "$2"|"$2"[!A-Za-z0-9_]*|*[!A-Za-z0-9_]"$2"|*[!A-Za-z0-9_]"$2"[!A-Za-z0-9_]*) return 0 ;;
    *) return 1 ;;
  esac
}
first_or(){
  local s="${1%%$'\n'*}"
  if [ -n "$s" ]; then printf '%s' "$s"; else printf '%s' "$2"; fi
}

take_lock(){
  command -v flock >/dev/null 2>&1 || return 0
  mkdir -p "$(dirname "$LOCK_FILE")" 2>/dev/null || return 0
  [ -w "$(dirname "$LOCK_FILE")" ] || return 0
  [ "${LOCK_HELD:-0}" = 1 ] && return 0
  exec 9>"$LOCK_FILE" || return 0
  flock -n 9 && { LOCK_HELD=1; return 0; }
  die "另一个 NetFlow 实例正在运行 (锁: $LOCK_FILE)"
}

drain_tty(){ while read -rsn1 -t 0.05 2>/dev/null </dev/tty; do :; done; return 0; }

is_posint(){
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  [ "$1" -ge "$2" ] 2>/dev/null && [ "$1" -le "$3" ] 2>/dev/null
}

strip_zeros(){
  local v="$1"
  case "$v" in ''|*[!0-9]*) printf '%s' "$v"; return ;; esac
  while [ "${#v}" -gt 1 ] && [ "${v#0}" != "$v" ]; do v=${v#0}; done
  printf '%s' "$v"
}

# 内核版本 >= 主.次 (如 kernel_ge 6 6)
kernel_ge(){
  local v maj min
  v=$(uname -r); maj=${v%%.*}; v=${v#*.}; min=${v%%[!0-9]*}
  [ "${maj:-0}" -gt "$1" ] 2>/dev/null && return 0
  [ "${maj:-0}" -eq "$1" ] 2>/dev/null && [ "${min:-0}" -ge "$2" ] 2>/dev/null
}

human_bytes(){
  local b="${1:-0}"
  if   [ "$b" -ge 1048576 ] 2>/dev/null; then printf '%d MB' $(( b / 1048576 ))
  elif [ "$b" -ge 1024 ]    2>/dev/null; then printf '%d KB' $(( b / 1024 ))
  else printf '%s B' "$b"; fi
}

self_install(){
  [ "$(id -u)" = 0 ] || return 0
  case "$0" in "$SELF_PATH") return 0 ;; esac
  if [ -f "$0" ] && [ -r "$0" ]; then
    # 先复制到临时文件再 mv: 不覆盖正在运行的旧文件 (bash 边跑边读脚本, 原地覆盖会让开着的旧菜单错乱)
    if cp -f "$0" "${SELF_PATH}.tmp" 2>/dev/null && chmod 755 "${SELF_PATH}.tmp"; then
      mv -f "${SELF_PATH}.tmp" "$SELF_PATH"
    else
      rm -f "${SELF_PATH}.tmp"
    fi
  elif [ -n "$SELF_RAW_URL" ] && command -v curl >/dev/null 2>&1; then
    local inst_ver=""
    [ -f "$SELF_PATH" ] && inst_ver=$(sed -n 's/^VERSION="\([^"]*\)".*/\1/p' "$SELF_PATH" 2>/dev/null || echo "")
    if [ "$inst_ver" != "$VERSION" ]; then
      if curl -fsSL --max-time 10 "$SELF_RAW_URL" -o "${SELF_PATH}.tmp" 2>/dev/null &&
         [ -s "${SELF_PATH}.tmp" ] &&
         starts_with "$(head -n 1 "${SELF_PATH}.tmp" 2>/dev/null)" '#!'; then
        mv -f "${SELF_PATH}.tmp" "$SELF_PATH" && chmod 755 "$SELF_PATH"
      else
        rm -f "${SELF_PATH}.tmp"
      fi
    fi
  fi
}


# ── 通用小工具 ──────────────────────────────────────────────────────────────
step(){ printf '\n  %s%s%s\n' "$bold" "$*" "$plain"; }
need_apt(){ command -v apt-get >/dev/null 2>&1 || die "只支持 Debian / Ubuntu (没找到 apt-get)"; }
ask(){ prompt_input "$@"; }
yes_no(){ local a; a=$(ask "$1 [y/N]: ") || return 1; [[ "$a" =~ ^[Yy]$ ]]; }

virt_type(){
  command -v systemd-detect-virt >/dev/null 2>&1 && { systemd-detect-virt 2>/dev/null || echo none; return; }
  [ -d /proc/vz ] && { echo openvz; return; }
  grep -qa container=lxc /proc/1/environ 2>/dev/null && { echo lxc; return; }
  echo unknown
}
is_container(){ case "$(virt_type)" in openvz|lxc|lxc-libvirt|docker|podman|systemd-nspawn|wsl) return 0 ;; esac; return 1; }

# 旧版 vkit 合并进 netflow: 搬走它留下的记录, 删掉旧命令 (重复运行无害)
migrate_vkit(){
  [ "$(id -u)" = 0 ] || return 0
  # 旧版小盘更新正在进行 (重启后还要续跑) 时先不动
  [ -f /etc/systemd/system/vkit-update.service ] && return 0
  systemctl is-active -q vkit-update-run 2>/dev/null && return 0
  local f moved=0
  if [ -d /var/lib/vkit ]; then
    mkdir -p "$STATE_DIR"
    for f in /var/lib/vkit/docker-digests-*.txt; do
      [ -f "$f" ] && mv -f "$f" "$STATE_DIR/" && moved=1
    done
    rm -rf /var/lib/vkit
  fi
  if [ -f /etc/sysctl.d/99-vkit-swappiness.conf ]; then
    [ -f "$ZRAM_SYSCTL" ] || cp -f /etc/sysctl.d/99-vkit-swappiness.conf "$ZRAM_SYSCTL"
    rm -f /etc/sysctl.d/99-vkit-swappiness.conf
  fi
  [ -f /var/log/vkit-update.log ] && { cat /var/log/vkit-update.log >>/var/log/netflow-update.log; rm -f /var/log/vkit-update.log; }
  if [ -e /usr/local/bin/vkit ]; then
    rm -f /usr/local/bin/vkit
    info "旧的 vkit 命令已合并进 netflow, 已删除"
  fi
  [ "$moved" = 1 ] && info "旧的 Docker 更新记录已搬到 $STATE_DIR"
  return 0
}
# ── 环境检测 ────────────────────────────────────────────────────────────────
route_field(){
  local key="$1" line="${2-}"
  [ $# -ge 2 ] || line=$(ip -4 route show default 2>/dev/null | head -1)
  printf '%s\n' "$line" | awk -v k="$key" '{for(i=1;i<NF;i++) if($i==k){print $(i+1); exit}}'
}

detect_iface(){
  local i
  i=$(route_field dev)
  [ -n "$i" ] || i=$(route_field dev "$(ip -6 route show default 2>/dev/null | head -1)")
  [ -n "$i" ] || i=$(route_field dev "$(ip -4 route get 1.1.1.1 2>/dev/null | head -1)")
  [ -n "$i" ] || i=$(route_field dev "$(ip -6 route get 2606:4700:4700::1111 2>/dev/null | head -1)")
  echo "$i"
}

detect_ram_mb(){ awk '/^MemTotal:/{printf "%d", $2/1024}' /proc/meminfo; }

tc_rate_mbit(){
  local r
  r=$(grep -oE 'rate [0-9.]+[KMGTkmgt]?bit' <<<"${1:-}")
  r=${r%%$'\n'*}; r=${r#rate }
  [ -n "$r" ] || return 1
  awk -v s="$r" 'BEGIN{
    u = s; sub(/^[0-9.]+/, "", u); sub(/bit$/, "", u); v = s + 0
    if      (u == "K" || u == "k") v = v/1000
    else if (u == "G" || u == "g") v = v*1000
    else if (u == "T" || u == "t") v = v*1000000
    else if (u == "")              v = v/1000000
    if (v == int(v)) printf "%d", v; else printf "%g", v }'
}

# ── 核心推导算法 (100% 源自 tcpfit v0.5.9) ──────────────────────────────────
calc_bdp(){ awk -v b="$1" -v r="$2" 'BEGIN{printf "%d", b*1000000/8*(r/1000)}'; }

calc_tcp_mem(){
  awk -v m="$1" 'BEGIN{
    pg=m*1024/4;
    low=int(pg/16); pres=int(pg/8); max=int(pg/4);
    if(low<4096) low=4096; if(pres<8192) pres=8192; if(max<16384) max=16384;
    printf "%d %d %d", low, pres, max
  }'
}

calc_buf_max(){
  awk -v b="$1" -v m="$2" 'BEGIN{
    v   = b*2 + 2097152
    cap = m*32768
    if(cap > 268435456) cap = 268435456
    if(v > cap) v = cap
    if(v < 4194304) v = 4194304
    printf "%d", v
  }'
}

# 原版推导原因解释函数：说明缓冲区上限是由 2×BDP 决定，还是被物理内存安全预算 (RAM/32) 封顶
buf_max_reason(){
  awk -v b="$1" -v m="$2" -v v="$3" 'BEGIN{
    target = b*2 + 2097152
    cap = m*32768; if(cap > 268435456) cap = 268435456
    if(v <= 4194304 && target < 4194304) { print "触发 4MB 保底下限"; exit }
    if(v >= cap && target > cap)         { print "受 RAM/32 内存安全上限封顶"; exit }
    print "2×BDP + 2MB 余量"
  }'
}

calc_buf_default(){
  local role="$1" bdp="$2"
  case "$role" in
    proxy) echo 1048576 ;;
    bulk)  awk -v b="$bdp" 'BEGIN{v=b; if(v<1048576)v=1048576; if(v>8388608)v=8388608; printf "%d", v}' ;;
    *)     echo 2097152 ;;
  esac
}

# ── 出厂基线快照 (只记录 netflow 会改的网络与缓冲参数) ─────────────────────
TUNED_KEYS="
  net.core.default_qdisc
  net.ipv4.tcp_congestion_control
  net.core.rmem_max
  net.core.wmem_max
  net.core.rmem_default
  net.core.wmem_default
  net.ipv4.tcp_rmem
  net.ipv4.tcp_wmem
  net.ipv4.tcp_mem
  net.ipv4.tcp_window_scaling
  net.ipv4.tcp_moderate_rcvbuf
  net.ipv4.tcp_adv_win_scale
  net.core.netdev_max_backlog
  net.core.netdev_budget
  net.core.netdev_budget_usecs
  net.core.optmem_max
  net.core.somaxconn
  net.ipv4.tcp_max_syn_backlog
  net.ipv4.tcp_slow_start_after_idle
  net.ipv4.tcp_no_metrics_save
  net.ipv4.tcp_mtu_probing
  net.ipv4.tcp_sack
  net.ipv4.tcp_dsack
  net.ipv4.tcp_timestamps
  net.ipv4.tcp_fastopen
  net.ipv4.tcp_syncookies
  net.ipv4.tcp_tw_reuse
  net.ipv4.tcp_fin_timeout
  net.ipv4.tcp_keepalive_time
  net.ipv4.ip_local_port_range
"

snap_val(){
  [ -f "$SNAPSHOT" ] || return 1
  awk -F'=' -v k="$1" '
    $1 ~ "^[[:space:]]*"k"[[:space:]]*$" {
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2)
      print $2; exit
    }' "$SNAPSHOT"
}

take_snapshot(){
  mkdir -p "$STATE_DIR"
  if [ -f "$SNAPSHOT" ]; then
    info "出厂快照已存在，继续保留最早的纯净基线 ($SNAPSHOT)"
    return 0
  fi
  if [ -f "$SYSCTL_FILE" ] || [ -f "$QDISC_SCRIPT" ]; then
    warn "检测到已有调优配置但缺少出厂快照，正在先还原系统默认值以提取纯净基线..."
    rm -f "$SYSCTL_FILE"
    sysctl --system >/dev/null 2>&1 || true
  fi
  local iface tmp want got; iface=$(detect_iface)
  tmp=$(mktemp "${SNAPSHOT}.XXXXXX" 2>/dev/null) || die "无法创建快照文件 (只读文件系统或磁盘已满)"
  if ! {
    echo "# netflow origin snapshot $(date -u +%FT%TZ)"
    echo "KERNEL=$(uname -r)"
    for k in $TUNED_KEYS; do
      printf '%s = %s\n' "$k" "$(sysctl -n "$k" 2>/dev/null)"
    done
    echo "# route: $(ip -4 route show default 2>/dev/null | head -1)"
    echo "# route6: $(default_route 6 2>/dev/null)"
    echo "# qdisc: $(tc qdisc show dev "$iface" 2>/dev/null | head -1)"
  } > "$tmp"; then
    rm -f "$tmp"; die "快照写入失败"
  fi
  want=$(printf '%s\n' $TUNED_KEYS | grep -c .)
  got=$(grep -cE '^[a-z].* = ' "$tmp")
  if [ "$got" -lt "$want" ] 2>/dev/null; then
    rm -f "$tmp"; die "快照不完整 (${got}/${want} 项), 已中止"
  fi
  mv -- "$tmp" "$SNAPSHOT" || { rm -f "$tmp"; die "快照落盘失败"; }
  ok "已建立出厂基线快照: $SNAPSHOT"
}

# ── 路由首包窗口 (initcwnd) 与持久化 ────────────────────────────────────────
# IPv4、IPv6 用同一个值：有哪条默认路由就设哪条。
# 由商家路由通告 (RA) 自动下发的 IPv6 默认路由不改：内核按 RA 刷新它，
# 手动替换后可能出现重复路由或刷新失败，影响 IPv6 连通性。

is_ra_route(){ case " $1 " in *" proto ra "*) return 0 ;; *) return 1 ;; esac; }

# 指定地址族里第一条带 dev 的默认路由 (可限定网卡)
default_route(){
  local fam="$1" want="${2:-}" line d
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    d=$(route_field dev "$line")
    [ -n "$d" ] || continue
    [ -z "$want" ] || [ "$d" = "$want" ] || continue
    printf '%s\n' "$line"
    return 0
  done <<< "$(ip -"$fam" route show default 2>/dev/null)"
  return 1
}

# 路由里的 initcwnd 值 (没有则为空)
route_cwnd(){ awk '{for(i=1;i<NF;i++) if($i=="initcwnd"){print $(i+1); exit}}' <<< "${1:-}"; }

# 去掉 initcwnd/initrwnd/expires 和只用于显示的字段，每行一个参数，可直接回放给 ip route replace
route_clean_tokens(){
  local t skip=0
  local -a args=()
  read -r -a args <<< "$1"
  for t in "${args[@]}"; do
    if [ "$skip" = 1 ]; then skip=0; continue; fi
    case "$t" in
      initcwnd|initrwnd|expires) skip=1 ;;
      linkdown|dead|offload|trap|rt_offload|rt_trap|rt_offload_failed) ;;
      *) printf '%s\n' "$t" ;;
    esac
  done
}

# 路由里的 initcwnd/initrwnd 及其值，每行一个 (用于按快照还原)
route_window_tokens(){
  awk '{for(i=1;i<NF;i++) if($i=="initcwnd"||$i=="initrwnd"){print $i; print $(i+1); i++}}' <<< "${1:-}"
}

# 首包窗口的显示文字
cwnd_desc(){
  local r c
  r=$(default_route "$1") || { echo "无"; return 0; }
  if [ "$1" = 6 ] && is_ra_route "$r"; then echo "10 (RA, 不修改)"; return 0; fi
  c=$(route_cwnd "$r")
  echo "${c:-10 (默认)}"
}

fam_label(){
  case "$1" in
    "4")   echo "IPv4" ;;
    "6")   echo "IPv6" ;;
    "4 6") echo "IPv4 + IPv6" ;;
    *)     echo "$1" ;;
  esac
}

INITCWND_SET=""     # 实际设上的地址族, 如 "4 6"
INITCWND_DEV4=""
INITCWND_DEV6=""
INITCWND_V6_RA=0
route_set_initcwnd(){
  local n="$1" fam route
  local -a clean=()
  INITCWND_SET=""; INITCWND_DEV4=""; INITCWND_DEV6=""; INITCWND_V6_RA=0
  for fam in 4 6; do
    route=$(default_route "$fam") || continue
    if [ "$fam" = 6 ] && is_ra_route "$route"; then INITCWND_V6_RA=1; continue; fi
    mapfile -t clean < <(route_clean_tokens "$route")
    [ "${#clean[@]}" -gt 1 ] || continue
    if ip -"$fam" route replace "${clean[@]}" initcwnd "$n" initrwnd "$n" 2>/dev/null; then
      INITCWND_SET="${INITCWND_SET:+$INITCWND_SET }$fam"
      if [ "$fam" = 4 ]; then INITCWND_DEV4=$(route_field dev "$route"); else INITCWND_DEV6=$(route_field dev "$route"); fi
    fi
  done
  [ -n "$INITCWND_SET" ]
}

# 把某地址族默认路由的首包窗口改回指定值 (不带参数 = 去掉, 回到内核默认 10)
route_restore_windows(){
  local fam="$1" iface="$2"; shift 2
  local -a want=("$@")
  local line rc=0 touched=0 now
  local -a clean=()
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    if [ -n "$iface" ]; then
      case " $line " in *" dev $iface "*) ;; *) continue ;; esac
    fi
    is_ra_route "$line" && continue
    mapfile -t clean < <(route_clean_tokens "$line")
    [ "${#clean[@]}" -gt 1 ] || continue
    touched=1
    ip -"$fam" route replace "${clean[@]}" "${want[@]+"${want[@]}"}" 2>/dev/null || rc=1
  done <<< "$(ip -"$fam" route show default 2>/dev/null)"
  [ "$touched" = 1 ] || return 1
  now=$(ip -"$fam" route show default 2>/dev/null)
  if [ -n "$iface" ]; then
    now=$(printf '%s\n' "$now" | awk -v d="$iface" '{for(i=1;i<NF;i++) if($i=="dev" && $(i+1)==d){print; next}}')
  fi
  if [ "${#want[@]}" = 0 ]; then
    case "$now" in *initcwnd*|*initrwnd*) rc=1 ;; esac
  else
    case "$now" in *"${want[*]}"*) ;; *) rc=1 ;; esac
  fi
  return "$rc"
}

# IPv6 默认路由上如果有 netflow 设的窗口，按给定值还原 (没有 IPv6 或没改过则什么都不做)
route6_restore_if_needed(){
  local r6; r6=$(default_route 6) || return 0
  is_ra_route "$r6" && return 0
  case " $r6 " in
    *" initcwnd "*|*" initrwnd "*) ;;
    *) [ $# -gt 0 ] || return 0 ;;
  esac
  route_restore_windows 6 "$(route_field dev "$r6")" "$@"
}

networkd_manages(){
  [ -n "${1:-}" ] || return 1
  command -v networkctl >/dev/null 2>&1 || return 1
  systemctl is-active -q systemd-networkd 2>/dev/null || return 1
  local st; st=$(networkctl status "$1" 2>/dev/null) || return 1
  grep -Eq 'State: [a-z-]+ \((configured|configuring)' <<< "$st"
}

INITCWND_DROPIN_PATH=""
write_networkd_dropin(){
  local iface="$1" cw="${2:-32}" rw="${3:-32}" ver nf dir route
  ver=$(systemctl --version 2>/dev/null | awk 'NR==1{print $2+0}')
  [ "${ver:-0}" -ge 255 ] 2>/dev/null || return 1
  route=$(ip -4 route show default 2>/dev/null | awk -v d="$iface" '{for(i=1;i<NF;i++) if($i=="dev" && $(i+1)==d){print; exit}}')
  case " $route " in *" proto dhcp "*) ;; *) return 1 ;; esac
  nf=$(networkctl status "$iface" 2>/dev/null) || return 1
  nf=$(awk -F': ' '/Network File:/{print $2; exit}' <<< "$nf")
  case "$nf" in /*.network) ;; *) return 1 ;; esac
  dir="$NETWORKD_DIR/${nf##*/}.d"
  mkdir -p "$dir" 2>/dev/null || return 1
  cat > "$dir/$INITCWND_DROPIN_NAME" <<EOF || return 1
[DHCPv4]
InitialCongestionWindow=$cw
InitialAdvertisedReceiveWindow=$rw
EOF
  INITCWND_DROPIN_PATH="$dir/$INITCWND_DROPIN_NAME"
}

# 开机/网络重连后恢复首包窗口的脚本 (unit 和 networkd-dispatcher 钩子共用)
write_initcwnd_script(){
  local val="$1" fam dev
  mkdir -p "$(dirname "$INITCWND_SCRIPT")" 2>/dev/null || return 1
  {
    printf '#!/bin/sh\n'
    printf '# NetFlow: 恢复默认路由的 initcwnd/initrwnd (RA 下发的 IPv6 路由不改)\n'
    printf '# 用法: %s [--wait 秒]  默认路由还没出现时最多等这么久 (开机时 DHCP 可能比这里晚)\n' "$INITCWND_SCRIPT"
    cat <<'IH'
W=0; [ "${1:-}" = --wait ] && W=${2:-0}
END=$(( $(date +%s) + W ))
apply(){
  while :; do
    R=$(ip -"$1" route show default 2>/dev/null | awk -v d="$2" '{for(i=1;i<NF;i++) if($i=="dev" && $(i+1)==d){print; exit}}')
    [ -n "$R" ] && break
    [ "$(date +%s)" -lt "$END" ] || return 0
    sleep 1
  done
  case " $R " in *" proto ra "*) return 0 ;; esac
  C=$(printf '%s' "$R" | awk '{o="";for(i=1;i<=NF;i++){t=$i;if(t=="initcwnd"||t=="initrwnd"||t=="expires"){i++;continue};if(t~/^(linkdown|dead|offload|trap|rt_offload|rt_trap|rt_offload_failed)$/)continue;o=o" "t};print o}')
  # shellcheck disable=SC2086
  [ -n "$C" ] && ip -"$1" route replace $C initcwnd "$3" initrwnd "$3" 2>/dev/null
  return 0
}
IH
    for fam in $INITCWND_SET; do
      if [ "$fam" = 4 ]; then dev="$INITCWND_DEV4"; else dev="$INITCWND_DEV6"; fi
      printf 'apply %s %s %s\n' "$fam" "$(printf '%q' "$dev")" "$val"
    done
    printf 'exit 0\n'
  } > "$INITCWND_SCRIPT" || return 1
  chmod 755 "$INITCWND_SCRIPT"
}

write_dispatcher_hook(){
  local tmp
  [ -d "$(dirname "$ROUTE_HOOK")" ] || return 1
  tmp=$(mktemp "${ROUTE_HOOK}.XXXXXX" 2>/dev/null) || return 1
  printf '#!/bin/sh\nexec %s\n' "$INITCWND_SCRIPT" > "$tmp" || { rm -f "$tmp"; return 1; }
  chmod 755 "$tmp" && mv -- "$tmp" "$ROUTE_HOOK" || { rm -f "$tmp"; return 1; }
}

dispatcher_running(){
  systemctl is-enabled -q networkd-dispatcher 2>/dev/null || return 1
  systemctl start networkd-dispatcher >/dev/null 2>&1 || true
  systemctl is-active -q networkd-dispatcher 2>/dev/null
}

write_initcwnd_unit(){
  command -v systemctl >/dev/null 2>&1 || return 1
  [ -d "$(dirname "$INITCWND_UNIT")" ] || return 1
  cat > "$INITCWND_UNIT" <<EOF2 || return 1
[Unit]
Description=NetFlow initcwnd/initrwnd on default routes
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$INITCWND_SCRIPT --wait $INITCWND_BOOT_WAIT
TimeoutStartSec=$(( INITCWND_BOOT_WAIT + 30 ))
[Install]
WantedBy=multi-user.target
EOF2
  systemctl daemon-reload >/dev/null 2>&1 || true
  systemctl enable --now netflow-initcwnd.service >/dev/null 2>&1 &&
    systemctl is-enabled -q netflow-initcwnd.service 2>/dev/null
}

# dhcpcd / dhclient 的 hooks 目录 (存在才返回; usrmerge 下 /lib 和 /usr/lib 是同一个, 去重)
dhcp_hook_files(){
  local d seen=""
  for d in /usr/lib/dhcpcd/dhcpcd-hooks /lib/dhcpcd/dhcpcd-hooks; do
    [ -d "$d" ] || continue
    d=$(readlink -f "$d")
    case " $seen " in *" $d "*) continue ;; esac
    seen="$seen $d"; printf '%s\n' "$d/$INITCWND_DHCPCD_HOOK"
  done
  [ -d "${INITCWND_DHCLIENT_HOOK%/*}" ] && printf '%s\n' "$INITCWND_DHCLIENT_HOOK"
  return 0
}

# DHCP 拿到或续租地址后 (默认路由可能被重建, 窗口回到 10) 再设一次; 由 dhcpcd/dhclient 以 sh 方式载入
write_dhcp_hooks(){
  local f n=0
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    cat > "$f" <<EOF2 || continue
# NetFlow: DHCP 拿到/续租地址后重设默认路由的 initcwnd (由 dhcpcd / dhclient 载入)
case "\${reason:-}" in
  BOUND|RENEW|REBIND|REBOOT|STATIC|ROUTERADVERT|BOUND6|RENEW6|REBIND6|REBOOT6|INFORM6)
    [ -x $INITCWND_SCRIPT ] && ( sleep 2; $INITCWND_SCRIPT --wait 10 ) >/dev/null 2>&1 &
    ;;
esac
EOF2
    chmod 644 "$f"; n=$((n + 1))
  done < <(dhcp_hook_files)
  [ "$n" -gt 0 ]
}

remove_initcwnd_persistence(){
  rm -f "$ROUTE_HOOK" "$INITCWND_SCRIPT" "$INITCWND_MARKER" "$INITCWND_VALS" 2>/dev/null || true
  local h
  while IFS= read -r h; do [ -n "$h" ] && rm -f "$h"; done < <(dhcp_hook_files)
  systemctl disable --now netflow-initcwnd.service >/dev/null 2>&1 || true
  rm -f "$INITCWND_UNIT" 2>/dev/null || true
  local f
  for f in "$NETWORKD_DIR"/*.network.d/"$INITCWND_DROPIN_NAME"; do
    [ -e "$f" ] || continue
    rm -f "$f" 2>/dev/null || true
    rmdir "${f%/*}" 2>/dev/null || true
  done
}

# 按 route_set_initcwnd 实际设上的地址族做持久化
INITCWND_VIA=""
persist_initcwnd(){
  local val="${1:-32}" need_script=1 dev
  local -a via=()
  INITCWND_VIA=""
  remove_initcwnd_persistence
  [ -n "$INITCWND_SET" ] || return 1
  mkdir -p "$STATE_DIR" && : > "$INITCWND_MARKER"
  printf 'initcwnd %s initrwnd %s\n' "$val" "$val" > "$INITCWND_VALS"
  # systemd-networkd 用 DHCP 管 IPv4 时，交给它自己的配置 (续租时也不会丢)
  if has_word "$INITCWND_SET" 4 && networkd_manages "$INITCWND_DEV4" &&
     write_networkd_dropin "$INITCWND_DEV4" "$val" "$val"; then
    via+=("systemd-networkd 配置 ($INITCWND_DROPIN_PATH)")
    has_word "$INITCWND_SET" 6 || need_script=0
  fi
  if [ "$need_script" = 1 ]; then
    write_initcwnd_script "$val" || return 1
    dev="${INITCWND_DEV4:-$INITCWND_DEV6}"
    if networkd_manages "$dev" && write_dispatcher_hook && dispatcher_running; then
      via+=("networkd-dispatcher 钩子")
    else
      rm -f "$ROUTE_HOOK"
      if write_initcwnd_unit; then
        via+=("netflow-initcwnd.service (开机自启单元)")
      else
        INITCWND_VIA="${via[*]}"
        return 1
      fi
    fi
  fi
  [ "$need_script" = 1 ] && write_dhcp_hooks && via+=("DHCP 续租钩子")
  INITCWND_VIA=$(printf '%s · ' "${via[@]}"); INITCWND_VIA=${INITCWND_VIA% · }
  return 0
}

# ── TC 队列管理与多队列 (mq) 保护 ───────────────────────────────────────────
qdisc_root_kind(){
  local out; out=$(tc qdisc show dev "$1" 2>/dev/null)
  awk '$1=="qdisc"{for(i=1;i<=NF;i++) if($i=="root"){print $2; exit}}' <<<"$out"
}

qdisc_remove_root(){
  local iface="$1" handle
  tc qdisc del dev "$iface" root 2>/dev/null && return 0
  if [ "$(qdisc_root_kind "$iface")" = mq ]; then
    tc qdisc replace dev "$iface" root handle 1: mq 2>/dev/null || return 1
    tc qdisc del dev "$iface" root 2>/dev/null
    return $?
  fi
  handle=$(tc qdisc show dev "$iface" 2>/dev/null | awk '$1=="qdisc"{for(i=1;i<=NF;i++) if($i=="root"){print $3; exit}}')
  [ "$handle" = "0:" ] && return 0
  return 1
}

qdisc_set_mq_leaves(){
  local iface="$1" kind="$2" out handle major parents p
  out=$(tc qdisc show dev "$iface" 2>/dev/null)
  handle=$(awk '$1=="qdisc" && $2=="mq"{for(i=1;i<=NF;i++) if($i=="root"){print $3; exit}}' <<<"$out")
  major=${handle%:}
  if [ -z "$major" ] || [ "$major" = 0 ]; then
    tc qdisc replace dev "$iface" root handle 1: mq 2>/dev/null || return 1
    out=$(tc qdisc show dev "$iface" 2>/dev/null)
    handle=$(awk '$1=="qdisc" && $2=="mq"{for(i=1;i<=NF;i++) if($i=="root"){print $3; exit}}' <<<"$out")
    major=${handle%:}
  fi
  [ -n "$major" ] || return 1
  parents=$(awk -v m="$major" '$1=="qdisc" && $0 ~ / parent /{
    for(i=1;i<=NF;i++) if($i=="parent"){
      p=$(i+1); if((m=="0" && (p ~ /^:/ || index(p,"0:")==1)) || (m!="0" && index(p,m ":")==1)) print p; break
    }}' <<<"$out")
  [ -n "$parents" ] || return 1
  for p in $parents; do
    tc qdisc replace dev "$iface" parent "$p" "$kind" 2>/dev/null || return 1
  done
}

qdisc_is_fq(){
  local out root handle major
  out=$(tc qdisc show dev "$1" 2>/dev/null)
  root=$(awk '$1=="qdisc"{for(i=1;i<=NF;i++) if($i=="root"){print $2; exit}}' <<<"$out")
  [ "$root" = fq ] && return 0
  [ "$root" = mq ] || return 1
  handle=$(awk '$1=="qdisc" && $2=="mq"{for(i=1;i<=NF;i++) if($i=="root"){print $3; exit}}' <<<"$out")
  major=${handle%:}
  [ -n "$major" ] || return 1
  awk -v m="$major" 'BEGIN{leaves=0; bad=0}
    $1=="qdisc" && $0 ~ / parent /{
      for(i=1;i<=NF;i++) if($i=="parent"){
        p=$(i+1)
        if((m=="0" && (p ~ /^:/ || index(p,"0:")==1)) || (m!="0" && index(p,m ":")==1)){
          leaves++; if($2!="fq") bad=1
        }
        break
      }
    }
    END{exit !(leaves>0 && bad==0)}' <<<"$out"
}

qdisc_set_fq(){
  local iface="$1" kind
  kind=$(qdisc_root_kind "$iface")
  case "$kind" in
    mq) qdisc_set_mq_leaves "$iface" fq || return 1 ;;
    fq) : ;;
    ""|noqueue) tc qdisc add dev "$iface" root fq 2>/dev/null || return 1 ;;
    *) qdisc_remove_root "$iface" || return 1
       kind=$(qdisc_root_kind "$iface")
       case "$kind" in
         mq) qdisc_set_mq_leaves "$iface" fq || return 1 ;;
         fq) : ;;
         *)  tc qdisc replace dev "$iface" root fq 2>/dev/null || return 1 ;;
       esac ;;
  esac
  qdisc_is_fq "$iface"
}

write_qdisc(){
  local rate="$1" iface="$2"
  mkdir -p "$(dirname "$QDISC_SCRIPT")"
  cat > "$QDISC_SCRIPT" <<EOF
#!/bin/bash
IF=\${NETFLOW_IF:-}
[ -n "\$IF" ] || IF=\$(ip -o -4 route show default 2>/dev/null | head -1 | awk '{for(i=1;i<NF;i++) if(\$i=="dev"){print \$(i+1); exit}}')
[ -n "\$IF" ] || IF=${iface}
RATE=\${1:-${rate}}
BURST=\$(awk -v r="\$RATE" 'BEGIN{v=r*500; if(v<32768)v=32768; printf "%d",v}')

if ! tc qdisc del dev \$IF root 2>/dev/null; then
  case "\$(tc qdisc show dev \$IF 2>/dev/null | head -1)" in
    *" mq "*) tc qdisc replace dev \$IF root handle 1: mq 2>/dev/null && tc qdisc del dev \$IF root 2>/dev/null ;;
  esac
fi

tc qdisc replace dev \$IF root handle 1: htb default 10 || exit 1
tc class replace dev \$IF parent 1: classid 1:10 htb rate \${RATE}mbit ceil \${RATE}mbit burst \${BURST} cburst \${BURST} quantum 1514 || exit 1
tc qdisc replace dev \$IF parent 1:10 handle 10: fq limit 40960 flow_limit 8192 maxrate \${RATE}mbit || exit 1
EOF
  chmod 755 "$QDISC_SCRIPT"
  cat > "$QDISC_UNIT" <<EOF
[Unit]
Description=NetFlow Egress Shaper (${rate} Mbps)
After=network-online.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$QDISC_SCRIPT $rate
[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload >/dev/null 2>&1
  systemctl enable --now netflow-qdisc.service >/dev/null 2>&1
}

# ── 功能 2: 查看状态与出厂基线对比 ──────────────────────────────────────────
show_status(){
  local iface ram; iface=$(detect_iface); ram=$(detect_ram_mb)
  local cc def_q act_q shaper rmem_max rmem_def tmem backlog svc_state
  cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "?")
  def_q=$(sysctl -n net.core.default_qdisc 2>/dev/null || echo "?")
  act_q=$(qdisc_root_kind "$iface"); [ -n "$act_q" ] || act_q="none"
  shaper=$(tc_rate_mbit "$(tc class show dev "$iface" 2>/dev/null)") || shaper=""
  rmem_max=$(sysctl -n net.core.rmem_max 2>/dev/null || echo 0)
  rmem_def=$(sysctl -n net.core.rmem_default 2>/dev/null || echo 0)
  tmem=$(sysctl -n net.ipv4.tcp_mem 2>/dev/null | awk '{printf "%.0fM / %.0fM / %.0fM", $1*4/1024,$2*4/1024,$3*4/1024}')
  backlog=$(sysctl -n net.core.netdev_max_backlog 2>/dev/null || echo "?")
  svc_state=$(systemctl is-enabled netflow-qdisc.service 2>/dev/null || echo "未安装")

  local orig_cc="" orig_rmem="" orig_tmem="" orig_backlog=""
  if [ -f "$SNAPSHOT" ]; then
    orig_cc=$(snap_val "net.ipv4.tcp_congestion_control")
    local _orm; _orm=$(snap_val "net.core.rmem_max")
    [ -n "$_orm" ] && orig_rmem=$(human_bytes "$_orm")
    local _otm; _otm=$(snap_val "net.ipv4.tcp_mem")
    [ -n "$_otm" ] && orig_tmem=$(echo "$_otm" | awk '{printf "%.0fM / %.0fM / %.0fM", $1*4/1024,$2*4/1024,$3*4/1024}')
    orig_backlog=$(snap_val "net.core.netdev_max_backlog")
  fi

  local target_bw="" buf_note=""
  if [ -f "$SYSCTL_FILE" ]; then
    target_bw=$(sed -n 's/^# Target=\([0-9]*\)Mbps.*/\1/p' "$SYSCTL_FILE" 2>/dev/null || echo "")
    if [ -n "$target_bw" ]; then
      local _bdp; _bdp=$(calc_bdp "$target_bw" "$FIXED_RTT")
      buf_note=" · $(buf_max_reason "$_bdp" "$ram" "$rmem_max")"
    fi
  fi

  echo
  printf "  %s当前参数与出厂对比%s\n" "$bold" "$plain"
  rule
  kv "内核版本"      "$(uname -r)"
  kv "拥塞控制"      "${cc}${orig_cc:+  ${dim}(出厂: ${orig_cc})${plain}}"
  kv "队列调度"      "当前 ${act_q} / 默认 ${def_q}"
  if [ -n "$shaper" ]; then
    local burst_kb; burst_kb=$(awk -v r="$shaper" 'BEGIN{v=r*500; if(v<32768)v=32768; printf "%.0f KB", v/1024}')
    kv "端口限速"    "${green}${shaper} Mbps${plain}  ${dim}(HTB burst ${burst_kb} · 服务 ${svc_state})${plain}"
  else
    if [ -n "$target_bw" ] && [ "$target_bw" -ge "$SHAPE_MAX_BW" ] 2>/dev/null; then
      kv "端口限速"  "${green}无限制 · 纯 fq 满速释放${plain}  ${dim}(按 ${target_bw} Mbps 调优)${plain}"
    else
      kv "端口限速"  "未启用"
    fi
  fi
  kv "最大缓冲区"    "$(human_bytes "$rmem_max")  ${dim}(默认 $(human_bytes "$rmem_def")${buf_note}${orig_rmem:+ · 出厂: ${orig_rmem}})${plain}"
  kv "全局 TCP 内存" "${tmem}  ${dim}(RAM 1/16, 1/8, 1/4${orig_tmem:+ · 出厂: ${orig_tmem}})${plain}"
  kv "网卡队列上限"  "${backlog}${orig_backlog:+  ${dim}(出厂: ${orig_backlog})${plain}}"
  kv "首包窗口"      "IPv4 $(cwnd_desc 4) · IPv6 $(cwnd_desc 6)"
  kv "出厂快照"      "$([ -f "$SNAPSHOT" ] && echo "${green}已锁定${plain} ${dim}($SNAPSHOT)${plain}" || echo "${yellow}尚未生成 (首次调优时自动建立)${plain}")"

  echo
  printf "  %s系统健康度 (Health)%s\n" "$bold" "$plain"
  rule
  local snmp rt drops oom_cnt
  snmp=$(awk '/^Tcp: [0-9]/{print $12, $13}' /proc/net/snmp 2>/dev/null || echo "")
  rt=$(echo "$snmp" | awk '{if($1>0) printf "%.3f%%", $2*100/$1; else print "n/a"}')
  drops=$(tc -s class show dev "$iface" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i~/^dropped$/){gsub(/[^0-9]/,"",$(i+1)); print $(i+1); exit}}')
  oom_cnt=$(journalctl --since '-1 hour' 2>/dev/null | grep -c 'oom-kill' || true)

  kv "累计重传率"    "${rt}  ${dim}(开机至今累计)${plain}"
  kv "限速队列丢包"  "${drops:-0}"
  kv "物理内存"      "$(free -m | awk '/Mem:/{printf "已用 %s MB / 可用 %s MB / 共 %s MB", $3, $7, $2}')"
  kv "虚拟内存 Swap" "$(free -m | awk '/Swap:/{if($2==0) print "未开启"; else printf "已用 %s MB / 共 %s MB", $3, $2}')"
  kv "近 1 小时 OOM" "${oom_cnt:-0} 次"
  rule
}

# ── 功能 4: 生效检查 (netflow check) ────────────────────────────────────────
# 逐项对比"应该是什么"和"实际是什么"。全部正常返回 0，有问题返回 1，便于自动化调用。
CHECK_BAD=0
chk(){
  if [ "$1" = ok ]; then
    kv "$2" "${green}✓${plain} $3"
  else
    kv "$2" "${yellow}!${plain} $3"
    CHECK_BAD=$(( CHECK_BAD + 1 ))
  fi
}

run_check(){
  local iface target line k want have n_all=0 n_ok=0
  local -a miss=()
  CHECK_BAD=0
  iface=$(detect_iface)

  echo
  if [ ! -f "$SYSCTL_FILE" ]; then
    warn "还没有调优 (找不到 $SYSCTL_FILE)，先在菜单「TCP 调优」里设定带宽"
    return 1
  fi
  printf "  %s生效检查%s  %s%s · %s%s\n" "$bold" "$plain" "$dim" "$(uname -r)" "${iface:-?}" "$plain"
  rule
  target=$(sed -n 's/^# Target=\([0-9]*\)Mbps.*/\1/p' "$SYSCTL_FILE" 2>/dev/null)

  # 1. 配置文件里的每一项和内核实际值逐项比对
  while IFS= read -r line; do
    case "$line" in \#*|'') continue ;; *=*) ;; *) continue ;; esac
    k=$(printf '%s' "${line%%=*}" | tr -d ' \t')
    want=$(printf '%s' "${line#*=}" | xargs)
    have=$(sysctl -n "$k" 2>/dev/null | xargs)
    n_all=$(( n_all + 1 ))
    if [ "$want" = "$have" ]; then n_ok=$(( n_ok + 1 )); else miss+=("$k: 应为 ${want}，实际 ${have:-读不到}"); fi
  done < "$SYSCTL_FILE"
  if [ "${#miss[@]}" = 0 ]; then
    chk ok "内核参数" "${n_ok}/${n_all} 项与配置一致"
  else
    chk bad "内核参数" "${n_ok}/${n_all} 项一致，以下不一致:"
    for line in "${miss[@]}"; do printf "    %s· %s%s\n" "$dim" "$line" "$plain"; done
  fi
  have=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
  if [ "$have" = bbr ]; then chk ok "拥塞控制" "bbr (原版)"; else chk bad "拥塞控制" "${have:-?} (不是 bbr)"; fi

  # 2. 网卡队列与限速
  if [ -z "$iface" ]; then
    chk bad "网卡队列" "找不到默认路由网卡"
  elif [ -n "$target" ] && [ "$target" -lt "$SHAPE_MAX_BW" ] 2>/dev/null; then
    local rate svc
    rate=$(tc_rate_mbit "$(tc class show dev "$iface" 2>/dev/null)") || rate=""
    svc=$(systemctl is-enabled netflow-qdisc.service 2>/dev/null || echo "未安装")
    if [ -n "$rate" ] && awk -v a="$rate" -v r="$target" 'BEGIN{exit !(a > r*0.99 && a < r*1.01)}'; then
      chk ok "端口限速" "HTB ${rate} Mbps + fq (按 ${target} Mbps 调优)"
    else
      chk bad "端口限速" "应为 ${target} Mbps，实际 ${rate:-未限速}"
    fi
    if [ "$svc" = enabled ]; then chk ok "限速开机恢复" "netflow-qdisc.service 已启用"
    else chk bad "限速开机恢复" "netflow-qdisc.service ${svc}，重启后限速会丢"; fi
  else
    if qdisc_is_fq "$iface"; then
      chk ok "端口限速" "不限速，fq 队列 (按 ${target:-?} Mbps 调优)"
    else
      chk bad "网卡队列" "应为 fq，实际 $(qdisc_root_kind "$iface")"
    fi
  fi

  # 3. 首包窗口：带宽 >100 时应为 32，否则保持默认
  local fam r cw expect label
  for fam in 4 6; do
    label="首包窗口 IPv${fam}"
    r=$(default_route "$fam") || { kv "$label" "${dim}没有 IPv${fam} 默认路由${plain}"; continue; }
    if [ "$fam" = 6 ] && is_ra_route "$r"; then
      kv "$label" "${dim}RA 自动下发的路由，按设计不修改 (默认 10)${plain}"
      continue
    fi
    cw=$(route_cwnd "$r")
    if [ -n "$target" ] && [ "$target" -gt 100 ] 2>/dev/null; then expect=32; else expect=""; fi
    if [ "${cw:-}" = "$expect" ]; then
      chk ok "$label" "${cw:-10 (默认)}"
    else
      chk bad "$label" "应为 ${expect:-10 (默认)}，实际 ${cw:-10 (默认)}"
    fi
  done
  if [ -n "$target" ] && [ "$target" -gt 100 ] 2>/dev/null; then
    local keep="" old=0 h
    if systemctl is-enabled -q netflow-initcwnd.service 2>/dev/null; then
      keep="netflow-initcwnd.service"
      # v2.0 及以前的单元不等默认路由: 开机时 DHCP 比它晚就会丢
      grep -q -- '--wait' "$INITCWND_UNIT" 2>/dev/null || old=1
    elif [ -x "$ROUTE_HOOK" ]; then keep="networkd-dispatcher 钩子"
    elif compgen -G "$NETWORKD_DIR/*.network.d/$INITCWND_DROPIN_NAME" >/dev/null; then keep="systemd-networkd 配置"
    fi
    while IFS= read -r h; do [ -f "$h" ] && { keep="${keep:+$keep + }DHCP 续租钩子"; break; }; done < <(dhcp_hook_files)
    if [ "$old" = 1 ]; then chk bad "窗口开机恢复" "旧版服务不等 DHCP，重启后可能丢；重新调优一次即可升级"
    elif [ -n "$keep" ]; then chk ok "窗口开机恢复" "$keep"
    else chk bad "窗口开机恢复" "没有，重启后首包窗口会恢复默认"; fi
  fi

  rule
  if [ "$CHECK_BAD" = 0 ]; then
    ok "全部生效"
    return 0
  fi
  warn "${CHECK_BAD} 项没有生效。重新运行 netflow ${target:-<带宽>} 一般就能修复"
  return 1
}

# ── 功能 1: 设定带宽与优化 (完整保留原版 tcpfit 核心诊断打印) ───────────────
apply_tuning(){
  take_lock
  local input_bw; input_bw=$(strip_zeros "$1")
  local iface ram
  iface=$(detect_iface); [ -n "$iface" ] || die "未检测到默认路由网卡"
  ram=$(detect_ram_mb)

  echo
  take_snapshot

  local bdp buf_max buf_def tcp_mem bdp_mb reason_str tmem_str
  bdp=$(calc_bdp "$input_bw" "$FIXED_RTT")
  buf_max=$(calc_buf_max "$bdp" "$ram")
  buf_def=$(calc_buf_default "$FIXED_ROLE" "$bdp")
  tcp_mem=$(calc_tcp_mem "$ram")
  bdp_mb=$(awk -v v="$bdp" 'BEGIN{printf "%.1f MB", v/1048576}')
  reason_str=$(buf_max_reason "$bdp" "$ram" "$buf_max")
  tmem_str=$(echo "$tcp_mem" | awk '{printf "%.0fM / %.0fM / %.0fM", $1*4/1024, $2*4/1024, $3*4/1024}')

  # 原版推导过程展示
  info "参数推导基准: 带宽 ${input_bw} Mbps / 延迟 ${FIXED_RTT} ms / 内存 ${ram} MB / 角色 ${FIXED_ROLE}"
  printf "    %s· 理论 BDP      : %s%s\n" "$dim" "$bdp_mb" "$plain"
  printf "    %s· 最大缓冲区    : %s (%s)%s\n" "$dim" "$(human_bytes "$buf_max")" "$reason_str" "$plain"
  printf "    %s· 全局 TCP 内存 : %s (物理内存的 1/16, 1/8, 1/4)%s\n" "$dim" "$tmem_str" "$plain"

  local cc avail_cc
  cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "")
  if [[ "$cc" != bbr* ]]; then
    modprobe tcp_bbr 2>/dev/null || true
    avail_cc=$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || echo "")
    if has_word "$avail_cc" bbr; then
      cc="bbr"
      mkdir -p "$(dirname "$BBR_MODULE_FILE")" 2>/dev/null || true
      echo tcp_bbr > "$BBR_MODULE_FILE" 2>/dev/null || true
    else
      warn "当前内核不支持 BBR，回退使用 cubic (跨国吞吐增益将显著受限)"
      cc="cubic"
    fi
  fi

  # 内核 6.6 起 tcp_adv_win_scale 已不再生效 (改为按实际开销计算)，不再写入
  local adv_line="net.ipv4.tcp_adv_win_scale = 1"
  kernel_ge 6 6 && adv_line="# net.ipv4.tcp_adv_win_scale: 内核 6.6+ 已不再使用，跳过"

  local _sc_tmp
  _sc_tmp=$(mktemp "${SYSCTL_FILE}.XXXXXX" 2>/dev/null) || die "无法创建临时配置文件"
  if ! cat > "$_sc_tmp" <<EOF
# Generated by NetFlow v$VERSION ($(date -u +%FT%TZ))
# Target=${input_bw}Mbps RTT=${FIXED_RTT}ms RAM=${ram}MB

net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = $cc

net.core.rmem_max = $buf_max
net.core.wmem_max = $buf_max
net.core.rmem_default = $buf_def
net.core.wmem_default = $buf_def
net.ipv4.tcp_rmem = 4096 $buf_def $buf_max
net.ipv4.tcp_wmem = 4096 $buf_def $buf_max
net.ipv4.tcp_mem = $tcp_mem

net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_moderate_rcvbuf = 1
$adv_line

net.core.netdev_max_backlog = 16384
net.core.netdev_budget = 600
net.core.optmem_max = 65536
net.core.somaxconn = 8192
net.ipv4.tcp_max_syn_backlog = 8192

net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_no_metrics_save = 0
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_sack = 1
net.ipv4.tcp_dsack = 1
net.ipv4.tcp_timestamps = 1
net.ipv4.tcp_fastopen = 3

net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_keepalive_time = 600
net.ipv4.ip_local_port_range = 1024 65535
# netflow-end
EOF
  then
    rm -f "$_sc_tmp"
    die "写入 $SYSCTL_FILE 失败 (磁盘已满或配额限制)"
  fi

  if [ "$(tail -n 1 "$_sc_tmp" 2>/dev/null)" != "# netflow-end" ]; then
    rm -f "$_sc_tmp"
    die "配置文件写入被截断，已中止"
  fi
  chmod 644 "$_sc_tmp" && mv -- "$_sc_tmp" "$SYSCTL_FILE" || {
    rm -f "$_sc_tmp"; die "配置文件落盘失败"
  }

  # 原版内核参数逐项校验：仅在遇到不支持的参数时打印警告并自动注释
  local _bad=0 _line _k _v _path
  while IFS= read -r _line; do
    case "$_line" in \#*|'') continue ;; *=*) ;; *) continue ;; esac
    _k=$(printf '%s' "${_line%%=*}" | tr -d ' \t')
    _v=$(printf '%s' "${_line#*=}" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
    [ -n "$_k" ] || continue
    _path="/proc/sys/$(printf '%s' "$_k" | tr '.' '/')"
    if [ ! -e "$_path" ] || ! sysctl -qw "$_k=$_v" 2>/dev/null; then
      sed -i "s%^[[:space:]]*${_k}[[:space:]]*=%# 本内核不支持, 自动注释: ${_k} =%" "$SYSCTL_FILE"
      warn "  内核不接受 ${_k} = ${_v} —— 已在配置中自动注释跳过"
      _bad=$(( _bad + 1 ))
    fi
  done < "$SYSCTL_FILE"

  if [ "$(tail -n 1 "$SYSCTL_FILE" 2>/dev/null)" != "# netflow-end" ]; then
    die "配置文件 $SYSCTL_FILE 校验不完整，调优中止"
  fi

  # v1.8 曾写入 vm.min_free_kbytes / fs.file-max，v1.9 起不再管理：按出厂快照改回
  local _lk _lv
  for _lk in vm.min_free_kbytes fs.file-max; do
    _lv=$(snap_val "$_lk" 2>/dev/null) || continue
    [ -n "$_lv" ] || continue
    [ "$(sysctl -n "$_lk" 2>/dev/null)" = "$_lv" ] || sysctl -qw "$_lk=$_lv" 2>/dev/null || true
  done

  if [ "$_bad" -gt 0 ]; then
    ok "内核参数已应用: $SYSCTL_FILE (${_bad} 项被本内核拒绝已注释，不影响其余调优)"
  else
    ok "内核参数已全部应用: $SYSCTL_FILE"
  fi

  # 首包窗口 (initcwnd)：IPv4、IPv6 有哪条默认路由就设哪条，同一个值
  if [ "$input_bw" -gt 100 ]; then
    if route_set_initcwnd 32; then
      ok "已开启首包加速窗口 (initcwnd / initrwnd = 32 · $(fam_label "$INITCWND_SET"))"
      [ "$INITCWND_V6_RA" = 1 ] && info "IPv6 默认路由由商家路由通告 (RA) 自动下发，为免影响 IPv6 连通性不做修改"
      if persist_initcwnd 32; then
        info "initcwnd 开机持久化: ${INITCWND_VIA}"
      else
        warn "initcwnd 仅在本次生效，重启后会丢失 —— 本机没有可用的持久化入口"
        printf "    %s注意: sysctl (BBR/缓冲区) 和端口限速是持久的，仅路由首包窗口这一项重启后恢复默认。%s\n" "$dim" "$plain"
      fi
    else
      remove_initcwnd_persistence
      if [ "$INITCWND_V6_RA" = 1 ] && ! default_route 4 >/dev/null; then
        info "initcwnd 保持默认: 本机只有 RA 自动下发的 IPv6 默认路由，为免影响 IPv6 连通性不做修改"
      elif ! default_route 4 >/dev/null && ! default_route 6 >/dev/null; then
        warn "initcwnd 未设置: 主路由表里没有默认路由 (可能使用了策略路由或双 /1 路由)"
      else
        warn "initcwnd 未生效: 当前虚拟化架构不支持修改路由窗口"
      fi
    fi
  else
    remove_initcwnd_persistence
    route_restore_windows 4 "$(route_field dev "$(default_route 4)")" 2>/dev/null || true
    route6_restore_if_needed 2>/dev/null || true
    info "小带宽保护 (<=100 Mbps): 保持内核默认首包窗口 (10)，防止首轮突发打穿小水管"
  fi
  # 方案 B 智能分流：>= 1000 Mbps 自动切换纯 fq 释放多队列极限；< 1000 Mbps 启用 HTB 精准限速
  if [ "$input_bw" -ge "$SHAPE_MAX_BW" ]; then
    systemctl disable --now netflow-qdisc.service >/dev/null 2>&1 || true
    rm -f "$QDISC_UNIT" "$QDISC_SCRIPT"
    systemctl daemon-reload >/dev/null 2>&1 || true
    if qdisc_set_fq "$iface"; then
      ok "大带宽模式 (>=${SHAPE_MAX_BW} Mbps): 已移除 HTB 上限并挂载纯 fq 队列释放物理满速"
    else
      warn "已移除 HTB 限速服务，但无法在 ${iface} 上挂载 fq 队列"
    fi
  else
    write_qdisc "$input_bw" "$iface"
    systemctl restart netflow-qdisc.service 2>/dev/null || "$QDISC_SCRIPT" "$input_bw"
    local applied
    applied=$(tc_rate_mbit "$(tc class show dev "$iface" 2>/dev/null)") || applied=""
    if [ -n "$applied" ] && awk -v a="$applied" -v r="$input_bw" 'BEGIN{exit !(a > r*0.99 && a < r*1.01)}' 2>/dev/null; then
      ok "已锁定端口速率上限: HTB ${applied} Mbps + fq leaf pacing (网卡 ${iface})"
    else
      warn "端口限速在 ${iface} 上未生效 —— 请检查: tc qdisc show dev ${iface}"
    fi
    if systemctl is-enabled netflow-qdisc.service >/dev/null 2>&1; then
      ok "netflow-qdisc.service 开机自启已启用 (重启后持久生效)"
    else
      warn "netflow-qdisc.service 未能启用 —— 端口限速在重启后会丢失"
    fi
  fi

  show_status
}

# ── 功能 3: 还原出厂设置 (含快照安全销毁闭环) ───────────────────────────────
rollback_origin(){
  take_lock
  local quiet="${1:-0}"
  local iface failed=0; iface=$(detect_iface)
  echo
  rm -f "$SYSCTL_FILE" "$BBR_MODULE_FILE" || failed=1
  remove_initcwnd_persistence
  systemctl disable --now netflow-qdisc.service >/dev/null 2>&1 || true
  rm -f "$QDISC_UNIT" "$QDISC_SCRIPT" || failed=1
  systemctl daemon-reload >/dev/null 2>&1 || true

  if [ -f "$SNAPSHOT" ]; then
    local k v route route6
    local -a snap_win=()
    while IFS='=' read -r k v; do
      k=$(echo "$k" | xargs); v=$(echo "$v" | xargs)
      [ -n "$k" ] && [ -n "$v" ] || continue
      if ! sysctl -qw "$k=$v" 2>/dev/null; then
        warn "参数还原失败: $k"
        failed=1
      fi
    done < <(grep -E '^(net|vm|fs)\.' "$SNAPSHOT")

    route=$(awk '/^# route: /{sub(/^# route: /, ""); print; exit}' "$SNAPSHOT")
    if [ -n "$route" ]; then
      mapfile -t snap_win < <(route_window_tokens "$route")
      if ! route_restore_windows 4 "$(route_field dev "$route")" "${snap_win[@]+"${snap_win[@]}"}" 2>/dev/null; then
        warn "IPv4 默认路由窗口未完全还原"
        failed=1
      fi
    fi
    # IPv6: v1.9 之前的快照没有这一行，按内核默认 (去掉窗口) 还原
    route6=$(awk '/^# route6: /{sub(/^# route6: /, ""); print; exit}' "$SNAPSHOT")
    snap_win=()
    [ -n "$route6" ] && mapfile -t snap_win < <(route_window_tokens "$route6")
    if ! route6_restore_if_needed "${snap_win[@]+"${snap_win[@]}"}" 2>/dev/null; then
      warn "IPv6 默认路由窗口未完全还原"
      failed=1
    fi
    if [ "$failed" = 0 ]; then
      rm -f "$SNAPSHOT" 2>/dev/null || true
      ok "已按出厂基线还原全部参数，并重置基线快照"
    else
      warn "部分参数还原异常，已保留出厂快照 ($SNAPSHOT) 供重试"
    fi
  else
    sysctl --system >/dev/null 2>&1 || true
    route_restore_windows 4 "$iface" 2>/dev/null || true
    route6_restore_if_needed 2>/dev/null || true
    warn "未找到出厂快照, 已移除调优文件并重载系统默认值"
  fi

  qdisc_remove_root "$iface" 2>/dev/null || true
  if [ "$(qdisc_root_kind "$iface")" = mq ]; then
    local def_qdisc
    def_qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null || echo "fq_codel")
    qdisc_set_mq_leaves "$iface" "$def_qdisc" 2>/dev/null || true
  fi
  ok "已移除端口流控队列，恢复出厂状态"
  [ "$quiet" = 1 ] || show_status
}


# ── 系统升级 + 常用工具 ─────────────────────────────────────────────────────────────
mod_base(){
  need_apt; step "基础工具"
  apt-get update -q || die "apt-get update 失败"
  apt-get -y -q -o Dpkg::Options::=--force-confold upgrade || warn "系统升级有报错, 继续"
  # shellcheck disable=SC2086
  apt-get -y -q install $BASE_PKGS || die "常用工具安装失败"
  ok "系统已更新, 常用工具已装好"
}

# ── ZRAM ────────────────────────────────────────────────────────────────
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
# 由 netflow 生成: 内存一半, 最多 4G
ALGO=$algo
SIZE=$size
PRIORITY=100
CONF

  # swappiness=1: 尽量不换页, 只在真正吃紧时才用 ZRAM
  # page-cluster=0: ZRAM 在内存里, 不需要磁盘式的成批预读, 一次只读一页延迟更低
  cat > "$ZRAM_SYSCTL" <<CONF
vm.swappiness = 1
vm.page-cluster = 0
CONF
  rm -f /etc/sysctl.d/99-swappiness.conf /etc/sysctl.d/99-vkit-swappiness.conf   # 旧的同类设置, 合并到上面这个文件
  grep -qsE '^[[:space:]]*vm\.(swappiness|page-cluster)' /etc/sysctl.conf &&
    warn "/etc/sysctl.conf 里也写了 swappiness/page-cluster, 可能和这里冲突, 建议删掉那几行"
  sysctl -q -p "$ZRAM_SYSCTL" || true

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


# ── Docker 安装 ──────────────────────────────────────────────────────────────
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

# ── 系统更新 ────────────────────────────────────────────────────────────
# 参数都可以用同名环境变量覆盖, 例如: DISK_RATIO=60 PULL_FIRST="node" netflow update --lowdisk
UPD_LOG=/var/log/netflow-update.log
UPD_STATE=$STATE_DIR/update-state              # 小盘模式记录: 项目|目录|配置文件|镜像|digest|大小MB
UPD_ENV=$STATE_DIR/update.env                  # 小盘模式参数, 重启后续跑时读回
UPD_UNIT=/etc/systemd/system/netflow-update.service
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
  need_apt; mkdir -p "$STATE_DIR"
  [ "$lowdisk" = 1 ] && { lowdisk_start "$dry"; return; }
  step "系统更新 (普通模式)"
  local free; free=$(free_mb)
  if [ "$free" -lt "$LOWDISK_WARN_MB" ]; then
    warn "根分区只剩 ${free} MB, 普通模式可能把盘写满; 小盘机建议改用「小盘模式」"
    [ "$dry" = 1 ] || { yes_no "  仍用普通模式继续?" || die "已取消"; }
  fi
  if [ "$dry" = 1 ]; then
    info "dry-run: 用现有软件列表估算 (没有 apt update)"
    info "可升级 $(apt-get -s "${APT_O[@]}" full-upgrade 2>/dev/null | grep -c '^Inst') 个包, 根分区可用 ${free} MB"
    grub_check dry
    info "会执行: apt update → full-upgrade → autoremove --purge → clean → 日志只留 100M; 不动 Docker 镜像"
    return 0
  fi
  local before; before=$(docker ps --format '{{.Names}}' 2>/dev/null | sort)
  ulog "===== 普通模式开始, 可用 ${free} MB"
  grub_check
  apt-get "${APT_O[@]}" update -q || die "apt update 失败"
  apt-get "${APT_O[@]}" -y -q full-upgrade || die "full-upgrade 失败, 看上面的报错"
  apt-get "${APT_O[@]}" -y -q autoremove --purge
  apt-get -q clean
  command -v journalctl >/dev/null 2>&1 && journalctl --vacuum-size=100M >/dev/null 2>&1
  ulog "升级完成, 可用 $(free_mb) MB"
  if [ ! -f /var/run/reboot-required ]; then ok "系统已是最新, 不需要重启"; return 0; fi
  warn "需要重启: $(tr '\n' ' ' </var/run/reboot-required.pkgs 2>/dev/null)"
  [ "$reboot" = 1 ] || { info "确认后手动重启"; return 0; }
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
  [ -x "$SELF_PATH" ] || die "$SELF_PATH 不存在, 先运行一次 netflow 让它装好自己"
  info "参数: LOWDISK_MIN_MB=$LOWDISK_MIN_MB PULL_MARGIN_MB=$PULL_MARGIN_MB DISK_RATIO=$DISK_RATIO PULL_FIRST=${PULL_FIRST:-无}"
  if [ "$dry" = 1 ]; then
    local free total=0 p d i g s UPD_STATE=$STATE_DIR/update-state.dry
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
    info "真跑会在后台运行, SSH 断开不影响; 日志 $UPD_LOG"
    return 0
  fi
  systemctl is-active -q netflow-update-run 2>/dev/null && die "已经有一次小盘更新在跑: tail -f $UPD_LOG"
  printf 'LOWDISK_MIN_MB=%q\nPULL_MARGIN_MB=%q\nDISK_RATIO=%q\nPULL_FIRST=%q\n' \
    "$LOWDISK_MIN_MB" "$PULL_MARGIN_MB" "$DISK_RATIO" "$PULL_FIRST" >"$UPD_ENV"
  systemd-run --unit=netflow-update-run --collect --no-block "$SELF_PATH" _lowdisk phase1 >/dev/null 2>&1 ||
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
  [ -n "$(dpkg --audit 2>/dev/null)" ] && { ulog "有没装完的包, 先 dpkg --configure -a"; dpkg --configure -a >/dev/null 2>&1; }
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
    printf '[Unit]\nDescription=netflow update: continue after reboot\nAfter=network-online.target docker.service\nWants=network-online.target\n[Service]\nType=oneshot\nExecStart=%s _lowdisk phase2\n[Install]\nWantedBy=multi-user.target\n' "$SELF_PATH" >"$UPD_UNIT"
    systemctl daemon-reload && systemctl enable -q netflow-update.service
    ulog "需要重启, 开机后自动续跑"; sync; systemctl reboot
  else
    lowdisk_phase2
  fi
}

lowdisk_phase2(){
  trap 'lowdisk_bring_up kernels; systemctl disable -q netflow-update.service 2>/dev/null; rm -f "$UPD_UNIT"; systemctl daemon-reload; rm -f "$UPD_ENV"' EXIT
  ulog "===== 阶段 2, 内核 $(uname -r)"
  local i; for i in 1 2 3 4 5 6; do docker info >/dev/null 2>&1 && break; sleep 10; done
}

lowdisk_internal(){   # 由 systemd 调用: netflow _lowdisk phase1|phase2|bring_up
  UPD_BG=1; exec >>"$UPD_LOG" 2>&1
  # shellcheck disable=SC1090
  [ -f "$UPD_ENV" ] && . "$UPD_ENV"
  case "${1:-}" in
    phase1) lowdisk_phase1 ;; phase2) lowdisk_phase2 ;; bring_up) lowdisk_bring_up ;;
    *) ulog "不认识的阶段: ${1:-}"; exit 1 ;;
  esac
}

# ── Docker 项目更新 / 回滚 ──────────────────────────────────────────────────
# 记录格式: 项目|目录|配置文件|服务|容器名|镜像|digest
mod_docker_update(){
  local dry=0 low=0 a
  for a in "$@"; do case "$a" in --dry-run) dry=1 ;; --lowdisk) low=1 ;; *) die "docker-update 不认识的参数: $a (可用: --lowdisk --dry-run)" ;; esac; done
  command -v docker >/dev/null 2>&1 || die "没装 Docker"
  [ "$low" = 1 ] && { dockerlow_start "$dry"; return; }
  step "Docker 项目更新$([ "$dry" = 1 ] && echo ' (dry-run, 只看不动)')"
  mkdir -p "$STATE_DIR"
  local rows; rows=$(running_compose | awk -F'|' '$1!=""')
  [ -n "$rows" ] || { info "没有在跑的 compose 项目"; return 0; }
  local other; other=$(docker ps --format '{{.Label "com.docker.compose.project"}}|{{.Names}}' | awk -F'|' '$1==""{printf "%s ", $2}')
  [ -n "${other// /}" ] && info "不是 compose 启动的容器不处理: $other"
  local rec p d c s n i g remote
  rec="$STATE_DIR/docker-digests-$(date +%Y%m%d-%H%M%S).txt"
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
    if ! compose_run "$p" "$d" "$c" up -d --remove-orphans >/dev/null 2>&1; then warn "$p: 启动失败, 可在菜单「Docker 项目」里回滚"; failed="$failed $p"; continue; fi
    after=$(docker ps -q --filter "label=com.docker.compose.project=$p" | xargs -r docker inspect -f '{{.Image}}' | sort | tr '\n' ' ')
    if [ "$before" = "$after" ]; then ok "$p: 已是最新"; else ok "$p: 已更新"; changed="$changed $p"; fi
  done < <(cut -d'|' -f1-3 "$rec" | awk '!s[$0]++')
  info "更新前的版本记在 $rec"
  [ -n "$changed" ] && info "有更新的项目:$changed; 有问题可在菜单「Docker 项目」里回滚"
  [ -z "$failed" ] || { warn "失败的项目:$failed"; return 1; }
}

# ── Docker 更新小盘模式: 逐个项目 停 → 删旧镜像 → 拉最新 (失败按旧 digest 拉回) → 启动 ──
# 盘小到放不下新旧两份镜像时用; 每个项目会停一会儿 (拉镜像的时间)
dockerlow_plan(){   # 写更新记录 $1 和 镜像|大小MB 列表 $2; 打印处理顺序 (项目名一行一个)
  local rec=$1 sizes=$2 p d c s n i w order=""
  running_compose | awk -F'|' '$1!=""' | while IFS='|' read -r p d c s n i; do
    echo "$p|$d|$c|$s|$n|$i|$(img_digest "$i")"
  done >"$rec"
  cut -d'|' -f6 "$rec" | awk '!s[$0]++' | while read -r i; do
    echo "$i|$(docker image inspect -f '{{.Size}}' "$i" 2>/dev/null | awk '{printf "%d", $1/1048576+1}')"
  done >"$sizes"
  for w in $PULL_FIRST; do
    order="$order $(awk -F'|' -v w="$w" '$1==w || $2 ~ "/"w"$" {print $1}' "$rec" | head -1)"
  done
  order="$order $(cut -d'|' -f1 "$rec" | awk '!s[$0]++')"
  printf '%s\n' $order | awk 'NF && !s[$0]++'
}

dockerlow_start(){
  local dry=$1 rec sizes p i g sz r
  step "Docker 项目更新 (小盘模式$([ "$dry" = 1 ] && echo ', dry-run 只看不动'))"
  mkdir -p "$STATE_DIR"
  [ -n "$(running_compose | awk -F'|' '$1!=""')" ] || { info "没有在跑的 compose 项目"; return 0; }
  if [ "$dry" = 1 ]; then
    rec=$(mktemp); sizes=$(mktemp)
    info "参数: PULL_MARGIN_MB=$PULL_MARGIN_MB DISK_RATIO=$DISK_RATIO PULL_FIRST=${PULL_FIRST:-无}; 根分区可用 $(free_mb) MB"
    for p in $(dockerlow_plan "$rec" "$sizes"); do
      while IFS='|' read -r _ _ _ _ _ i g; do
        sz=$(awk -F'|' -v i="$i" '$1==i{print $2; exit}' "$sizes")
        if [ -z "$g" ]; then info "$p: $i 是本地构建的, 跳过"; continue; fi
        r=$(remote_digest "$i")
        if [ -n "$r" ] && [ "$r" = "${g##*@}" ]; then g=${g##*@sha256:}; info "$p: $i 已是最新 (${g:0:12}), 不会停"; continue; fi
        if [ -z "$r" ] && ! docker manifest inspect "$i" >/dev/null 2>&1; then info "$p: 查不到 $i 的远端版本, 不会动"; continue; fi
        g=${g##*@sha256:}; info "$p: 停 → 删 $i (${g:0:12}, ${sz:-?} MB) → 拉最新${r:+ ${r:7:12}} → 启动"
      done < <(awk -F'|' -v p="$p" '$1==p' "$rec" | awk -F'|' '!s[$6]++')
    done
    rm -f "$rec" "$sizes"
    info "真跑会在后台运行, SSH 断开不影响; 日志 $UPD_LOG"
    return 0
  fi
  [ -x "$SELF_PATH" ] || die "$SELF_PATH 不存在, 先运行一次 netflow 让它装好自己"
  systemctl is-active -q netflow-docker-update-run 2>/dev/null && die "已经有一次小盘 Docker 更新在跑: tail -f $UPD_LOG"
  systemd-run --unit=netflow-docker-update-run --collect --no-block \
    -E PULL_FIRST="$PULL_FIRST" -E DISK_RATIO="$DISK_RATIO" -E PULL_MARGIN_MB="$PULL_MARGIN_MB" \
    "$SELF_PATH" _dockerlow >/dev/null 2>&1 || die "systemd-run 启动失败"
  ok "已在后台开始。每个项目会停一会儿 (拉镜像的时间)"
  info "看进度: tail -f $UPD_LOG"
}

dockerlow_pull(){   # 拉镜像, 最多 3 次
  local t
  for t in 1 2 3; do docker pull -q "$1" >/dev/null 2>&1 && return 0; ulog "  第 $t 次拉取 $1 失败, 20 秒后重试"; sleep 20; done
  return 1
}

remote_digest(){   # 远端仓库里这个 tag 现在的 digest; 查不到返回空
  docker buildx imagetools inspect "$1" --format '{{.Manifest.Digest}}' 2>/dev/null || true
}

dockerlow_run(){   # 由 systemd 调用: netflow _dockerlow
  UPD_BG=1; exec >>"$UPD_LOG" 2>&1
  local rec sizes p d c i g sz need have bad failed="" changed="" old new
  rec="$STATE_DIR/docker-digests-$(date +%Y%m%d-%H%M%S).txt"; sizes=$(mktemp)
  ulog "===== Docker 小盘更新开始, 可用 $(free_mb) MB, PULL_FIRST=${PULL_FIRST:-无}"
  local order; order=$(dockerlow_plan "$rec" "$sizes")
  ulog "更新前的版本记在 $rec"
  docker image prune -f >/dev/null 2>&1; docker builder prune -a -f >/dev/null 2>&1; apt-get -q clean >/dev/null 2>&1
  for p in $order; do
    IFS='|' read -r _ d c _ < <(awk -F'|' -v p="$p" '$1==p' "$rec" | head -1)
    if [ -n "$(awk -F'|' -v p="$p" '$1==p && $7==""' "$rec")" ]; then
      ulog "!! $p 有本地构建的镜像, 小盘模式不处理, 跳过"; failed="$failed $p"; continue
    fi
    # 先问远端: 已是最新就不停; 仓库连不上就不动 (停了可能拉不回来)
    local latest=1 reach=1 r
    while IFS='|' read -r _ _ _ _ _ i g; do
      r=$(remote_digest "$i")
      if [ -n "$r" ]; then [ "$r" = "${g##*@}" ] || latest=0
      elif docker manifest inspect "$i" >/dev/null 2>&1; then latest=0
      else reach=0; ulog "!! 查不到 $i 的远端版本 (仓库连不上?)"; fi
    done < <(awk -F'|' -v p="$p" '$1==p' "$rec" | awk -F'|' '!s[$6]++')
    [ "$reach" = 1 ] || { ulog "!! $p 不动, 继续运行旧版本"; failed="$failed $p"; continue; }
    [ "$latest" = 1 ] && { ulog "== $p: 已是最新, 不用停"; continue; }
    old=$(docker ps -q --filter "label=com.docker.compose.project=$p" | xargs -r docker inspect -f '{{.Image}}' | sort | tr '\n' ' ')
    ulog "== $p: 有新版本, 停容器"
    compose_run "$p" "$d" "$c" down >/dev/null 2>&1
    while IFS='|' read -r _ _ _ _ _ i g; do
      docker rmi "$i" "$g" >/dev/null 2>&1
    done < <(awk -F'|' -v p="$p" '$1==p' "$rec")
    docker image prune -f >/dev/null 2>&1
    bad=0
    while IFS='|' read -r _ _ _ _ _ i g; do
      docker image inspect "$i" >/dev/null 2>&1 && { ulog "  $i 还在 (别的项目在用), 不用拉"; continue; }
      sz=$(awk -F'|' -v i="$i" '$1==i{print $2; exit}' "$sizes")
      need=$(( ${sz:-0} * DISK_RATIO / 100 + PULL_MARGIN_MB )); have=$(free_mb)
      [ "$have" -lt "$need" ] && ulog "  ! 可用 ${have} MB, 按旧镜像估算约需 ${need} MB, 仍然尝试"
      ulog "  拉最新 $i (旧版约 ${sz:-?} MB, 可用 ${have} MB)"
      if dockerlow_pull "$i"; then continue; fi
      ulog "  !! 拉不到最新, 按旧 digest 拉回: $g"
      if dockerlow_pull "$g"; then docker tag "$g" "$i"; else ulog "  !! 旧版本也拉不回来: $i"; bad=1; fi
    done < <(awk -F'|' -v p="$p" '$1==p' "$rec" | awk -F'|' '!s[$6]++')
    if [ "$bad" = 1 ]; then ulog "!! $p 有镜像拿不到, 没有启动"; failed="$failed $p"; continue; fi
    if compose_run "$p" "$d" "$c" up -d --pull never --remove-orphans >/dev/null 2>&1; then
      new=$(docker ps -q --filter "label=com.docker.compose.project=$p" | xargs -r docker inspect -f '{{.Image}}' | sort | tr '\n' ' ')
      if [ "$old" = "$new" ]; then ulog "== $p: 已是最新, 已启动"; else ulog "== $p: 已更新并启动"; changed="$changed $p"; fi
    else
      ulog "!! $p: compose up 失败"; failed="$failed $p"
    fi
    ulog "  可用 $(free_mb) MB"
  done
  rm -f "$sizes"
  sleep 15
  docker ps -a --format '{{.Names}} {{.Status}}' | while read -r l; do ulog "  $l"; done
  ulog "===== Docker 小盘更新结束; 有更新:${changed:- 无}; 失败:${failed:- 无}; 可用 $(free_mb) MB"
  [ -z "$failed" ]
}

mod_docker_rollback(){
  command -v docker >/dev/null 2>&1 || die "没装 Docker"
  local rec=${1:-$(ls -1t "$STATE_DIR"/docker-digests-*.txt 2>/dev/null | head -1)}
  [ -f "$rec" ] || die "没有找到更新记录 ($STATE_DIR/docker-digests-*.txt)"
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
  info "注意: 下次更新会再拉最新版; 想一直停在旧版, 在 compose 文件里写死版本"
}


# ── REALITY SNI: 扫描机粗筛 + 落地机体检 ────────────────────────────────────
# 流程: 扫描机上 netflow sni-scan <落地机IP> → 落地机上 netflow sni-check --nets "<网段>" <域名...>
# 扫描放在单独的机器上, 落地机自己不扫, 免得被机房投诉; 体检必须在落地机上做 (REALITY 回落时是落地机去连目标)。
SNI_TOOL=/opt/tools/reality-scanner-tool
SNI_DIR=$STATE_DIR/sni
# 黑名单: 面板、主机商、大厂基础设施、代理词、DDNS、高危后缀
SNI_NEG='aapanel|baota|lucky|nezha|naiba|panel|host|hosting|vps|idc|kvm|dedi|apple|microsoft|windows|google|cloudflare|amazon|amazonaws|cloudfront|akamai|fastly|azure|aliyun|ovh|hetzner|digitalocean|linode|vultr|choopa|sftcdn|yandex|yahoo|mozilla|python|debian|yunohost|localhost|test|dev|staging|demo|proxy|tunnel|vpn|v2ray|v2fly|xray|jisu|jichang|dpdns|nip\.io|sslip\.io|duckdns|dyndns|dedyn\.io|\.eu\.org$|\.us\.ci$|\.nx\.kg$|\.cc\.cd$|kdns\.fr$|vercel|pantheonsite|\.internal$|\.local$|\.lan$'
SNI_BAD_TLD='xyz|top|city|club|work|icu|site|online|fun|cn|cyou|cc|space|stream|ink|tk|ml|ga|cf|gq|me|fyi|xin|quest|wang|lol|mom|vip|win|moe|sbs|life|autos|party|shop|asia|live|cfd|pw|buzz|store|click|world|fans|best|red|xxx|run|website|pub|ren|ltd'

sni_tool_install(){
  [ -x "$SNI_TOOL" ] && return 0
  local arch
  case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) die "不支持的架构 $(uname -m)" ;; esac
  mkdir -p "${SNI_TOOL%/*}"
  curl -fsSL --max-time 60 "https://github.com/XTLS/RealiTLScanner/releases/latest/download/RealiTLScanner-linux-$arch" -o "$SNI_TOOL.tmp" &&
    chmod 755 "$SNI_TOOL.tmp" && mv -f "$SNI_TOOL.tmp" "$SNI_TOOL" || { rm -f "$SNI_TOOL.tmp"; die "下载 RealiTLScanner 失败"; }
}

# 清掉旧笔记往 ~/.bashrc 里注入的 sni16 / sni_asn 函数 (已由 netflow 取代)
sni_clean_bashrc(){
  local f=/root/.bashrc
  [ -f "$f" ] || return 0
  grep -qE '^# >>> REALITY-SNI >>>$|^(sni16|sni_asn|_run_sni_scan|_run_safe_scan|sni19|sni20)\(\)' "$f" || return 0
  cp -f "$f" "$f.bak-netflow"
  sed -i '/^# >>> REALITY-SNI >>>$/,/^# <<< REALITY-SNI <<<$/d' "$f"
  local fn; for fn in _run_sni_scan _run_safe_scan sni16 sni_asn sni19 sni20; do sed -i "/^${fn}()/,/^}/d" "$f"; done
  info "已清掉 ~/.bashrc 里旧的 sni16 / sni_asn (备份 $f.bak-netflow)"
}

# ASN 宣告的 IPv4 前缀, 去掉被更大网段包含的; 本机 /24 放最前, 同首段次之
sni_asn_nets(){
  local ip=$1 asn raw home_c home_a
  home_c=$(echo "$ip" | awk -F. '{print $1"."$2"."$3".0/24"}'); home_a=${ip%%.*}
  asn=$(curl -s --connect-timeout 5 "https://stat.ripe.net/data/network-info/data.json?resource=$ip" | tr -d ' \n' | grep -oE '"asns":\["[0-9]+"' | grep -oE '[0-9]+')
  [ -n "$asn" ] || { echo "$home_c"; return 1; }
  raw=$(curl -s --connect-timeout 8 "https://stat.ripe.net/data/announced-prefixes/data.json?resource=AS$asn" |
    grep -oE '"prefix": *"([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}"' | cut -d'"' -f4 | sort -u)
  echo "$raw" | awk -F'[./]' 'NF==5 { printf "%02d %.0f %s\n", $5, ($1*16777216)+($2*65536)+($3*256)+$4, $0 }' | sort -n |
    awk -v hc="$home_c" -v ha="$home_a" '
      { ip=$2+0; hit=0
        for (i=1;i<=n;i++){ f=2^(32-pl[i]); if (int(ip/f)==int(pi[i]/f)) { hit=1; break } }
        if (!hit) { n++; pl[n]=$1+0; pi[n]=ip; split($3,a,"."); if ($3==hc) h=$3; else if (a[1]==ha) s=s" "$3; else o=o" "$3 } }
      END { printf "%s%s%s\n", hc, s, o }' | tr ' ' '\n' | awk 'NF && !x[$0]++'
  echo "AS$asn" >&2
}

# 判断 IPv4 是否落在任一网段里: sni_in_nets <ip> <网段...>
sni_in_nets(){
  local ip=$1; shift
  awk -v ip="$ip" -v nets="$*" 'BEGIN{
    split(ip,a,"."); x=a[1]*16777216+a[2]*65536+a[3]*256+a[4]
    n=split(nets,L," ")
    for(i=1;i<=n;i++){ split(L[i],c,"/"); split(c[1],b,"."); m=(c[2]==""?32:c[2]); f=2^(32-m)
      y=b[1]*16777216+b[2]*65536+b[3]*256+b[4]; if (int(x/f)==int(y/f)) exit 0 }
    exit 1 }'
}

# 扫描机上跑: netflow sni-scan <落地机IP> [--16|--asn]   或   netflow sni-scan <CIDR...>
# 结果: $SNI_DIR/scan-<目标>-<时间>.tsv (域名 IP 出现次数 签发者) 和同名 .nets (扫过的网段)
mod_sni_scan(){
  local mode=auto a targets=() nets=() tag out raw n
  for a in "$@"; do case "$a" in --16) mode=16 ;; --asn) mode=asn ;; *) targets+=("$a") ;; esac; done
  [ "${#targets[@]}" -gt 0 ] || die "用法: netflow sni-scan <落地机IP> [--16|--asn]  或  netflow sni-scan <CIDR...>"
  step "REALITY SNI 扫描"
  sni_clean_bashrc
  sni_tool_install
  if [ "${#targets[@]}" = 1 ] && [[ "${targets[0]}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    local ip=${targets[0]}
    if [ "$mode" != 16 ]; then
      mapfile -t nets < <(sni_asn_nets "$ip" 2>/dev/null)
      # 大云厂商宣告的前缀太多, 改扫 /16
      [ "$mode" = auto ] && [ "${#nets[@]}" -gt 64 ] && nets=()
    fi
    [ "${#nets[@]}" -gt 0 ] || nets=("$(echo "$ip" | awk -F. '{print $1"."$2".0.0/16"}')")
    tag=$ip
  else
    nets=("${targets[@]}"); tag=${targets[0]%%/*}
  fi
  mkdir -p "$SNI_DIR"
  out="$SNI_DIR/scan-$tag-$(date +%Y%m%d-%H%M%S)"
  printf '%s\n' "${nets[@]}" >"$out.nets"
  info "扫描 ${#nets[@]} 个网段: $(head -c 300 "$out.nets" | tr '\n' ' ')"
  raw=$(mktemp -d)
  n=0
  for a in "${nets[@]}"; do
    n=$((n + 1)); info "($n/${#nets[@]}) $a"
    (cd "$raw" && "$SNI_TOOL" -addr "$a" -thread 100 -timeout 2 -out "part$n.csv" >/dev/null 2>&1) || true
  done
  # CSV: IP,ORIGIN,TLS,ALPN,CURVE,CERT_LENGTH,CERT_SIGNATURE,CERT_PUBLICKEY,CERT_DOMAIN,"CERT_ISSUER",GEO
  # 扫描器只输出 TLS1.3 + h2 的; 这里再去掉: 单证书无中间链、通配符、IP 证书、xn--、黑名单、高危后缀、随机字符域名, 再按域名去重
  cat "$raw"/part*.csv 2>/dev/null | awk -F, -v neg="$SNI_NEG" -v tld="^($SNI_BAD_TLD)$" '
    $1=="IP" || NF<10 { next }
    { ip=$1; d=tolower($9); cl=$6; pos=9; for (i=1;i<=9;i++) pos+=length($i); iss=substr($0,pos+1); sub(/^"/,"",iss); sub(/",[^,]*$/,"",iss); sub(/,[^,]*$/,"",iss)
      if (cl ~ /certs count: 1\)/) next
      if (d ~ /^\*/ || d ~ /^[0-9.]+$/ || d ~ /^[0-9]+[.-][0-9]+[.-]/ || d ~ /xn--/) next
      if (iss ~ /^Local/ || d ~ neg || tolower(iss) ~ neg) next
      n=split(d,p,"."); if (n<2 || p[n] ~ tld) next
      core=p[n-1]; if (n>=3 && length(p[n-1])<=3 && length(p[n])==2) core=p[n-2]
      tmp=core; dg=gsub(/[0-9]/,"",tmp); if (dg>=4) next
      # mawk 不支持 {5,} 这种区间写法, 只能把字符类写 5 遍
      if (core ~ /[bcdfghjklmnpqrstvwxz][bcdfghjklmnpqrstvwxz][bcdfghjklmnpqrstvwxz][bcdfghjklmnpqrstvwxz][bcdfghjklmnpqrstvwxz]/) next
      bad=0; for (i=1;i<n;i++) { t=p[i]; if (length(t)>=10 && t ~ /^[0-9a-f]+$/ && gsub(/[0-9]/,"",t)>=3) bad=1 }
      if (bad) next
      if (!(d in first)) { first[d]=ip; is[d]=iss; ord[++k]=d } cnt[d]++ }
    END { for (i=1;i<=k;i++){ d=ord[i]; printf "%s\t%s\t%d\t%s\n", d, first[d], cnt[d], is[d] } }' >"$out.tsv"
  rm -rf "$raw"
  ok "清洗后剩 $(wc -l <"$out.tsv") 个域名: $out.tsv"
  echo "NETS: $(tr '\n' ' ' <"$out.nets")"
  echo "DOMAINS: $(awk -F'\t' '{printf "%s:%s ", $1, $3}' "$out.tsv")"
  info "到落地机上体检, 复制下面这一行运行:"
  printf 'netflow sni-check --nets "%s" %s\n' "$(tr '\n' ' ' <"$out.nets" | sed 's/ $//')" "$(awk -F'\t' '{printf "%s:%s ", $1, $3}' "$out.tsv" | sed 's/ $//')"
}

# 落地机上跑: netflow sni-check --nets "<网段...>" <域名[:IP数]...>
# 每个域名: 解析 IP 是否在本机房网段 → TLS1.3 + h2 + 证书 + 状态码 → 延迟; 通过的按规则打分排序
mod_sni_check(){
  local cknets="" a doms=()
  while [ $# -gt 0 ]; do case "$1" in --nets) cknets=$2; shift 2 ;; *) doms+=("$1"); shift ;; esac; done
  [ -n "$cknets" ] && [ "${#doms[@]}" -gt 0 ] || die "用法: netflow sni-check --nets \"<网段...>\" <域名...>"
  step "REALITY SNI 体检 (本机 $(hostname))"
  mkdir -p "$SNI_DIR"
  local res d c rip rtt out conn tls curve pk alpn code issuer cert v score near
  res="$SNI_DIR/check-$(date +%Y%m%d-%H%M%S).tsv"
  printf 'verdict\tscore\tdomain\tip\trtt_ms\ttls\tcurve\tkey\talpn\thttp\tissuer\tips\n' >"$res"
  for a in "${doms[@]}"; do
    d=${a%%:*}; c=1; [[ "$a" == *:* ]] && c=${a##*:}
    rip=$(getent ahostsv4 "$d" | awk '{print $1; exit}')
    if [ -z "$rip" ]; then printf 'DEAD_DNS\t0\t%s\t-\t-\t-\t-\t-\t-\t-\t-\t%s\n' "$d" "$c" >>"$res"; continue; fi
    rtt=$(ping -c 2 -W 1 "$rip" 2>/dev/null | awk -F'/' '/rtt|round-trip/{printf "%.1f", $5}')
    [ -n "$rtt" ] || rtt=$(curl -o /dev/null -s -k -w "%{time_connect}" --connect-timeout 2 "https://$rip" | awk '$1>0 {printf "%.1f", $1*1000}')
    out=$(curl -sSv --http2 -o /dev/null --connect-timeout 3 -m 5 -A "Mozilla/5.0 Chrome/130.0" "https://$d" 2>&1)
    conn=$(grep -i "SSL connection using" <<<"$out" | head -n1)
    tls=$(grep -oE "TLSv1\.[23]" <<<"$conn" | head -n1)
    curve=$(grep -oiE "X25519MLKEM768|X25519|P-256|P-384|prime256v1|secp384r1" <<<"$conn" | head -n1)
    case "$(grep -oiE "ECDSA|id-ecPublicKey|RSA" <<<"$conn" | head -n1)" in
      ECDSA|ecdsa|id-ecPublicKey) pk=ECDSA ;; RSA|rsa) pk=RSA ;; *) pk="?" ;;
    esac
    alpn=$(grep -iE "ALPN[:,] server accepted" <<<"$out" | awk '{print $NF}' | head -n1)
    code=$(grep -E "^< HTTP/" <<<"$out" | awk '{print $3}' | head -n1)
    issuer=$(grep -i "issuer:" <<<"$out" | head -n1 | sed -n 's/.*O *= *\([^;,]*\).*/\1/p' | tr -d '"' | cut -c1-24)
    if [ -n "$tls" ] && ! grep -qiE "SSL certificate problem|unable to get local|certificate verify failed" <<<"$out"; then cert=ok; else cert=bad; fi
    near=$(awk -v r="${rtt:-999}" 'BEGIN{print (r>0 && r<=15)?1:((r>0 && r<=25)?2:0)}')
    if ! sni_in_nets "$rip" $cknets; then v=CDN_FAKE
    elif [ "$cert" != ok ] || [ "$tls" != TLSv1.3 ] || [ "$alpn" != h2 ] || [[ "${code:-}" =~ ^(5[0-9][0-9])$ ]]; then v=PROTO_FAIL
    elif [ "$near" = 1 ]; then v=PASS_CITY
    elif [ "$near" = 2 ]; then v=PASS_NEAR
    else v=FAR_CITY; fi
    score=0
    if [[ "$v" == PASS_* ]]; then
      score=$(awk -v v="$v" -v d="$d" -v code="${code:-}" -v iss="$issuer" -v cv="$curve" -v pk="$pk" -v c="$c" -v r="$rtt" 'BEGIN{
        s=(v=="PASS_CITY")?30:15
        if (r<=3) s+=5
        if (code=="200") s+=10; else if (code ~ /^(30[1-8]|40[134])$/) s+=5
        if (iss ~ /DigiCert|GlobalSign|Sectigo|Entrust|GeoTrust|Thawte|Certum|SSL\.com|Comodo/) s+=10
        cv=toupper(cv); if (cv=="X25519MLKEM768") s+=6; else if (cv=="X25519") s+=4
        if (pk=="ECDSA") s+=3
        if (d ~ /\.(gov|edu|mil|int)(\.[a-z][a-z])?$|\.(ac|go|gob|gouv)\.[a-z][a-z]$|\.org(\.[a-z][a-z])?$/) s+=15
        split(d,p,"."); h=p[1]
        if (h ~ /^(api|cdn|assets|static|media|video|stream|download|dl|update|data|img|pic|res|s3|oss|storage|mirror|repo|vod|hls)[0-9]*$/) s+=10
        else if (h ~ /^(www|portal|app|cloud|docs|status)[0-9]*$/) s+=5
        else if (h ~ /^(login|mail|admin|auth|sso|webmail|smtp|imap)[0-9]*$/) s-=5
        if (c>1) s+=3
        print s }')
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$v" "$score" "$d" "$rip" "${rtt:-?}" "${tls:-NO}" "${curve:--}" "$pk" "${alpn:-h1}" "${code:--}" "${issuer:--}" "$c" >>"$res"
  done
  # 通过的按分数排在前面, 其余按结论分组放后面
  { head -1 "$res"; tail -n +2 "$res" | sort -t$'\t' -k1,1 -k2,2nr | awk -F'\t' '$1 ~ /^PASS/' | sort -t$'\t' -k2,2nr
    tail -n +2 "$res" | awk -F'\t' '$1 !~ /^PASS/' | sort -t$'\t' -k1,1; } >"$res.sorted" && mv -f "$res.sorted" "$res"
  column -t -s$'\t' "$res" 2>/dev/null || cat "$res"
  ok "通过 $(awk -F'\t' '$1 ~ /^PASS/' "$res" | wc -l) 个; 结果: $res"
}

# ── 新机初始化 ─────────────────────────────────────────────────────────────
mod_new(){
  local bw="${1:-}"
  if [ -z "$bw" ] && have_tty; then
    bw=$(ask "  这台机的目标带宽 (Mbps, 如 300; 直连回国 240~300, 纯落地 1000): ") || bw=""
  fi
  is_posint "$bw" 1 100000 || die "需要一个 1 ~ 100000 的带宽数字"
  mod_base
  ( mod_docker ) || warn "Docker 没装好, 继续后面的步骤"
  mod_zram || warn "ZRAM 没配好, 继续做 TCP 调优"
  step "TCP 调优"
  apply_tuning "$bw"
  step "完成"
  status_lines
  info "Komari 等需要密钥的另装"
}

# ── 主界面 ─────────────────────────────────────────────────────────────────
tcp_state(){
  local iface rate buf target_bw
  iface=$(detect_iface)
  rate=$(tc_rate_mbit "$(tc class show dev "$iface" 2>/dev/null)") || rate=""
  buf=$(sysctl -n net.core.rmem_max 2>/dev/null || echo 0)
  if [ -f "$SYSCTL_FILE" ]; then
    target_bw=$(sed -n 's/^# Target=\([0-9]*\)Mbps.*/\1/p' "$SYSCTL_FILE" 2>/dev/null || echo "")
    if [ -n "$rate" ]; then
      printf '%s已优化 · 限速 %s Mbps%s %s(Buffer %s)%s' "$green" "$rate" "$plain" "$dim" "$(human_bytes "$buf")" "$plain"
    elif [ -n "$target_bw" ] && [ "$target_bw" -ge "$SHAPE_MAX_BW" ] 2>/dev/null; then
      printf '%s已优化 · 满速 (%s Mbps)%s %s(Buffer %s)%s' "$green" "$target_bw" "$plain" "$dim" "$(human_bytes "$buf")" "$plain"
    else
      printf '%s已优化 · 限速未生效%s %s(Buffer %s)%s' "$yellow" "$plain" "$dim" "$(human_bytes "$buf")" "$plain"
    fi
  else
    printf '%s未调优%s %s(%s, Buffer %s)%s' "$yellow" "$plain" "$dim" \
      "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo '?')" "$(human_bytes "$buf")" "$plain"
  fi
}

status_lines(){
  local z d
  z=$(swapon --show=NAME,SIZE --noheadings 2>/dev/null | awk '/zram/{print $2; exit}')
  d=$(docker --version 2>/dev/null | sed -n 's/^Docker version \([^,]*\).*/\1/p')
  printf '  TCP     %s\n' "$(tcp_state)"
  printf '  ZRAM    %s\n' "${z:-未开启}"
  printf '  Docker  %s\n' "${d:-未安装}"
  printf '  系统    %s · %s · 内存 %s\n' "$(. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-?}")" "$(uname -r)" \
    "$(free -m | awk '/Mem:/{printf "%s MB (可用 %s)", $2, $7}')"
}

# 菜单项在子 shell 里跑: 出错只结束这一项, 回到菜单
run_item(){ ( "$@" ) || true; pause_return; }

show_panel(){
  clear 2>/dev/null || true
  echo
  printf "  ${bold}NetFlow${plain}                                           ${dim}v%s${plain}\n" "$VERSION"
  rule
  status_lines
  rule
  echo
  printf "    1. 新机初始化      ${dim}系统升级 · 常用工具 · Docker · ZRAM · TCP${plain}\n"
  printf "    2. TCP 调优        ${dim}带宽 / 检查 / 还原${plain}\n"
  printf "    3. 系统更新        ${dim}普通 / 小盘 / 只看不动${plain}\n"
  printf "    4. Docker 项目     ${dim}检查 / 更新 / 回滚${plain}\n"
  echo
  printf "    0. 退出\n"
  echo
  rule
}

sub_header(){ clear 2>/dev/null || true; echo; printf "  ${bold}%s${plain}\n" "$1"; rule; }

menu_tcp(){
  local c bw
  while true; do
    sub_header "TCP 调优"
    printf '  当前    %s\n' "$(tcp_state)"
    rule; echo
    printf '    1. 设定带宽并优化\n'
    printf '    2. 检查是否生效\n'
    printf '    3. 查看参数与出厂对比\n'
    printf '    4. 还原出厂设置\n'
    echo
    printf '    0. 返回\n'
    echo
    c=$(prompt_input "  请选择 [0-4]: ") || return 0
    case "$c" in
      1)
        echo
        [ -f "$SNAPSHOT" ] || info "首次调优会先在 $SNAPSHOT 备份出厂参数, 随时可以还原"
        printf "  %s<1000 用 HTB 限速 + fq; >=1000 纯 fq 满速。直连回国 240~300, 纯落地 1000 (直接回车取消)%s\n" "$dim" "$plain"
        while true; do
          bw=$(prompt_input "  目标带宽 (Mbps): ") || return 0
          [ -z "$bw" ] && break
          if is_posint "$bw" 1 100000; then run_item apply_tuning "$bw"; break; fi
          warn "请输入 1 ~ 100000 之间的正整数 (如 200、500、1000)"
        done
        ;;
      2) run_item run_check ;;
      3) run_item show_status ;;
      4) echo; yes_no "  确认还原到出厂默认状态?" && run_item rollback_origin ;;
      0|"") return 0 ;;
    esac
  done
}

update_preview(){ mod_update --dry-run; mod_update --lowdisk --dry-run; }

menu_update(){
  local c
  sub_header "系统更新"
  printf '  根分区可用 %s MB · %s\n' "$(free_mb)" "$([ -f /var/run/reboot-required ] && echo '已有「需要重启」标记' || echo '暂不需要重启')"
  rule; echo
  printf "    1. 普通更新        ${dim}升级 + 清理旧包/缓存/日志, 不动 Docker 镜像${plain}\n"
  printf "    2. 小盘模式        ${dim}后台: 停容器删镜像腾空间 → 升级 → 按原版本拉回${plain}\n"
  printf "    3. 只看不动        ${dim}估算要升级多少包${plain}\n"
  echo
  printf '    0. 返回\n'
  echo
  c=$(prompt_input "  请选择 [0-3]: ") || return 0
  case "$c" in
    1)
      ( mod_update ) || true
      if [ -f /var/run/reboot-required ] && yes_no "  现在重启?"; then systemctl reboot; fi
      pause_return
      ;;
    2) echo; yes_no "  容器会停几分钟, 需要时会自动重启。确认开始?" && run_item mod_update --lowdisk ;;
    3) run_item update_preview ;;
  esac
}

menu_docker(){
  local c
  sub_header "Docker 项目"
  printf "  只处理 docker compose 启动的项目; 更新前会记下旧版本, 可以回滚\n"
  rule; echo
  printf '    1. 检查新版本      %s只看不动%s\n' "$dim" "$plain"
  printf '    2. 全部更新\n'
  printf '    3. 回滚到上次更新前\n'
  printf "    4. 小盘模式更新    ${dim}后台: 逐个项目 停 → 删旧镜像 → 拉最新 → 启动${plain}\n"
  echo
  printf '    0. 返回\n'
  echo
  c=$(prompt_input "  请选择 [0-4]: ") || return 0
  case "$c" in
    1) run_item mod_docker_update --dry-run ;;
    2) run_item mod_docker_update ;;
    3) echo; yes_no "  确认回滚到上次更新前的版本?" && run_item mod_docker_rollback ;;
    4) echo; yes_no "  每个项目会停一会儿。确认开始?" && run_item mod_docker_update --lowdisk ;;
  esac
}

menu_loop(){
  have_tty || die "没有可交互的终端。请在 SSH 终端里直接运行: netflow"
  local choice
  while true; do
    show_panel
    choice=$(prompt_input "  请选择 [0-4]: ") || exit 0
    case "$choice" in
      1) run_item mod_new ;;
      2) menu_tcp ;;
      3) menu_update ;;
      4) menu_docker ;;
      0|"") echo; drain_tty; exit 0 ;;
    esac
  done
}

# ── 入口 ───────────────────────────────────────────────────────────────────
case "${1:-}" in
  help|-h|--help) echo "  直接运行 netflow 打开菜单 (v$VERSION)"; exit 0 ;;
  _lowdisk) need_root; lowdisk_internal "${2:-}"; exit $? ;;   # 由 systemd 调用
  _dockerlow) need_root; dockerlow_run; exit $? ;;              # 由 systemd 调用
esac
need_root
self_install
migrate_vkit
case "${1:-}" in
  "")              menu_loop ;;
  check)           run_check; exit $? ;;
  status)          show_status ;;
  rollback)        rollback_origin ;;
  new)             mod_new "${2:-}" ;;
  update)          shift; mod_update "$@" ;;
  docker-update)   shift; mod_docker_update "$@" ;;
  docker-rollback) shift; mod_docker_rollback "$@" ;;
  sni-scan)        shift; mod_sni_scan "$@" ;;
  sni-check)       shift; mod_sni_check "$@" ;;
  *)
    is_posint "$1" 1 100000 || die "不认识的参数: $1 (直接运行 netflow 打开菜单)"
    apply_tuning "$1"
    ;;
esac
