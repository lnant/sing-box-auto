#!/bin/bash
###############################################################################
# sing-box-coexist 一键安装脚本（全功能版 full）
#
# 定位：同仓功能最全的一支——以官方 sing-box 核心为底，九个入站全开，
#   再加可选的 Argo 隧道链与 WARP 出站：
#   - 核心为官方 sing-box（SagerNet/sing-box 官方 Release），
#     支持 sing-box 的数十种主流协议，脚本功能按此持续补齐；
#     跟随官方核心更新，后续可支持更多协议与功能
#   - 当前脚本提供：VLESS + Reality（TCP）/ VMess + WS（TCP）/
#     Hysteria2（UDP）/ TUIC v5（UDP）/ AnyTLS（TCP）/
#     Shadowsocks 2022（TCP+UDP）/ Trojan（TCP）/ Naive（TCP）/
#     VLESS + WS + TLS 域名链（TCP）；另带 WARP 出站（WireGuard 端点：
#     纯 IPv6 机器默认开启 IPv4 经 WARP，有 IPv4 出口默认关闭，失败降级）
#   - Argo 隧道（可选，默认关）：VMess 再经 Cloudflare 隧道出一条链，
#     与域名链共存互备；临时隧道（trycloudflare）或固定隧道
#     （Token + 域名，ingress 在 Cloudflare 侧指向本机 VMess 端口）。
#     装机时一问决定开/关（或用 SBOX_ARGO 参数），菜单里随时可开关
#
# 用法：
#   安装：curl -fsSL https://raw.githubusercontent.com/lnant/sing-box-auto/main/sing-box-coexist.sh | sudo bash
#   菜单：sbc（快捷方式自动提权，不用敲 sudo；旧名 sbox 兼容）
#   卸载：sbc 选 11，或 curl … | sudo bash -s -- uninstall
#
# 适用边界：面向普通服务器（root 运行、端口由本机自由监听）。不适用于
#   端口由平台分配、应用只能监听指定端口的沙盒环境，也不支持无 root 的
#   环境——这类环境请用同仓 node-auto 一类运行时方案，装错地方只会得到
#   「装上了但连不上」。
#
# 特性：
#   - 交互只出现在装机时几个可选项（自己的域名 / Argo / 公网 IP 手填），
#     其余全自动：UUID、密钥、密码、端口全部自动生成（端口 10000-60000 随机）
#   - 幂等：重复运行保持 UUID/密钥/端口不变，客户端链接不变；
#     能读回旧版七合一（coexist-v1.1.4 及更早）的 auto.env，UUID/端口不漂移
#   - 本体目录 /etc/s-box、服务名 sing-box-auto（Argo 单元 sing-box-auto-argo）
#   - 受限容器（OpenVZ 等）自动适配系统 DNS 解析，正常机器配置不受影响
#   - 纯 IPv6 机器自动经 DNS64 绕行下载核心；核心下载带 sha256 校验
#   - 安装后打印全部链接，并保存到 /root/singbox-links.txt
###############################################################################
set -euo pipefail
umask 077   # 脚本落盘的多是含凭据的配置文件，默认收紧权限，各处再按需放宽

ACTION="${1:-install}"
# 通过 sbc 快捷命令调用且无参数时默认进菜单；其他方式（脚本文件/管道）无参数默认执行安装
if [[ $# -eq 0 ]] && { [[ "$(basename "$0")" == "sbc" ]] || [[ "$(basename "$0")" == "sbox" ]]; }; then
  ACTION="menu"
fi
SCRIPT_VERSION="1.2.4"
CORE_VERSION_DEFAULT="1.14.4"   # 官方仓库取不到最新版时的兜底版本（官方 sing-box 版本号）
CORE_REPO="SagerNet/sing-box"   # 核心二进制发布仓：官方仓库（脚本本体仍在本仓）
REPO="lnant/sing-box-auto"
CLOUDFLARED_VERSION="2026.11.2"  # cloudflared 锁定版本：不跟 latest，下载后按官方 API 摘要验 sha256 才落地执行
WGCF_VERSION="2.3.1"              # wgcf 锁定版本：同上（它负责生成 WARP 私钥材料，下载即执行、必须验）

if [[ "$ACTION" == "version" ]]; then
  echo "sing-box-coexist v${SCRIPT_VERSION}（全功能版 full，官方 sing-box 核心）"
  exit 0
fi

SB_DIR="${SBOX_DIR:-/etc/s-box}"
UNIT="sing-box-auto"
ARGO_UNIT="${UNIT}-argo"       # Argo 隧道的 systemd 服务名（cloudflared 交 systemd 托管，崩溃自动拉起）
ENV_FILE="$SB_DIR/auto.env"
LINKS_FILE="/root/singbox-links.txt"
ARGO_ENV_FILE="$SB_DIR/argo.env"   # 持久化：Argo 隧道开关与固定隧道参数（600 权限，只 grep 解析、从不 source）
INPUT_TIMEOUT=60                # 输入类等待秒数：60 秒无输入自动按默认走下一步
CHOICE_TIMEOUT=20               # 选择类等待秒数：20 秒无选择/回车一律取默认选择
WARP_ENV_FILE="$SB_DIR/warp.env" # 持久化：WARP 出站模式与 wgcf 一次性注册参数（菜单管理，600 权限）
FW_RULES_FILE="$SB_DIR/firewall.rules" # 装机实际放行过的防火墙规则记录（每行一个 端口/协议）：换端口回收旧规则、卸载逐条删除都按它
SNI_REALITY="apple.com"
SNI_HY2="www.microsoft.com"
SNI_SELF="www.bing.com"
SS_METHOD="2022-blake3-aes-128-gcm"

if [[ "$EUID" -ne 0 ]]; then
  echo "[错误] 请以 root 运行，例如：sudo bash $0"
  exit 1
fi

# SBOX_DIR 是卸载 rm -rf 的目标、unit/JSON/crontab 里到处拼路径，入口
# 先严验（2026-12-15 深测修复）：必须是绝对路径、无空格/控制字符、无
# .. 段、至少两级（/etc、/usr 这类一级系统目录直接拒绝），关键系统
# 目录子树（systemd unit 目录、bin 目录等）同样拒绝。默认 /etc/s-box
# 不受影响。校验不过立即退出，绝不带着坏值往下跑
# 路径规范化：折叠 // 与 /./、去掉尾部 /. 与 /（/etc/. 曾绕过两级
# 检查、chmod 700 到 /etc 本身，2026-12-15 第四版深测 R/N 项）
sb_norm_path() {
  local _d="${1:-}"
  while [[ "$_d" == *"//"* ]]; do _d="${_d//\/\//\/}"; done
  while [[ "$_d" == *"/./"* ]]; do _d="${_d//\/\.\//\/}"; done
  while [[ "$_d" == */. ]]; do _d="${_d%/.}"; done
  while [[ "$_d" == */ && "$_d" != "/" ]]; do _d="${_d%/}"; done
  printf '%s' "$_d"
}
sb_path_bad() {
  local _d
  _d=$(sb_norm_path "${1:-}")
  [[ -n "$_d" && "$_d" == /* ]] || return 0
  # 元字符一律拒绝：该路径裸拼进 crontab/sbc/unit/JSON，";$(id);# 这类
  # 值曾放行（第四版深测）；合法目录名用到的字符都在白名单内
  [[ "$_d" =~ ^[A-Za-z0-9/._+@-]+$ ]] || return 0
  [[ "$_d" != *"/../"* && "$_d" != */.. ]] || return 0
  [[ "$_d" =~ ^/[^/]+/[^/]+ ]] || return 0
  case "$_d" in
    /etc/systemd|/etc/systemd/*|/etc/cron*|/etc/ssh|/etc/ssh/*|/etc/ssl/private|/etc/ssl/private/*|\
    /root/.ssh|/root/.ssh/*|/usr/bin|/usr/bin/*|/usr/sbin|/usr/sbin/*|\
    /usr/local/bin|/usr/local/bin/*|/usr/local/sbin|/usr/local/sbin/*|\
    /bin|/bin/*|/sbin|/sbin/*|/boot|/boot/*|/dev|/dev/*|/proc|/proc/*|\
    /sys|/sys/*|/run|/run/*|/lib|/lib/*|/lib64|/lib64/*) return 0 ;;
  esac
  return 1
}
sb_dir_ok() {
  local _d="${1:-}"
  sb_path_bad "$_d" && return 1
  # 父级软链绕过：解析真实落点再验一遍（/x/link -> /etc/ssh 这类写法
  # 字面合法、落点危险）。目标本身不存在时也要验父级链——只验已存在
  # 目录曾被「软链父级 + 不存在子目录」绕过（mkdir -p 会顺着软链把
  # 目录建进系统目录，卸载 rm -rf 跟着落进去）。做法：向上找到最近
  # 的已存在祖先，readlink -f 解析后拼回剩余段，整体再过黑名单
  local _anc="$_d" _rest=""
  while [[ ! -e "$_anc" && "$_anc" == */* ]]; do
    _rest="/${_anc##*/}$_rest"
    _anc="${_anc%/*}"
    [[ -n "$_anc" ]] || _anc="/"
  done
  if [[ -e "$_anc" ]]; then
    local _r
    _r=$(readlink -f "$_anc" 2>/dev/null || true)
    if [[ -n "$_r" ]]; then
      [[ "$_r" == "/" ]] && _r=""
      sb_path_bad "${_r}${_rest}" && return 1
    fi
  fi
  return 0
}
SB_DIR=$(sb_norm_path "$SB_DIR")
if ! sb_dir_ok "$SB_DIR"; then
  echo "[错误] SBOX_DIR 取值不安全（「$SB_DIR」）：须为至少两级的绝对路径、无空格、不能是系统目录。已中止，未做任何修改" >&2
  exit 1
fi
ENV_FILE="$SB_DIR/auto.env"
ARGO_ENV_FILE="$SB_DIR/argo.env"
WARP_ENV_FILE="$SB_DIR/warp.env"
FW_RULES_FILE="$SB_DIR/firewall.rules"

# SB_DIR 落地收紧：预置目录若是软链直接拒绝（sbc 以 sudo 执行本体，
# 软链指向可写目录等于条件提权链）；已存在须归 root 所有；权限收 700。
# $1=1 时不存在则创建（安装路径），否则只在已存在时收紧（菜单/卸载）
prepare_sb_dir() {
  if [[ -L "$SB_DIR" ]]; then
    echo "[错误] $SB_DIR 是符号链接，拒绝使用（请换真实目录或删掉链接后重跑）" >&2
    return 1
  fi
  if [[ ! -d "$SB_DIR" ]]; then
    [[ "${1:-0}" == "1" ]] || return 0
    mkdir -p "$SB_DIR" || { echo "[错误] 无法创建 $SB_DIR" >&2; return 1; }
  fi
  local _owner
  _owner=$(stat -c '%u' "$SB_DIR" 2>/dev/null || echo "?")
  if [[ "$_owner" != "0" ]]; then
    echo "[错误] $SB_DIR 不归 root 所有（uid=$_owner），拒绝使用（请 chown root 后重跑）" >&2
    return 1
  fi
  chmod 700 "$SB_DIR" || { echo "[错误] 无法收紧 $SB_DIR 权限" >&2; return 1; }
}

# 临时文件登记 + trap 清理（2026-12-15 深测修复）：mktemp 产物登记后
# 正常退出/中断统一清，不留含 WARP 私钥的探针目录与 .tmp 残留；
# 中断（INT/TERM）时若装机换过 resolv.conf（DNS64 绕行），一并还原，
# 别让机器在脚本被 Ctrl-C 后还指着脚本选的解析器
_TMP_PATHS=()
_RESOLV_CHANGED=0   # 本轮是否真的改过 resolv.conf（N3：没改过不许在中断时还原、冲掉按设计保留的 DNS64）
reg_tmp() { [[ -n "${1:-}" ]] && _TMP_PATHS+=("$1"); return 0; }
cleanup_tmp() {
  local _p
  for _p in "${_TMP_PATHS[@]:-}"; do
    [[ -n "$_p" ]] && rm -rf "$_p" 2>/dev/null
  done
  return 0
}
on_interrupt() {
  cleanup_tmp
  if [[ "${_RESOLV_CHANGED:-0}" == "1" && -n "${RESOLV_CONF:-}" && -f "${RESOLV_CONF}.sbox-bak" ]]; then
    cp -f "${RESOLV_CONF}.sbox-bak" "$RESOLV_CONF" 2>/dev/null || true
    rm -f "${RESOLV_CONF}.sbox-bak"
    echo "[信息] 已还原装机时备份的原始 DNS 配置（resolv.conf）" >&2
  fi
  exit "${1:-130}"
}

# 并发锁（2026-12-15 深测修复）：安装/菜单/卸载等写操作互斥，防两个
# sbc 会话 last-writer-wins、.bak 互覆。锁 fd 9 无 CLOEXEC：nohup 守护
# 与探针进程拉起处一律 9>&-，防子进程继承持锁自锁（第四版深测 R3）。
# flock 不存在时降级无锁（不
# 阻塞功能）；锁 fd 在菜单更新脚本 exec 前手动关闭（见 do_menu）
acquire_lock() {
  command -v flock >/dev/null 2>&1 || return 0
  local _lock="/run/lock/sing-box-coexist.lock"
  [[ -d /run/lock ]] || _lock="/tmp/sing-box-coexist.lock"
  exec 9>"$_lock" || return 0
  if ! flock -n 9; then
    echo "[错误] 已有另一个 sing-box-coexist 进程在运行（安装/菜单/卸载互斥），请等它结束后再试" >&2
    exit 1
  fi
}

#----------------------------- 1. 系统识别 -----------------------------------
detect_os() {
  if [[ -f /etc/os-release ]]; then
    . /etc/os-release
    OS_ID="${ID:-unknown}"
  else
    OS_ID="unknown"
  fi
  if command -v apt-get >/dev/null 2>&1; then PKG="apt"
  elif command -v dnf >/dev/null 2>&1; then PKG="dnf"
  elif command -v yum >/dev/null 2>&1; then PKG="yum"
  elif command -v apk >/dev/null 2>&1; then PKG="apk"
  else echo "[错误] 不支持的系统：找不到 apt/dnf/yum/apk"; exit 1; fi
  echo "[信息] 系统：${OS_ID}，包管理器：${PKG}"
}

detect_arch() {
  case "$(uname -m)" in
    x86_64)  ARCH="amd64" ;;
    aarch64) ARCH="arm64" ;;
    *) echo "[错误] 不支持的架构：$(uname -m)（本脚本仅支持 amd64 / arm64）"; exit 1 ;;
  esac
  echo "[信息] 架构：${ARCH}"
}

check_memory() {
  local mem_kb swap_kb
  mem_kb=$(awk '/^MemTotal:/{print $2}' /proc/meminfo 2>/dev/null || echo 0)
  swap_kb=$(awk '/^SwapTotal:/{print $2}' /proc/meminfo 2>/dev/null || echo 0)
  if [ "$mem_kb" -gt 0 ] && [ "$mem_kb" -lt 1048576 ] && [ "$swap_kb" -eq 0 ]; then
    echo "[警告] 内存较小 ($((mem_kb / 1024))M) 且无 swap，装依赖时包管理器可能 OOM 卡死"
    echo "[警告] 建议先加 swap 后再装；继续安装…"
  fi
}

install_deps() {
  local need="" pkgs="" c
  command -v curl >/dev/null 2>&1 || need="$need curl"
  command -v jq >/dev/null 2>&1 || need="$need jq"
  command -v openssl >/dev/null 2>&1 || need="$need openssl"
  command -v sha256sum >/dev/null 2>&1 || need="$need sha256sum"
  command -v tar >/dev/null 2>&1 || need="$need tar"
  command -v ip >/dev/null 2>&1 || need="$need iproute"
  command -v crontab >/dev/null 2>&1 || need="$need cron"
  if [[ -z "${need// }" ]]; then
    echo "[信息] 依赖已齐全，跳过安装"
    return 0
  fi
  echo "[信息] 安装缺失依赖：$need …"
  case "$PKG" in
    apt) apt-get update -y >/dev/null 2>&1 || true
         pkgs=""
         for c in $need; do
           case "$c" in
             iproute) pkgs="$pkgs iproute2" ;;
             cron) pkgs="$pkgs cron" ;;
             sha256sum) pkgs="$pkgs coreutils" ;;
             *) pkgs="$pkgs $c" ;;
           esac
         done
         DEBIAN_FRONTEND=noninteractive apt-get install -y $pkgs ca-certificates >/dev/null 2>&1 || true ;;
    dnf|yum) pkgs=""
         for c in $need; do
           case "$c" in
             iproute) pkgs="$pkgs iproute" ;;
             cron) pkgs="$pkgs cronie" ;;
             sha256sum) pkgs="$pkgs coreutils" ;;
             *) pkgs="$pkgs $c" ;;
           esac
         done
         $PKG install -y $pkgs >/dev/null 2>&1 || true ;;
    apk) pkgs=""
         for c in $need; do
           case "$c" in
             iproute) pkgs="$pkgs iproute2" ;;
             cron) pkgs="$pkgs dcron" ;;
             sha256sum) pkgs="$pkgs coreutils" ;;
             *) pkgs="$pkgs $c" ;;
           esac
         done
         apk add --no-cache $pkgs ca-certificates >/dev/null 2>&1 || true ;;
  esac
  # 装后逐个复检、缺谁报谁：只查 curl/jq 会让缺 sha256sum 时误报「核心
  # 校验不通过」、缺 crontab 时自启静默失效，报错离根因很远
  local missing="" c2
  for c2 in curl jq openssl sha256sum tar crontab; do
    command -v "$c2" >/dev/null 2>&1 || missing="$missing $c2"
  done
  command -v ip >/dev/null 2>&1 || missing="$missing iproute(ip)"
  if [[ -n "${missing// }" ]]; then
    echo "[错误] 以下依赖安装后仍缺失：$missing ——请手动装好后重跑安装（缺 crontab 时 @reboot 自启不可用、缺 sha256sum 时核心无法校验）"
    exit 1
  fi
  echo "[信息] 依赖已全部就位"
}

check_container() {
  if [[ -f /.dockerenv ]] || { command -v systemd-detect-virt >/dev/null 2>&1 && systemd-detect-virt --container >/dev/null 2>&1; }; then
    echo "[提示] 检测到容器环境：开机自启在容器中通常不生效，本次安装只保证容器运行期间可用"
    echo "[提示] 本脚本面向普通服务器：端口须由本机自由监听；端口由平台分配的沙盒环境不适用（请用同仓 node-auto 一类运行时方案）"
  fi
}

#----------------------------- 2. GitHub 可达性（纯 IPv6 绕行） ----------------
RESOLV_CONF="${RESOLV_CONF:-/etc/resolv.conf}"
DNS64_SERVERS=("2a01:4f8:c2c:123f::1" "2a01:4ff:f0:9876::1" "2a01:4f9:c010:3f02::1")
_GH_OK=""

gh_probe() {
  # 两个入口任一通就算可达：个别环境（如某些沙盒）只挡 api.github.com
  # 子域、github.com 本体与 Release 下载反而是通的，只探一个会误报「直连
  # 不通」吓到用户（2026-11-24 sbx 实测）。判据是「拿到了 HTTP 响应」
  # （非 000）：403/451 这类也是 GitHub/代理给的真响应，链路本身是通的，
  # 后续下载环节自有成败判断，这里只测可达性。第二入口缩短超时：
  # 第一个入口已耗过一轮，第二个还慢吞吞串行等满最坏要拖 ~24 秒
  local code url max
  for url in https://api.github.com https://github.com; do
    max=12; [[ "$url" == "https://github.com" ]] && max=6
    code=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time "$max" "$url" 2>/dev/null) || true
    [[ -n "$code" && "$code" != "000" ]] && return 0
  done
  return 1
}

ensure_github() {
  [[ "$_GH_OK" == "1" ]] && return 0
  if gh_probe; then _GH_OK=1; return 0; fi
  echo "[信息] GitHub 直连不通，检测是否为纯 IPv6 / IPv4 出站异常环境…" >&2
  if ! curl -6 -fsS --connect-timeout 5 --max-time 10 https://www.cloudflare.com/cdn-cgi/trace >/dev/null 2>&1; then
    echo "[警告] 本机也没有 IPv6 出站，无法自动绕行到 GitHub。" >&2
    echo "[警告] 可手动把核心二进制预置到 $SB_DIR/sing-box 后重跑安装（脚本会跳过下载）。" >&2
    return 1
  fi
  # 门控：本机有 IPv4 出站时，GitHub 不通多半是临时故障/被单独限流等与
  # 地址族无关的原因——绝不为此把全系统 DNS 换成 NAT64 解析器（双栈机
  # 上 GitHub 抖一下就触发、换完还永久保留、连带改变全机解析顺序）。
  # 只有真·无 IPv4 出站（纯 IPv6 或 v4 出站损坏）才走下面的 DNS64 绕行
  if ! no_v4_egress; then
    echo "[警告] 本机有 IPv4 出站，GitHub 不通应与地址族无关（临时故障/限流），不修改系统 DNS。" >&2
    echo "[警告] 请稍后重试安装；若持续不通，可手动把核心二进制预置到 $SB_DIR/sing-box 后重跑（脚本会跳过下载）。" >&2
    return 1
  fi
  local s
  for s in "${DNS64_SERVERS[@]}"; do
    if grep -qF "$s" "$RESOLV_CONF" 2>/dev/null; then
      echo "[警告] 已在使用公共 DNS64 但 GitHub 仍不可达，本次不重复修改 DNS。" >&2
      return 1
    fi
  done
  if [[ -L "$RESOLV_CONF" ]] && readlink "$RESOLV_CONF" 2>/dev/null | grep -q "systemd/resolve"; then
    echo "[警告] resolv.conf 由 systemd-resolved 托管，无法自动切换 DNS64；请手动改上行 DNS 后重试。" >&2
    return 1
  fi
  [[ -w "$RESOLV_CONF" ]] || { echo "[警告] $RESOLV_CONF 不可写，无法自动切换 DNS64。" >&2; return 1; }
  local bak="${RESOLV_CONF}.sbox-bak"
  [[ -f "$bak" ]] || cp -L "$RESOLV_CONF" "$bak" 2>/dev/null || true
  echo "[信息] 引导：切换 DNS 到公共 DNS64（nat64.net），经 NAT64 绕行访问 GitHub…" >&2
  { for s in "${DNS64_SERVERS[@]}"; do echo "nameserver $s"; done; } > "$RESOLV_CONF" && _RESOLV_CHANGED=1
  local try
  for try in 1 2 3; do
    if gh_probe; then
      _GH_OK=1
      echo "[信息] DNS64 已生效，GitHub 可达，继续安装。原 DNS 备份在 $bak。" >&2
      return 0
    fi
    [[ "$try" -lt 3 ]] && sleep $((try * 3))
  done
  [[ -f "$bak" ]] && cp "$bak" "$RESOLV_CONF" 2>/dev/null || true
  _RESOLV_CHANGED=0
  echo "[警告] DNS64 绕行未生效，已还原 DNS；请预置二进制或检查 IPv6 线路后重试。" >&2
  return 1
}

#----------------------------- 3. 端口 ---------------------------------------
port_in_use() {
  local p="$1"
  if command -v ss >/dev/null 2>&1; then
    # 只看本地地址列（第 5 列）：整行抓「冒号+数字」会把对端地址/端口、
    # IPv6 地址段里的数字也算进来，误报占用、害随机端口白白重抽
    ss -tunlp 2>/dev/null | awk '{print $5}' | grep -Eo ':[0-9]+$' | grep -qx ":$p" && return 0
    return 1
  fi
  # ss 缺失时回退 /proc/net：本地地址列的端口是十六进制。恒判空闲会让
  # 随机端口抽中已监听口、直到服务启动 bind 失败才炸，报错离根因很远
  local _hex _f
  _hex=$(printf '%04X' "$p" 2>/dev/null || true)
  [[ -n "$_hex" ]] || return 1
  for _f in /proc/net/tcp /proc/net/tcp6 /proc/net/udp /proc/net/udp6; do
    [[ -r "$_f" ]] || continue
    if awk -v h="$_hex" '{split($2,a,":"); if (a[2]==h) found=1} END{exit !found}' "$_f" 2>/dev/null; then
      return 0
    fi
  done
  return 1
}

rand_port() {
  # 参数 $1：已分配端口列表（空格分隔，如 " 12345 23456 "），避免连抽时互相撞号：
  # 连抽的端口在写配置/启动服务前都还没监听，port_in_use 查不到彼此，必须靠这份列表互斥
  # 无参调用时 $1 未绑定，set -u 下会直接炸，用 ${1:-} 容错
  local allocated="${1:-}" p tries=0
  while (( tries < 100 )); do
    p=$(( (RANDOM * 32768 + RANDOM) % 50001 + 10000 ))
    if [[ "$allocated" != *" $p "* ]] && ! port_in_use "$p"; then echo "$p"; return 0; fi
    tries=$((tries + 1))
  done
  echo "[错误] 无法分配随机空闲端口" >&2
  return 1
}

#----------------------------- 4. 受限容器自适应 ------------------------------
restricted_net_nameserver() {
  local _ns=""
  if [[ -r /etc/resolv.conf ]]; then
    _ns=$(awk '$1=="nameserver" {print $2; exit}' /etc/resolv.conf 2>/dev/null || true)
  fi
  [[ -n "$_ns" ]] || _ns="127.0.0.53"
  printf '%s\n' "$_ns"
}

restricted_net_dev() {
  ip route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}'
}

# 三项指纹同时成立才算受限：①OpenVZ ②默认路由 dev 以 venet 开头 ③默认路由无网关
restricted_net_env() {
  local _ovz=0
  if command -v systemd-detect-virt >/dev/null 2>&1 \
     && [[ "$(systemd-detect-virt 2>/dev/null || true)" == "openvz" ]]; then
    _ovz=1
  fi
  [[ -e /proc/user_beancounters ]] && _ovz=1
  (( _ovz == 1 )) || return 1
  command -v ip >/dev/null 2>&1 || return 1
  local _dev
  _dev=$(restricted_net_dev)
  [[ "$_dev" == venet* ]] || return 1
  local _def
  _def=$(ip route show default 2>/dev/null | head -n 1)
  [[ -n "$_def" && "$_def" != *" via "* ]] || return 1
  return 0
}

# 无 IPv6 出口检测：无全局 IPv6 地址、且无 IPv6 默认路由才判真。纯结构判断、
# 不发包探测；命令缺失一律判假（宁可漏报不可误报，与受限检测同一口径）。
# 已知局限：纯结构判断分不出「有地址有路由但上游已断」、ULA-only 这类
# 半通状态，误判方向是漏报（不启用自适应、退回默认行为），不做发包探测。
# 背景（2026-11-19 实测）：这类机器（如部分云厂商的纯 IPv4 实例）没有 IPv6
# 出口，客户端发来的 IPv6 目标连接必然 network unreachable——手机等客户端
# 自带 IPv6、常把域名解析成 v6 地址直发过来，失败后未必回落 v4，体感就是
# 「节点时好时坏」；而安装时的历次验证用的都是域名目标（解析走 v4），验不出。
no_v6_egress() {
  command -v ip >/dev/null 2>&1 || return 1
  if ip -6 addr show scope global 2>/dev/null | grep -q 'inet6'; then return 1; fi
  if [[ -n "$(ip -6 route show default 2>/dev/null)" ]]; then return 1; fi
  return 0
}

# 无 IPv4 出口检测：无 IPv4 默认路由、且无全局 IPv4 地址才判真（纯结构
# 判断、不发包；命令缺失判假）。这类机器（纯 IPv6）上 IPv4 字面目标没有
# 任何直达路径，配置里必须显式处理，否则就是裸拨干等 unreachable。
no_v4_egress() {
  command -v ip >/dev/null 2>&1 || return 1
  if [[ -n "$(ip -4 route show default 2>/dev/null)" ]]; then return 1; fi
  if ip -4 addr show scope global 2>/dev/null | grep -q 'inet '; then return 1; fi
  return 0
}

# 外部解析首选（2026-12-14 Bai 定：安装时脚本自己判断、不让用户选）：
# 背景是受限容器分支把 dns 指向系统解析（127.0.0.53），Ubuntu 的
# systemd-resolved 上游一抖就闩死 SERVFAIL 不自愈（同类机器 11 天犯
# 两回），sing-box 的 dns.final 又不是失败回退、多加服务器救不了——
# 治法只能是生成配置时就绕开系统解析、直连外部解析器。前提是外部
# UDP 53 真通：少数机房封外部 DNS，无条件写死会装完即假死，故写
# 配置前先探活，两家外部都不通才回落原有内部逻辑（受限→系统
# nameserver、无 v6 出口→local、纯 v6 无 WARP→DNS64 不变）。
EXT_DNS_V4=("1.1.1.1" "9.9.9.9")                        # Cloudflare / Quad9
EXT_DNS_V6=("2606:4700:4700::1111" "2620:fe::fe")      # Cloudflare / Quad9
_DNS_EXT_PICKED=""
_DNS_EXT_DONE=0
_DNS_PICK_AT=-100000

# 向 $1 的 UDP 53 发一发最小 DNS 查询（example.com，$2=A/AAAA），
# 收到合法应答（ID 对上、QR=1、rcode=0、至少一条答案）才算通。
# 用 bash 自带 /dev/udp + coreutils 的 dd/od/timeout：不假设
# dig/nslookup/python3 存在（脚本依赖清单里没有它们），而 bash 与
# coreutils 是脚本运行的前提（timeout 已在 wgcf 处用）。工具缺失、
# 网络不可达、超时一律判不通——误判方向是回落内部解析，不会把
# 机器写成假死。单次超时 3 秒，两家串行最坏约 6 秒，不卡安装。
dns_probe_udp() {
  local _server="$1" _qtype="$2" _qt _hex
  command -v dd >/dev/null 2>&1 && command -v od >/dev/null 2>&1 \
    && command -v timeout >/dev/null 2>&1 || return 1
  if [[ "$_qtype" == "AAAA" ]]; then _qt='\x00\x1c'; else _qt='\x00\x01'; fi
  _hex=$(
    exec 2>/dev/null
    exec 3<>"/dev/udp/$_server/53" || exit 1
    printf '\x5a\xa5\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x07example\x03com\x00'"$_qt"'\x00\x01' >&3 || exit 1
    timeout 3 dd bs=512 count=1 <&3 2>/dev/null | od -An -tx1 | tr -d ' \n'
  ) 2>/dev/null || return 1
  # 应答头 12 字节：ID=5aa5、flags 第 1 字节高位 QR=1、第 2 字节
  # 低四位 rcode=0、ancount（第 7-8 字节）非零
  [[ ${#_hex} -ge 24 ]] || return 1
  [[ "${_hex:0:4}" == "5aa5" ]] || return 1
  (( (16#${_hex:4:2} & 16#80) != 0 )) || return 1
  (( (16#${_hex:6:2} & 16#0f) == 0 )) || return 1
  [[ "${_hex:12:4}" != "0000" ]] || return 1
  return 0
}

# 选外部解析器：按地址族探（无 v4 出口探 v6 名单、其余探 v4 名单），
# 一家通即用之，两家不通 _DNS_EXT_PICKED 留空表示回落内部。
# 结果缓存于全局变量：restricted_net_tail 在 $(...) 子 shell 里被
# 调用、缓存写不回父 shell，故 write_config / warp_write_probe_config
# 先在主 shell 预热本函数，子 shell 继承结果、不重复探；没预热到
# 的路径由 tail 内自行探（至多多探一轮，无副作用）。同一进程内
# 只探一次：菜单里多次重写配置复用同一选择，网络中途变化不重判。
dns_external_pick() {
  (( _DNS_EXT_DONE == 1 )) && return 0
  _DNS_EXT_DONE=1
  _DNS_PICK_AT=$SECONDS
  local _s
  if no_v4_egress; then
    for _s in "${EXT_DNS_V6[@]}"; do
      if dns_probe_udp "$_s" AAAA; then _DNS_EXT_PICKED="$_s"; break; fi
    done
  else
    for _s in "${EXT_DNS_V4[@]}"; do
      if dns_probe_udp "$_s" A; then _DNS_EXT_PICKED="$_s"; break; fi
    done
  fi
  if [[ -n "$_DNS_EXT_PICKED" ]]; then
    echo "[信息] DNS 解析：外部解析器 $_DNS_EXT_PICKED 可达，配置直连外部解析（绕开系统解析）" >&2
  else
    echo "[信息] DNS 解析：外部解析器不可达，回落内部解析（系统/local/DNS64 按环境自适应）" >&2
  fi
}

# 当前配置实际用的 DNS 模式一行描述（2026-12-15 评测建议最低成本
# 版）：外部解析单点钉死、无失败回退是已知设计取舍，先让使用者在
# 安装完成信息（print_links）与菜单状态行一眼看清当前走哪条解析、
# 解析器是谁，排障不用翻 sb.json。读现行 sb.json 的 dns 段判定
# （配置才是事实，不看探活缓存）；无 dns 段 = 核心默认 local。
dns_mode_desc() {
  local _cfg="$SB_DIR/sb.json" _srv="" _tag="" _have_jq=0
  if [[ -f "$_cfg" ]]; then
    # 只在 dns 段内取 server/tag：全文件第一个 "server" 是 Reality
    # 握手目标（apple.com），取错会把 DNS 模式报成假地址。jq 优先
    # （重启重探改写后的配置是 jq 多行格式，单行 sed 取不到），
    # 无 jq 时回落 sed/grep，且空格放宽（2026-12-15 第二版评测修复：
    # 用户手改/压缩过的紧凑 JSON 是 "tag":"ext" 无空格，旧 grep 带
    # 空格匹配会误报内部解析；server 的 sed 同理放宽）
    if command -v jq >/dev/null 2>&1; then
      _have_jq=1
      # 以 dns.final 指向的服务器为准（servers[0] 可能不是实际出口，
      # 两向都曾报错，第四版深测）；无 final 才取 servers[0]
      local _final
      _final=$(jq -r '.dns.final // ""' "$_cfg" 2>/dev/null || true)
      if [[ -n "$_final" ]]; then
        _srv=$(jq -r --arg f "$_final" '(.dns.servers[] | select(.tag == $f) | .server) // ""' "$_cfg" 2>/dev/null || true)
        _tag="$_final"
      else
        _srv=$(jq -r '.dns.servers[0].server // ""' "$_cfg" 2>/dev/null || true)
        _tag=$(jq -r '.dns.servers[0].tag // ""' "$_cfg" 2>/dev/null || true)
      fi
    fi
    if [[ -z "$_srv" ]]; then
      _srv=$(sed -n 's/.*"dns":.*"server": *"\([^"]*\)".*/\1/p' "$_cfg" 2>/dev/null | head -n 1)
    fi
    if (( _have_jq == 0 )); then
      # 无 jq 才 grep 全文找 tag（有 jq 时以 jq 取值为准，配置无 dns
      # 段就如实报 local，不让别处的同名 tag 冒充）
      local _fin
      _fin=$(sed -n 's/.*"dns":.*"final": *"\([a-z0-9_-]*\)".*/\1/p' "$_cfg" 2>/dev/null | head -n 1)
      if [[ -n "$_fin" ]]; then _tag="$_fin"
      elif grep -q '"tag": *"ext"' "$_cfg" 2>/dev/null; then _tag="ext"
      elif grep -q '"tag": *"dns64"' "$_cfg" 2>/dev/null; then _tag="dns64"
      elif grep -q '"tag": *"sys"' "$_cfg" 2>/dev/null; then _tag="sys"
      fi
    fi
    case "$_tag" in
      ext)   printf '外部解析器 %s（直连，绕开系统解析）' "${_srv:-未知}"; return 0 ;;
      dns64) printf 'DNS64 %s（纯 IPv6 合成解析）' "${_srv:-未知}"; return 0 ;;
      sys)   printf '内部系统解析 %s' "${_srv:-未知}"; return 0 ;;
    esac
  fi
  printf '内部解析（系统 local）'
}

# 服务重启时重探 DNS（2026-12-15 Bai 定：默认外部、外部不行内部要
# 全程贯彻，不只安装那一刻）：安装时探通外部就把解析器钉进配置，
# 之后机房封外部 UDP 53 或该 anycast 出问题，配置不会自愈、全域名
# 解析静默假死（外部评测报告单点钉死提醒）。治法：每次服务重启前
# 真探一轮——现行外部且仍通保持不动；现行外部不通但名单另一家通，
# 换那家；两家都不通改回内部（受限→系统 nameserver、其余→local，
# 与 restricted_net_tail 回落口径一致）；现行内部而外部已通，切回
# 外部（贯彻首选）。纯 IPv6 且 WARP 未兜底（DNS64 分支）永不切换、
# 连探都不探，保 AAAA 合成。失败方向安全：探活工具缺失、配置读不
# 出、改写校验不过，一律保持现状，绝不把能用的改成假死；本函数
# 恒返回 0，不阻断重启。刚写完配置（探活在 120 秒内）不重复探：
# 安装/菜单写操作后紧跟的重启吃的是同一轮探活结果，独立重启
# （菜单重启、更新核心、回滚）才真探，不吃安装时缓存。
dns_reprobe_on_restart() {
  local _cfg="$SB_DIR/sb.json"
  [[ -f "$_cfg" ]] || return 0
  command -v jq >/dev/null 2>&1 || return 0
  # 探活工具缺失时探什么都判不通，会把好好的外部误切内部：保持现状
  command -v dd >/dev/null 2>&1 && command -v od >/dev/null 2>&1 \
    && command -v timeout >/dev/null 2>&1 || return 0
  if (( _DNS_EXT_DONE == 1 && SECONDS - _DNS_PICK_AT < 120 )); then
    return 0
  fi
  local _tag _srv _strategy
  # 与 dns_mode_desc 同口径：以 dns.final 指向的服务器为准，无 final
  # 才取 servers[0]（只看 servers[0] 曾两向误判现行模式）
  _tag=$(jq -r '.dns.final // .dns.servers[0].tag // ""' "$_cfg" 2>/dev/null) || return 0
  _srv=$(jq -r --arg f "$_tag" '((.dns.servers // [])[] | select(.tag == $f) | .server) // .dns.servers[0].server // ""' "$_cfg" 2>/dev/null) || return 0
  _strategy=$(jq -r '.route.default_domain_resolver.strategy // ""' "$_cfg" 2>/dev/null) || _strategy=""
  # DNS64 分支永不切换；纯 v6 且 WARP 未开启同理（现行配置哪怕不是
  # dns64 tag 也不动，普通外部解析顶替不了 AAAA 合成）
  [[ "$_tag" == "dns64" ]] && return 0
  local _warp_mode=""
  if [[ -f "$WARP_ENV_FILE" ]]; then
    _warp_mode=$(grep '^WARP_MODE=' "$WARP_ENV_FILE" 2>/dev/null | cut -d'"' -f2 || true)
  fi
  if no_v4_egress && [[ "$_warp_mode" != "ipv4" && "$_warp_mode" != "all" ]]; then
    return 0
  fi
  # 按地址族定名单与查询型；现行外部解析器排第一探（通了就保持，
  # 不为换一家而换），再探名单其余
  local _qtype=A _list=()
  if no_v4_egress; then _qtype=AAAA; _list=("${EXT_DNS_V6[@]}"); else _list=("${EXT_DNS_V4[@]}"); fi
  local _order=() _s
  if [[ "$_tag" == "ext" && -n "$_srv" ]]; then _order+=("$_srv"); fi
  for _s in "${_list[@]}"; do
    [[ "$_s" == "$_srv" && "$_tag" == "ext" ]] || _order+=("$_s")
  done
  local _picked=""
  for _s in "${_order[@]}"; do
    if dns_probe_udp "$_s" "$_qtype"; then _picked="$_s"; break; fi
  done
  # 目标形态：外部通→ext；不通→内部（受限 sys、其余 local）
  local _new_tag _new_srv="" _new_type=udp
  if [[ -n "$_picked" ]]; then
    _new_tag=ext; _new_srv="$_picked"
  elif restricted_net_env; then
    _new_tag=sys; _new_srv=$(restricted_net_nameserver)
  else
    _new_tag=local; _new_type=local
  fi
  # 与现行一致就不动配置（无 dns 段的正常机器现行即 local 口径）
  if [[ "$_tag" == "$_new_tag" && "$_srv" == "$_new_srv" ]]; then
    _DNS_EXT_PICKED="$_picked"; _DNS_EXT_DONE=1; _DNS_PICK_AT=$SECONDS
    return 0
  fi
  if [[ -z "$_tag" && "$_new_tag" == "local" ]]; then
    _DNS_EXT_PICKED=""; _DNS_EXT_DONE=1; _DNS_PICK_AT=$SECONDS
    return 0
  fi
  # 解析策略沿用现行；现行没有时按环境补（与 restricted_net_tail
  # 同口径：无 v6 出口 ipv4_only、纯 v6+WARP prefer_ipv6、双栈不写）
  if [[ -z "$_strategy" ]]; then
    if no_v6_egress; then _strategy=ipv4_only
    elif no_v4_egress; then _strategy=prefer_ipv6; fi
  fi
  # 原子改写：jq 只动 dns 段与 default_domain_resolver 指向，临时
  # 文件校验（JSON 合法 + 有核心时 sing-box check）通过才 mv 覆盖，
  # 改前留一份 sb.json.dns-bak 可回滚；任一步失败保持原配置
  local _tmp="$_cfg.tmp.$$" _had_route; reg_tmp "$_tmp"
  _had_route=$(jq -r 'if .route then 1 else 0 end' "$_cfg" 2>/dev/null) || return 0
  if ! jq --arg tag "$_new_tag" --arg srv "$_new_srv" --arg typ "$_new_type" \
        --arg strategy "$_strategy" --argjson had_route "$_had_route" '
      .dns = {servers: [({type: $typ, tag: $tag}
                          + (if $srv == "" then {} else {server: $srv} end))],
              final: $tag}
      | .route.default_domain_resolver =
          ({server: $tag}
           + (if $strategy == "" then {} else {strategy: $strategy} end))
      | if $had_route == 0 then .route.final = "direct" else . end
    ' "$_cfg" > "$_tmp" 2>/dev/null; then
    rm -f "$_tmp"; return 0
  fi
  chmod 600 "$_tmp" 2>/dev/null || true
  if ! jq -e . "$_tmp" >/dev/null 2>&1; then rm -f "$_tmp"; return 0; fi
  if [[ -x "$SB_DIR/sing-box" ]] \
     && ! "$SB_DIR/sing-box" check -c "$_tmp" >/dev/null 2>&1; then
    rm -f "$_tmp"
    echo "[警告] DNS 重探切换后的配置校验未通过，保持原 DNS 配置不变" >&2
    return 0
  fi
  cp -f "$_cfg" "$_cfg.dns-bak" 2>/dev/null || true
  chmod 600 "$_cfg.dns-bak" 2>/dev/null || true
  if ! mv -f "$_tmp" "$_cfg"; then rm -f "$_tmp"; return 0; fi
  _DNS_EXT_PICKED="$_picked"; _DNS_EXT_DONE=1; _DNS_PICK_AT=$SECONDS
  if [[ "$_new_tag" == "ext" ]]; then
    echo "[信息] DNS 已切换为外部解析器 $_new_srv（重启重探：外部解析可达，首选外部）"
  else
    echo "[信息] DNS 已回落内部解析（重启重探：外部解析器均不可达）"
  fi
  return 0
}

# 给配置追加的顶层 dns + route 段；外部解析可达时正常机器也写 dns 段
# （直连外部）；外部不可达且三类自适应都没命中时输出空、与旧版一致。
# 三类可叠加、共用同一个 dns/route 对象：
#  ① 受限网络（restricted_net_env）：dns 走普通 UDP 指向系统解析（type
#     "local" 在受限环境实测无效），route 关接口探测并写死默认网卡；
#  ② 无 IPv6 出口（no_v6_egress）：默认解析策略 ipv4_only（域名不再解析出
#     v6），并给 IPv6 目标加 reject 规则，让客户端立刻失败回落 v4、不干等；
#  ③ 无 IPv4 出口（no_v4_egress，纯 IPv6 机）且 WARP 未兜底时：dns 显式
#     写 DNS64 服务器（域名解析与 AAAA 合成由配置自证，不依赖宿主机
#     resolv.conf 是否恰好带 DNS64），IPv4 目标加 reject 规则快速失败——
#     不处理就是 direct 裸拨无 v4 路由、干等 unreachable 的「假连接」。
# $1 可选：调用方既有的 route 内字段（如 WARP 的 final/rules），非空时并入
# 同一个 route 对象，避免顶层出现两个 "route" 键。$1 已带 rules 时不再
# 叠加 reject 规则（由调用方的 rules 处理）；$1 带 final: warp 时 v4/v6
# 目标都落 WARP，③ 不启用、② 的 reject 也不叠。② 在 WARP ipv4 模式下
# 照常启用（无 v6 出口时域名靠它的 ipv4_only 策略只解析出 v4 再经 WARP
# 出去，靠全局 WARP_MODE 与 all 模式区分）。
restricted_net_tail() {
  local _extra="${1:-}"
  local _restricted=0 _nov6=0 _nov4=0
  if restricted_net_env; then _restricted=1; fi
  if no_v6_egress; then
    if [[ "$_extra" != *'"final": "warp"'* || "${WARP_MODE:-off}" != "all" ]]; then _nov6=1; fi
  fi
  if no_v4_egress && [[ "$_extra" != *'"final": "warp"'* ]]; then _nov4=1; fi
  # 外部解析首选；纯 v6 且 WARP 未兜底（_nov4）时例外——普通外部
  # 解析没有 DNS64 的 AAAA 合成，改了纯 v4 域名就无路，该分支
  # 保持 DNS64 不变、连探都不探。受限容器同理：_nov4 成立时
  # 系统 nameserver 往往就是上游 DNS64，不拿普通外部解析顶替。
  local _ext=""
  if (( _nov4 == 0 )); then
    dns_external_pick
    _ext="$_DNS_EXT_PICKED"
  fi
  if (( _restricted == 0 && _nov6 == 0 && _nov4 == 0 )) && [[ -z "$_ext" ]]; then
    return 0
  fi
  local _route="" _dns="" _rules=""
  # reject 规则统一在此拼装：调用方已带 rules 时不叠加
  if [[ "$_extra" != *'"rules"'* ]]; then
    if (( _nov6 == 1 )) && [[ "$_extra" != *'"final": "warp"'* ]]; then
      _rules="{\"ip_version\": 6, \"action\": \"reject\"}"
    fi
    if (( _nov4 == 1 )); then
      [[ -n "$_rules" ]] && _rules="$_rules, "
      _rules="${_rules}{\"ip_version\": 4, \"action\": \"reject\"}"
    fi
  fi
  if [[ -n "$_ext" ]]; then
    # 外部解析：dns 直连外部 udp；受限容器的 route 接口写死照旧
    # （那是拨号层的事，与解析器选谁无关）。解析策略沿用各分支
    # 原口径：无 v6 出口 ipv4_only、纯 v6（WARP 兜底）prefer_ipv6、
    # 正常双栈不写 strategy（核心默认，不改变既有解析偏好）
    _dns="\"dns\": {\"servers\": [{\"type\": \"udp\", \"server\": \"$_ext\", \"tag\": \"ext\"}], \"final\": \"ext\"}"
    if (( _restricted == 1 )); then
      local _dev
      _dev=$(restricted_net_dev)
      _route="\"auto_detect_interface\": false"
      if [[ -n "$_dev" ]]; then _route="$_route, \"default_interface\": \"$_dev\""; fi
    fi
    local _resolver="\"default_domain_resolver\": {\"server\": \"ext\""
    if (( _nov6 == 1 )); then
      _resolver="$_resolver, \"strategy\": \"ipv4_only\""
    elif no_v4_egress; then
      _resolver="$_resolver, \"strategy\": \"prefer_ipv6\""
    fi
    _resolver="$_resolver}"
    if [[ -n "$_route" ]]; then _route="$_route, $_resolver"; else _route="$_resolver"; fi
  elif (( _restricted == 1 )); then
    local _ns _dev
    _ns=$(restricted_net_nameserver)
    _dev=$(restricted_net_dev)
    _route="\"auto_detect_interface\": false"
    if [[ -n "$_dev" ]]; then _route="$_route, \"default_interface\": \"$_dev\""; fi
    _dns="\"dns\": {\"servers\": [{\"type\": \"udp\", \"server\": \"$_ns\", \"tag\": \"sys\"}], \"final\": \"sys\"}"
    if (( _nov6 == 1 )); then
      _route="$_route, \"default_domain_resolver\": {\"server\": \"sys\", \"strategy\": \"ipv4_only\"}"
    fi
  elif (( _nov4 == 1 )); then
    # 纯 IPv6：dns 显式走公共 DNS64（与 ensure_github 引导用的同一组），
    # AAAA 合成不依赖宿主机解析器；默认解析器也指它并优先 IPv6
    _dns="\"dns\": {\"servers\": [{\"type\": \"udp\", \"server\": \"${DNS64_SERVERS[0]}\", \"tag\": \"dns64\"}], \"final\": \"dns64\"}"
    _route="\"default_domain_resolver\": {\"server\": \"dns64\", \"strategy\": \"prefer_ipv6\"}"
  else
    _dns="\"dns\": {\"servers\": [{\"type\": \"local\", \"tag\": \"local\"}]}"
    _route="\"default_domain_resolver\": {\"server\": \"local\", \"strategy\": \"ipv4_only\"}"
  fi
  if [[ -n "$_rules" ]]; then _route="$_route, \"rules\": [$_rules]"; fi
  if [[ -n "$_extra" ]]; then _route="$_route, $_extra"; fi
  if (( _restricted == 0 )) && [[ -z "$_extra" ]] \
     && { (( _nov6 == 1 || _nov4 == 1 )) || [[ -n "$_ext" ]]; }; then
    _route="$_route, \"final\": \"direct\""
  fi
  printf ',\n  %s,\n  "route": {%s}' "$_dns" "$_route"
}

#----------------------------- 5. 官方核心 -----------------------------------
core_asset() { echo "sing-box-$1-linux-${ARCH}.tar.gz"; }
core_dirname() { echo "sing-box-$1-linux-${ARCH}"; }

# 取 GitHub Release 资产的官方 sha256 摘要（api.github.com 为每个资产
# 公布的 digest 字段）：核心、cloudflared、wgcf 三处下载校验共用同一
# 信任锚。取不到输出空——调用方必须 fail-closed，且把「取不到摘要」
# 与「校验不通过」分开报，别让排障被带偏
gh_asset_digest() {
  local _repo="$1" _tag="$2" _asset="$3"
  curl -fsSL --proto '=https' --proto-redir '=https' --retry 2 --max-time 15 "https://api.github.com/repos/${_repo}/releases/tags/${_tag}" 2>/dev/null \
    | jq -r --arg n "$_asset" '.assets[] | select(.name == $n) | .digest // empty' 2>/dev/null \
    | sed 's/^sha256://' || true
}

# 下载指定版本官方核心并验 sha256，装到 $SB_DIR/sing-box；成功返回 0
# 官方 Release 是 tar.gz 包（内含同名目录与 sing-box 二进制），且不附
# 校验文件：改用 GitHub API 为每个资产公布的 sha256 摘要（digest）核对，
# 与原先下校验文件对照是同一强度；摘要取不到或对不上都放弃不用。
download_core() {
  local ver="$1" tmp asset want got
  # API 返回的版本号拼进下载 URL 与本地路径前先过白名单（防 ../ 逃逸）
  [[ "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "[错误] 核心版本号格式异常（「$ver」），已放弃" >&2; return 1; }
  asset=$(core_asset "$ver")
  tmp=$(mktemp -d); reg_tmp "$tmp"
  echo "[信息] 下载官方核心 v${ver}（${ARCH}）…"
  curl -fSL --proto '=https' --proto-redir '=https' --retry 2 --connect-timeout 10 --speed-limit 10240 --speed-time 30 -o "$tmp/$asset" \
    "https://github.com/${CORE_REPO}/releases/download/v${ver}/${asset}" || { rm -rf "$tmp"; return 1; }
  want=$(gh_asset_digest "$CORE_REPO" "v${ver}" "$asset")
  got=$(sha256sum "$tmp/$asset" 2>/dev/null | awk '{print $1}')
  if [[ -z "$want" ]]; then
    # 本体能下、摘要取不到是真实存在的一类环境（只挡 api 子域）：单独
    # 报「无法取得官方摘要」，别和真不匹配混成一句「校验不通过」
    echo "[错误] 无法取得核心 v${ver} 的官方 sha256 摘要（api.github.com 不可达或该资产无摘要），已放弃（未验明前绝不使用）"; rm -rf "$tmp"; return 1
  fi
  if [[ "$want" != "$got" ]]; then
    echo "[错误] 核心 sha256 校验不通过，已放弃"; rm -rf "$tmp"; return 1
  fi
  tar -xzf "$tmp/$asset" -C "$tmp" || { rm -rf "$tmp"; return 1; }
  # core.sha256 记二进制摘要（与 install_core 比对同口径）：曾记 tarball
  # 摘要却拿二进制比，恒不符、每次重跑误报篡改删核重下（第四版深测 R2）。
  # 落盘走临时名+mv：下载/校验/落盘任一步失败，旧核原样保留可用
  local _bin_sha
  _bin_sha=$(sha256sum "$tmp/$(core_dirname "$ver")/sing-box" 2>/dev/null | awk '{print $1}')
  [[ -n "$_bin_sha" ]] || { echo "[错误] 核心二进制摘要计算失败" >&2; rm -rf "$tmp"; return 1; }
  reg_tmp "$SB_DIR/sing-box.tmp.$$"
  install -m 755 "$tmp/$(core_dirname "$ver")/sing-box" "$SB_DIR/sing-box.tmp.$$" \
    || { echo "[错误] 核心二进制落盘失败（磁盘满或权限问题）" >&2; rm -f "$SB_DIR/sing-box.tmp.$$"; rm -rf "$tmp"; return 1; }
  mv -f "$SB_DIR/sing-box.tmp.$$" "$SB_DIR/sing-box" \
    || { echo "[错误] 核心二进制落盘失败（磁盘满或权限问题）" >&2; rm -f "$SB_DIR/sing-box.tmp.$$"; rm -rf "$tmp"; return 1; }
  printf '%s' "$_bin_sha" > "$SB_DIR/core.sha256" && chmod 600 "$SB_DIR/core.sha256" || true
  echo "$ver" > "$SB_DIR/core.version" || { rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
  echo "[信息] 核心 v${ver} 安装完成（sha256 校验通过）"
}

# 官方仓库最新稳定版 Release 的版本号（不带 v）；取不到返回空。
# 用 /releases/latest 只认稳定版，不会误取官方的预发布（如 1.15.0-alpha）
fetch_latest_core() {
  ensure_github || true
  local _v
  _v=$(curl -fsSL --proto '=https' --proto-redir '=https' --max-time 15 "https://api.github.com/repos/${CORE_REPO}/releases/latest" 2>/dev/null \
    | jq -r '.tag_name // empty' 2>/dev/null | sed 's/^v//' || true)
  [[ "$_v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && printf '%s' "$_v"
  return 0
}

install_core() {
  prepare_sb_dir 1 || exit 1
  if [[ -x "$SB_DIR/sing-box" ]]; then
    # 存量核心完整性：有下载时记录的 sha256 就比对，不符重新下载；
    # 无记录（预置二进制/旧版装机）明示未验，不静默当可信
    if [[ -f "$SB_DIR/core.sha256" ]]; then
      local _rec _now
      _rec=$(cat "$SB_DIR/core.sha256" 2>/dev/null || true)
      _now=$(sha256sum "$SB_DIR/sing-box" 2>/dev/null | awk '{print $1}')
      if [[ -n "$_rec" && "$_rec" != "$_now" ]]; then
        # 不先删旧核：下载失败时旧核还在、服务能起（R2）；旧版记录的是
        # tarball 摘要，升级后首次重跑必不符、重下一次自愈，属预期
        echo "[警告] 已存在的核心与记录的 sha256 不符，重新下载校验版（下载成功前旧核保留）…"
        local ver2=""
        ver2=$(fetch_latest_core)
        [[ -n "$ver2" ]] || ver2="$CORE_VERSION_DEFAULT"
        if download_core "$ver2"; then
          return 0
        fi
        echo "[警告] 核心重新下载失败，保留现有核心继续（未经完整性校验，请留意）" >&2
        return 0
      fi
    else
      echo "[信息] 核心已存在（v$(cat "$SB_DIR/core.version" 2>/dev/null || echo 未知)，无 sha256 记录、未经完整性校验），跳过下载"
      return 0
    fi
    if [[ -x "$SB_DIR/sing-box" ]]; then
      echo "[信息] 核心已存在（v$(cat "$SB_DIR/core.version" 2>/dev/null || echo 未知)，sha256 与记录一致），跳过下载"
      return 0
    fi
  fi
  local ver=""
  ver=$(fetch_latest_core)
  [[ -n "$ver" ]] || ver="$CORE_VERSION_DEFAULT"
  download_core "$ver" || { echo "[错误] 核心下载失败"; exit 1; }
}

# 版本序比较：$1 严格新于 $2 才返回 0（sort -V 语义，相等/更旧都算否）
ver_newer() {
  [[ -n "${1:-}" && -n "${2:-}" ]] || return 1
  [[ "$1" == "$2" ]] && return 1
  [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | tail -n 1)" == "$1" ]]
}

do_update_core() {
  [[ -x "$SB_DIR/sing-box" ]] || { echo "[错误] 尚未安装，无法更新核心"; return 1; }
  local cur latest
  cur=$(cat "$SB_DIR/core.version" 2>/dev/null || echo "")
  latest=$(fetch_latest_core)
  [[ -n "$latest" ]] || { echo "[错误] 获取最新核心版本失败"; return 1; }
  if [[ "$cur" == "$latest" ]]; then
    echo "[信息] 核心已是最新 v${cur}"
    return 0
  fi
  # 只升不降：本机核心比官方最新还新时（自备新版/官方回撤）不许当成
  # 「更新」把核心降级
  if ver_newer "$cur" "$latest"; then
    echo "[信息] 本机核心 v${cur} 比官方最新 v${latest} 还新，不降级"
    return 0
  fi
  echo "[信息] 核心更新：v${cur} → v${latest}"
  cp -f "$SB_DIR/sing-box" "$SB_DIR/sing-box.bak"
  if [[ -f "$SB_DIR/core.sha256" ]]; then cp -f "$SB_DIR/core.sha256" "$SB_DIR/core.sha256.bak"; else rm -f "$SB_DIR/core.sha256.bak"; fi
  if ! download_core "$latest"; then
    mv -f "$SB_DIR/sing-box.bak" "$SB_DIR/sing-box"
    if [[ -f "$SB_DIR/core.sha256.bak" ]]; then mv -f "$SB_DIR/core.sha256.bak" "$SB_DIR/core.sha256"; else rm -f "$SB_DIR/core.sha256"; fi
    echo "[错误] 新核心下载失败，已恢复旧版"
    return 1
  fi
  if [[ -f "$SB_DIR/sb.json" ]] && ! "$SB_DIR/sing-box" check -c "$SB_DIR/sb.json" >/dev/null 2>&1; then
    mv -f "$SB_DIR/sing-box.bak" "$SB_DIR/sing-box"
    if [[ -f "$SB_DIR/core.sha256.bak" ]]; then mv -f "$SB_DIR/core.sha256.bak" "$SB_DIR/core.sha256"; else rm -f "$SB_DIR/core.sha256"; fi
    echo "$cur" > "$SB_DIR/core.version"
    echo "[错误] 新核心与现有配置不兼容，已回滚到 v${cur}"
    return 1
  fi
  # 启动失败同样回滚：setup_service 失败会 exit，放子进程里挡住，
  # 否则新核心已就位、core.version 已改、服务却是死的
  if ! ( setup_service ); then
    mv -f "$SB_DIR/sing-box.bak" "$SB_DIR/sing-box"
    if [[ -f "$SB_DIR/core.sha256.bak" ]]; then mv -f "$SB_DIR/core.sha256.bak" "$SB_DIR/core.sha256"; else rm -f "$SB_DIR/core.sha256"; fi
    echo "$cur" > "$SB_DIR/core.version"
    ( setup_service ) || echo "[错误] 旧核心恢复后服务仍未启动，请手动检查"
    echo "[错误] 新核心启动失败，已回滚到 v${cur}"
    return 1
  fi
  echo "[完成] 核心已更新到 v${latest}（旧版备份在 $SB_DIR/sing-box.bak）"
}

#----------------------------- 5.5 TLS 域名（自己的域名手动加记录 / 临时域名）----
# 本脚本不要 Cloudflare 令牌、不进任何人的解析后台：想用自己的域名，
# 记录由装机人自己去面板加，脚本只负责把要加的记录打出来、再验解析
# 对不对。不要域名（或非交互安装）就用 sslip.io 临时域名 + 自签证书。

# 域名格式校验（与手动域名流程的输入校验同口径）：小写完整子域名，
# 至少带一个点。env 存回的域名复用前也要过这一关
domain_format_ok() {
  [[ "${1:-}" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]]
}

# TLS_DOMAIN 是不是用户自己的域名（不是临时 sslip、不是兜底伪装名）
is_user_domain() {
  [[ -n "${TLS_DOMAIN:-}" ]] || return 1
  [[ "$TLS_DOMAIN" != "$SNI_SELF" ]] || return 1
  [[ "$TLS_DOMAIN" != *.sslip.io ]] || return 1
  return 0
}

# IPv6 地址展开成逐段补零的标准形（小写、每段 4 位）：同一地址的压缩/
# 展开/带前导零等不同写法经此归一后可直接文本比对。非法输入原样
# 返回（调用方比对不上自然判失败）；合法的 IPv4 嵌入形先拆段再归一
ipv6_expand() {
  local _orig="$1"
  local _ip="${1#[}"; _ip="${_ip%]}"
  _ip=$(printf '%s' "$_ip" | tr 'A-F' 'a-f')
  # 入口格式守卫（2026-12-15 评测修复）：非法输入原样返回、绝不归一
  # 出一个看似合法的形去和真地址碰撞——双 ::（1::2::3 曾与 1::3
  # 归一相同）、超长段（12345::1 曾出 5 位段）、段数不对都属此类。
  # IPv4 嵌入形（::ffff:1.2.3.4）是合法写法：末段 v4 先拆成两段
  # hex 再走归一，与 ::ffff:102:304 对得上；嵌入的 v4 本身非法
  # （段 >255 等）同样原样返回。
  if [[ "$_ip" == *.* ]]; then
    if [[ "$_ip" =~ ^(.*:)([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
      local _pre="${BASH_REMATCH[1]}" _o1=$((10#${BASH_REMATCH[2]})) _o2=$((10#${BASH_REMATCH[3]})) \
            _o3=$((10#${BASH_REMATCH[4]})) _o4=$((10#${BASH_REMATCH[5]}))
      if (( _o1 > 255 || _o2 > 255 || _o3 > 255 || _o4 > 255 )); then
        printf '%s' "$_orig"; return 0
      fi
      _ip=$(printf '%s%x:%x' "$_pre" $(( _o1 * 256 + _o2 )) $(( _o3 * 256 + _o4 )))
    else
      printf '%s' "$_orig"; return 0
    fi
  fi
  local _dbl=0 _rest="$_ip"
  while [[ "$_rest" == *"::"* ]]; do _dbl=$(( _dbl + 1 )); _rest="${_rest#*::}"; done
  if (( _dbl > 1 )) || [[ "$_ip" == *":::"* ]]; then printf '%s' "$_orig"; return 0; fi
  local _head="" _tail="" _g _out="" _i
  local -a _hg=() _tg=() _all=()
  if (( _dbl == 1 )); then
    _head="${_ip%%::*}"; _tail="${_ip##*::}"
    [[ -n "$_head" ]] && IFS=':' read -ra _hg <<< "$_head"
    [[ -n "$_tail" ]] && IFS=':' read -ra _tg <<< "$_tail"
    # :: 至少压缩一段零：两侧段数合计须 ≤7
    if (( ${#_hg[@]} + ${#_tg[@]} > 7 )); then printf '%s' "$_orig"; return 0; fi
    _all=("${_hg[@]}")
    for (( _i=0; _i<8-${#_hg[@]}-${#_tg[@]}; _i++ )); do _all+=(0); done
    _all+=("${_tg[@]}")
  else
    IFS=':' read -ra _all <<< "$_ip"
    if (( ${#_all[@]} != 8 )); then printf '%s' "$_orig"; return 0; fi
  fi
  for _g in "${_all[@]}"; do
    if [[ ! "$_g" =~ ^[0-9a-f]{1,4}$ ]]; then printf '%s' "$_orig"; return 0; fi
  done
  for _g in "${_all[@]}"; do
    _g=$(printf '%04x' "0x$_g")
    _out="${_out:+$_out:}$_g"
  done
  printf '%s' "$_out"
}

# $1=DoH 回答的地址列表（每行一个） $2=期望地址：列表里有期望地址才
# 返回 0。IPv6 两边先展开归一再比（写法不同不许误判失败）；IPv4 只做
# 大小写归一后全等比对（本无歧义）
dns_answer_has() {
  local _got="$1" _want="$2" _line
  if [[ "$_want" == *:* ]]; then
    local _wn
    _wn=$(ipv6_expand "$_want")
    while IFS= read -r _line; do
      [[ -n "$_line" && "$_line" == *:* ]] || continue
      [[ "$(ipv6_expand "$_line")" == "$_wn" ]] && return 0
    done <<< "$_got"
    return 1
  fi
  printf '%s\n' "$_got" | tr 'A-F' 'a-f' | grep -Fxq "$(printf '%s' "$_want" | tr 'A-F' 'a-f')"
}

# 验解析：灰云下查 $1 的实际解析（走 Cloudflare 的公共 DoH 只读查询，
# 不需要任何令牌），结果里要有本机地址 $3 才算过。DNS 生效有延迟：
# 每 5 秒查一次、最长约 1 分钟再下结论。判定不过时把最后一次实际
# 查到的地址打出来（光说「没有本机地址」分不清
# 是黄云没关、记录填错还是没生效），报错文案与出口选择由调用方
# （手动域名流程）处理。
# 黄云必须关着：开了黄云解析到的是 Cloudflare 的地址，永远对不上。
verify_domain_dns() {
  local _fqdn="$1" _rtype="$2" _want="$3"
  local _tries="${DNS_VERIFY_TRIES:-12}" _sleep="${DNS_VERIFY_SLEEP:-5}"
  local _i _resp _got _got_disp
  echo "[信息] 正在验证 $_fqdn 的解析（最长约 1 分钟）…"
  for _i in $(seq 1 "$_tries"); do
    _resp=$(curl -fsSL --proto '=https' --proto-redir '=https' --max-time 10 "https://cloudflare-dns.com/dns-query?name=$_fqdn&type=$_rtype" \
      -H 'accept: application/dns-json' 2>/dev/null || true)
    _got=$(printf '%s' "$_resp" | jq -r '.Answer[]?.data // empty' 2>/dev/null || true)
    if dns_answer_has "$_got" "$_want"; then
      echo "[信息] 解析验证通过：$_fqdn → $_want"
      return 0
    fi
    (( _i < _tries )) && sleep "$_sleep"
  done
  if [[ -n "$_got" ]]; then
    _got_disp=$(printf '%s\n' "$_got" | awk 'NF && !seen[$0]++ {printf "%s%s", (n++ ? ", " : ""), $0}')
    echo "[信息] 实际查到 $_fqdn 的解析：$_got_disp（里面没有本机地址 $_want）"
  else
    echo "[信息] 实际查到 $_fqdn 的解析：（没有任何记录）"
  fi
  return 1
}

# 手动域名流程打印应加记录：主地址族必打；双栈机器另一族也有本机
# 地址时一并打出来（$4/$5），两条都加上域名即双栈可达。验证仍以主族
# 为准，副族只在主族验通后顺手验一次、只报结果不拦流程
print_record_blocks() {
  print_record_block "$1" "$2" "$3"
  if [[ -n "${4:-}" && -n "${5:-}" ]]; then
    echo
    echo "（双栈机器）再补加一条同名的 ${4} 记录，域名在另一个网络也能直达本机："
    print_record_block "$1" "$4" "$5"
  fi
}

# 把要加的解析记录原样打出来（手动域名流程专用）：$1=子域名 $2=类型 $3=本机 IP
print_record_block() {
  echo
  echo "请去你的域名解析面板加上这一条记录（已经加过就照这个核对一遍）："
  echo "  类型 Type：$2"
  echo "  名称 Name：$1"
  echo "  内容 Content：$3"
  echo "  代理状态 Proxy status：关（DNS only／仅限 DNS）——不要开黄云！开了黄云解析到的是 Cloudflare 的地址，验证过不了"
  echo "  TTL：自动（Auto）"
}

# 自己的域名流程（安装与菜单「改域名」共用）：一个输入提示、每轮
# 20 秒窗口。第一轮直接回车或超时不输入 = 不用域名（返回 1，不算
# 错误）；输入了域名就打印应加的记录、随即验解析（轮询约 1 分钟，
# 给传播和去面板补加记录留时间），对上就定下来（TLS_DOMAIN=该域名、
# 证书自签且 SAN 带它，返回 0）。判定不过后进入重试轮：回车 =
# 复查当前域名（不用重输）、输入新域名 = 换域名
# 再查；复查或换域名仍不过、或重试轮 20 秒超时没输入，都记 1 次
# 错误：提示必须带「未解析正确域名」与「不要开黄云」两句、重打
# 应加的记录，再回到输入提示。满 3 次错误返回 1 并置
# DOMAIN_GAVE_UP=1（调用方据此回落临时域名继续，不退出安装）。
# 格式不对只警告重输、不计次。全程不要令牌，脚本不碰解析后台。
# 返回 0=已定下用户域名；1=没定（放弃或三次用完）。无可用公网 IP
# 时没法验解析，直接返回 1。
prompt_user_domain() {
  DOMAIN_GAVE_UP=0
  PROMPT_DOMAIN_SET=0
  local _ip _bare _rtype
  _ip="$(get_ip)"
  _bare="${_ip#[}"; _bare="${_bare%]}"   # 归一化：裸地址
  [[ -n "$_bare" ]] || return 1
  if [[ "$_bare" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    _rtype="A"
  elif [[ "$_bare" == *:* ]]; then
    _rtype="AAAA"
  else
    return 1
  fi
  # 双栈机器：另一族的本机地址也探一下（两条记录一起打、主族验通后
  # 副族顺手验一次只报结果）
  local _ip_alt="" _rtype_alt=""
  if [[ "$_rtype" == "A" ]]; then
    _ip_alt="$(_get_ip6)"; [[ -n "$_ip_alt" ]] && _rtype_alt="AAAA"
  else
    _ip_alt="$(_get_ip4)"; [[ -n "$_ip_alt" ]] && _rtype_alt="A"
  fi
  local _timeout="${DOMAIN_PROMPT_TIMEOUT:-20}"
  local _errors=0 _attempted=0 _fqdn="" _ans="" _rc=0 _fmt_errors=0
  echo "[信息] 域名链（VLESS+WS+TLS）默认用临时域名 + 自签证书；有自己的域名也可以用："
  echo "       记录由你自己去域名面板加，脚本只负责打印要加的记录、再验解析，全程不要任何令牌。"
  while true; do
    _ans=""; _rc=0
    if (( _attempted == 0 && _errors == 0 )); then
      # 第一轮：回车或超时不输入 = 不用域名，不算错误
      read -t "$_timeout" -rp "要用自己的域名就输入完整子域名（如 a.example.com）；直接回车或 ${_timeout} 秒不输入 = 不用域名： " _ans || _rc=$?
      _ans=$(printf '%s' "$_ans" | tr -d '[:space:]' | tr 'A-Z' 'a-z')
      if [[ -z "$_ans" ]]; then
        echo "[信息] 不用自己的域名"
        return 1
      fi
    else
      # 重试轮：回车 = 复查当前域名（不用重输）；输入新域名 = 换域名再查；超时没输入算一次错
      read -t "$_timeout" -rp "回车 = 复查当前域名 ${_fqdn}，输入新域名 = 换域名再查（${_timeout} 秒不输入算一次错，已错 ${_errors}/3 次）： " _ans || _rc=$?
      _ans=$(printf '%s' "$_ans" | tr -d '[:space:]' | tr 'A-Z' 'a-z')
      if (( _rc > 128 )); then
        # 超时没输入：和判定不过一样记 1 次错误（不复查）
        _errors=$((_errors+1))
        echo "[错误] 未解析正确域名：${_timeout} 秒没有输入，也算一次（已错 ${_errors}/3 次）。"
        echo "提醒：不要开黄云——开了黄云，解析到的就是 Cloudflare 的地址，和本机 IP 对不上，验证过不了；保持灰云即可，装完后照结尾提示去面板打开。"
        print_record_blocks "$_fqdn" "$_rtype" "$_bare" "$_rtype_alt" "$_ip_alt"
        if (( _errors >= 3 )); then
          DOMAIN_GAVE_UP=1
          return 1
        fi
        continue
      fi
      if [[ -z "$_ans" ]]; then
        # 回车：直接对当前域名再验一遍（仍走带超时的 verify_domain_dns）
        if verify_domain_dns "$_fqdn" "$_rtype" "$_bare"; then
          TLS_DOMAIN="$_fqdn"
          TLS_DOMAIN_AUTO=0
          PROMPT_DOMAIN_SET=1
          DOMAIN_ORANGE_NOTE="备注：域名 $_fqdn 这条记录现在是灰云（仅解析）。装完了，你可以去面板把它的黄云（橙色云代理）打开；注意 SSL 模式选「完全」，不要选「完全（严格）」——源站是自签证书，严格模式会报错。链接不用换。"
          echo "[信息] TLS 域名已定：$TLS_DOMAIN（自签证书，SAN 带该域名）"
          if [[ -n "$_rtype_alt" ]]; then
            if DNS_VERIFY_TRIES=3 DNS_VERIFY_SLEEP=3 verify_domain_dns "$_fqdn" "$_rtype_alt" "$_ip_alt"; then
              echo "[信息] 另一条 ${_rtype_alt} 记录也验通了，域名双栈可达"
            else
              echo "[提示] ${_rtype_alt} 记录暂时没验到（没加或还没生效）：不影响使用，补加/生效后即双栈可达"
            fi
          fi
          return 0
        fi
        _errors=$((_errors+1))
        echo "[错误] $_fqdn 未解析正确域名：复查了一遍仍没通过（已错 ${_errors}/3 次）。"
        echo "提醒：不要开黄云——开了黄云，解析到的就是 Cloudflare 的地址，和本机 IP 对不上，验证过不了；保持灰云即可，装完后照结尾提示去面板打开。"
        echo "其他可能原因：记录内容填错了（要填本机 IP $_bare）、或解析还没生效（刚加的记录）。"
        print_record_blocks "$_fqdn" "$_rtype" "$_bare" "$_rtype_alt" "$_ip_alt"
        if (( _errors >= 3 )); then
          DOMAIN_GAVE_UP=1
          return 1
        fi
        continue
      fi
    fi
    if ! domain_format_ok "$_ans"; then
      _fmt_errors=$((_fmt_errors+1))
      if (( _fmt_errors >= 10 )); then
        echo "[警告] 域名格式连续输错 10 次，这次先不定域名了（装完可在菜单「改域名」里再设）"
        DOMAIN_GAVE_UP=1
        return 1
      fi
      echo "[警告] 域名格式不对（要完整子域名、至少带一个点），重输一次（不计次）"
      continue
    fi
    _fqdn="$_ans"
    _attempted=1
    print_record_blocks "$_fqdn" "$_rtype" "$_bare" "$_rtype_alt" "$_ip_alt"
    echo "[信息] 现在开始验解析（约 1 分钟）：还没去面板加记录的，现在去加还来得及。"
    if verify_domain_dns "$_fqdn" "$_rtype" "$_bare"; then
      TLS_DOMAIN="$_fqdn"
      TLS_DOMAIN_AUTO=0
      PROMPT_DOMAIN_SET=1
      DOMAIN_ORANGE_NOTE="备注：域名 $_fqdn 这条记录现在是灰云（仅解析）。装完了，你可以去面板把它的黄云（橙色云代理）打开；注意 SSL 模式选「完全」，不要选「完全（严格）」——源站是自签证书，严格模式会报错。链接不用换。"
      echo "[信息] TLS 域名已定：$TLS_DOMAIN（自签证书，SAN 带该域名）"
      if [[ -n "$_rtype_alt" ]]; then
        if DNS_VERIFY_TRIES=3 DNS_VERIFY_SLEEP=3 verify_domain_dns "$_fqdn" "$_rtype_alt" "$_ip_alt"; then
          echo "[信息] 另一条 ${_rtype_alt} 记录也验通了，域名双栈可达"
        else
          echo "[提示] ${_rtype_alt} 记录暂时没验到（没加或还没生效）：不影响使用，补加/生效后即双栈可达"
        fi
      fi
      return 0
    fi
    _errors=$((_errors+1))
    echo "[错误] $_fqdn 未解析正确域名：解析到的地址里没有本机地址 $_bare（已错 ${_errors}/3 次）。"
    echo "提醒：不要开黄云——开了黄云，解析到的就是 Cloudflare 的地址，和本机 IP 对不上，验证过不了；保持灰云即可，装完后照结尾提示去面板打开。"
    echo "其他可能原因：记录内容填错了（要填本机 IP $_bare）、或解析还没生效（刚加的记录）。"
    print_record_blocks "$_fqdn" "$_rtype" "$_bare" "$_rtype_alt" "$_ip_alt"
    if (( _errors >= 3 )); then
      DOMAIN_GAVE_UP=1
      return 1
    fi
  done
}

# 安装时的域名提问（薄封装）：只在 install + stdin 是终端 + 没有
# 非交互标记时走 prompt_user_domain；定不下来（三轮放弃或三次错误）
# 就回落临时域名继续装——三次错误用完时多说一句：先临时装、装完
# 可在管理菜单里改域名。非交互保持原行为分毫不变。
maybe_prompt_manual_domain() {
  [[ "${ACTION:-}" == "install" ]] || return 0
  [[ -t 0 ]] || return 0
  [[ -z "${SBOX_YES:-}" ]] || return 0
  if prompt_user_domain; then
    return 0
  fi
  if [[ "${DOMAIN_GAVE_UP:-0}" == "1" ]]; then
    echo "[信息] 域名先不定了：用临时域名继续安装；装完后想用自己的域名，运行 sbc 选「改域名」即可，不用重装。"
  fi
  return 0
}

# 菜单「改域名」：跑同一套自己的域名流程；定下来就换证书（SAN 要带
# 新域名）、重写配置、重启服务、重出链接；没定下来保持当前域名不动
do_change_domain() {
  [[ -t 0 ]] || { echo "[错误] 改域名需要在终端里操作"; return 1; }
  local _old="${TLS_DOMAIN:-}"
  if ! prompt_user_domain; then
    echo "[信息] 没改成：保持当前域名 ${_old:-（临时域名）} 不变"
    return 0
  fi
  # 写操作统一节奏：先备份 env＋配置＋证书，后面删证书/重签/写配置任一
  # 步把配置写坏都能整套回滚，不留「env 是新域名、服务跑旧配置」的半成品
  state_backup || return 1
  save_env || { state_rollback; return 1; }
  # 证书 SAN 里是旧域名，强制重签才带新域名（不先删旧证：生成失败
  # 旧证还在，整套回滚恢复）
  reg_tmp "$SB_DIR/private.key.tmp.$$"; reg_tmp "$SB_DIR/cert.pem.tmp.$$"
  if ! ( FORCE_CERT_REGEN=1 gen_certs ); then
    echo "[错误] 证书重签失败，已自动回滚到修改前的状态"
    state_rollback
    return 1
  fi
  # 新域名刚验完解析：顺手试签真证书（意向先行，服务起来后验证步把关）
  TLS_CERT_MODE="self"; TLS_ACME_CHALLENGE=""
  ensure_vtls_cert 1
  save_env || { state_rollback; return 1; }
  apply_write_config || return 1
  restart_service || true
  acme_verify_or_fallback || true
  state_clear_backup
  print_links
  [[ -n "${DOMAIN_ORANGE_NOTE:-}" ]] && echo "$DOMAIN_ORANGE_NOTE"
}

# 菜单「更新证书」：有自有域名先试 ACME 真证书（ensure 定意向、写
# 配置重启、验证步把关），签成最好；签不成、或本来就是临时域名，
# 就重签自签证书（原「更新自签证书」的行为）。env 已由菜单载入。
do_update_cert() {
  # 同改域名：先整套备份，重签/写配置失败整套回滚恢复旧证书，
  # 不留无证可用的空窗（2026-12-15 深测修复：旧写法先删四张证书
  # 再重签，openssl 失败时证书全缺失、只剩 .bak 且报错文案不符）
  state_backup || return 1
  if is_user_domain; then
    echo "[信息] 为 $TLS_DOMAIN 更新证书：先试 Let's Encrypt 真证书…"
    TLS_CERT_MODE="self"; TLS_ACME_CHALLENGE=""
    ensure_vtls_cert 1
    if [[ "${TLS_CERT_MODE:-self}" == "acme" ]]; then
      apply_write_config || return 1
      restart_service || true
      if acme_verify_or_fallback; then
        state_clear_backup
        print_links
        echo "[完成] 已换上 Let's Encrypt 真证书（核心自动续期，链接已去掉允许不安全）"
        return 0
      fi
      # 验证步已回落自签并重写配置重启；下面再把自签本身换新一张
    fi
  fi
  reg_tmp "$SB_DIR/hy2-key.pem.tmp.$$"; reg_tmp "$SB_DIR/hy2-cert.pem.tmp.$$"
  reg_tmp "$SB_DIR/private.key.tmp.$$"; reg_tmp "$SB_DIR/cert.pem.tmp.$$"
  if ! ( FORCE_CERT_REGEN=1 gen_hy2_cert && FORCE_CERT_REGEN=1 gen_certs ); then
    echo "[错误] 证书重签失败，已自动恢复旧证书，服务与链接不变"
    state_rollback
    return 1
  fi
  apply_write_config || return 1
  restart_service || true
  state_clear_backup
  if is_user_domain; then
    echo "[完成] 自签证书已更新（真证书这次没签成，放行 80/443 后再来这里重试即可）"
  else
    echo "[完成] 自签证书已更新（域名与链接不变）"
  fi
}

# 手填 IP 的两段校验（与 node-auto 已定口径一致）：格式先严验（IPv4 每
# 段 ≤255、IPv6 至多一个 ::、不许 :::）；明确的私网/回环/链路本地/组播
# 直接判死、不许拿来当公网地址（会进证书 SAN 与全部链接）；CGNAT
# （100.64/10）这类脚本断不准的，装机人亲手输入即视为其确认是公网。
ip_format_ok() {
  local _ip="$1" _o
  if [[ "$_ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    for _o in "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}"; do
      (( 10#$_o <= 255 )) || return 1
    done
    return 0
  fi
  if [[ "$_ip" == *:* ]]; then
    [[ "$_ip" =~ ^[0-9a-fA-F:]+$ ]] || return 1
    [[ "$_ip" != *":::"* ]] || return 1
    [[ "$_ip" != *::*::* ]] || return 1   # 双 ::（1::2::3）此前漏检
    # 首尾单冒号畸形（:1::2、1::2:）此前放行、下游 SAN 被 openssl 拒
    [[ "$_ip" == :* && "$_ip" != ::* ]] && return 1
    [[ "$_ip" == *: && "$_ip" != *:: ]] && return 1
    # 每段 1–4 位十六进制（12345:: 这种单段 5 位是坏值，此前能混过去、
    # 到写证书 SAN 时才被 openssl 拒）；至多一个 ::；带 :: 时两侧段数
    # 合计 ≤7，不带 :: 必须正好 8 段（1:2:3 这种残缺形不算地址）
    local _h _t _seg _n=0
    if [[ "$_ip" == *"::"* ]]; then
      _h="${_ip%%::*}"; _t="${_ip##*::}"
      [[ "$_t" != *"::"* ]] || return 1
      for _seg in ${_h//:/ } ${_t//:/ }; do
        [[ "$_seg" =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
        _n=$((_n+1))
      done
      (( _n <= 7 )) || return 1
      return 0
    fi
    [[ "$_ip" =~ ^[0-9a-fA-F]{1,4}(:[0-9a-fA-F]{1,4}){7}$ ]] || return 1
    return 0
  fi
  return 1
}

ip_is_public() {
  local _ip="$1"
  ip_format_ok "$_ip" || return 1   # 垃圾输入判非公网（纵深防御）
  if [[ "$_ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    # 先归一成数字再比段：字符串比段会被前导零绕过（010.0.0.1 不匹配
    # 字面 "10" 就被判成公网），与 ip_format_ok 的 10# 口径也要一致
    local _a=$((10#${BASH_REMATCH[1]})) _b=$((10#${BASH_REMATCH[2]})) _c=$((10#${BASH_REMATCH[3]}))
    case "$_a" in
      0|10|127) return 1 ;;                                  # 本网/私网/回环
      172) (( _b >= 16 && _b <= 31 )) && return 1 ;;         # 172.16/12 私网
      192) (( _b == 168 )) && return 1                       # 192.168/16 私网
           (( _b == 0 && _c == 2 )) && return 1 ;;           # 192.0.2.0/24 TEST-NET-1 文档网段
      198) (( _b == 18 || _b == 19 )) && return 1            # 198.18/15 基准测试网（非公网，SAN 曾误带）
           (( _b == 51 && _c == 100 )) && return 1 ;;        # 198.51.100.0/24 TEST-NET-2 文档网段
      203) (( _b == 0 && _c == 113 )) && return 1 ;;         # 203.0.113.0/24 TEST-NET-3 文档网段
      169) (( _b == 254 )) && return 1 ;;                    # 链路本地
      100) (( _b >= 64 && _b <= 127 )) && return 0 ;;        # CGNAT：断不准，手填即确认
    esac
    (( _a >= 224 )) && return 1                              # 组播/保留
    return 0
  fi
  # IPv6：先展开归一再判（展开形回环 0:…:1、组播 ff02::1、mapped
  # 私网 hex 形 ::ffff:0a00:1 此前都判公网进 SAN，第四版深测）
  local _lc _exp
  _lc=$(printf '%s' "$_ip" | tr 'A-F' 'a-f')
  _exp=$(ipv6_expand "$_lc")
  [[ "$_exp" == "0000:0000:0000:0000:0000:0000:0000:0001" ]] && return 1   # 回环
  [[ "$_exp" == "0000:0000:0000:0000:0000:0000:0000:0000" ]] && return 1   # 未指定
  [[ "$_exp" == fe8* || "$_exp" == fe9* || "$_exp" == fea* || "$_exp" == feb* ]] && return 1  # fe80::/10 链路本地
  [[ "$_exp" == fc* || "$_exp" == fd* ]] && return 1                        # fc00::/7 ULA
  [[ "$_exp" == ff* ]] && return 1                                          # ff00::/8 组播
  [[ "$_exp" == 2001:0db8:* ]] && return 1                                  # 文档网段
  if [[ "$_exp" == 0000:0000:0000:0000:0000:ffff:* ]]; then
    # IPv4-mapped：末 32 位按 v4 私网口径判
    local _h1=$((16#${_exp:30:4})) _h2=$((16#${_exp:35:4}))
    local _a=$(( _h1 / 256 )) _b=$(( _h1 % 256 ))
    case "$_a" in
      0|10|127) return 1 ;;
      172) (( _b >= 16 && _b <= 31 )) && return 1 ;;
      192) (( _b == 168 )) && return 1 ;;
      169) (( _b == 254 )) && return 1 ;;
    esac
    (( _a >= 224 )) && return 1
  fi
  return 0
}

# 公网 IP 探测不到时让装机人手填（仅交互安装）：挂在 load_or_gen_identity
# 里、ensure_tls_domain 之前——安装流程第一次需要公网 IP 的上游，只问这
# 一次，后面的 sslip 兜底、证书 SAN、链接生成都经 get_ip 读同一个值。
# 填对了存进 auto.env 的 PUBLIC_IP，重跑不再问。每次输入限时 20 秒，
# 超时和填错、空填一样算一次失败，三次用完就明确提示并退出安装
# （exit 1）：地址不对硬装出来的链接全是坏的，不如停下来问清。
# 非交互（管道 / SBOX_YES / 已存 PUBLIC_IP / 探测得到）不问、行为不变。
maybe_prompt_public_ip() {
  [[ "${ACTION:-}" == "install" ]] || return 0
  [[ -t 0 ]] || return 0
  [[ -z "${SBOX_YES:-}" ]] || return 0
  [[ -z "${PUBLIC_IP:-}" ]] || return 0
  [[ -n "$(get_ip)" ]] && return 0
  echo "[信息] 未能自动检测到本机公网 IP（几个探测站都没给出结果）"
  local _timeout="${IP_PROMPT_TIMEOUT:-20}"
  local _try=0 _in="" _rc=0
  while (( _try < 3 )); do
    _try=$((_try+1))
    _in=""; _rc=0
    read -t "$_timeout" -rp "请输入这台机器的公网 IP（IPv4 或 IPv6，${_timeout} 秒内输入，第 ${_try}/3 次）： " _in || _rc=$?
    if (( _rc > 128 )); then
      # read 超时返回码 >128；半截输入也不算数，和空填一样计一次
      echo "[警告] ${_timeout} 秒内没输完（超时也算一次），还剩 $((3-_try)) 次机会"
      continue
    fi
    _in=$(printf '%s' "$_in" | tr -d '[:space:]')
    _in="${_in#[}"; _in="${_in%]}"
    if ! ip_format_ok "$_in"; then
      echo "[警告] 这个 IP 格式不对（空填也算一次），还剩 $((3-_try)) 次机会"
      continue
    fi
    if ! ip_is_public "$_in"; then
      echo "[警告] $_in 是私网/回环/链路本地地址，不可能是这台机器的公网 IP（填错也算一次），还剩 $((3-_try)) 次机会"
      continue
    fi
    PUBLIC_IP="$_in"
    echo "[信息] 已采用手动填写的公网 IP：$PUBLIC_IP（会存入配置，证书 SAN 与链接都用它，重跑不再问）"
    return 0
  done
  echo "[错误] 未取得可用的公网 IP，安装终止；确认这台机器的公网 IP 后重跑安装即可（已生成的身份与端口已保存，重跑沿用、不漂移）。"
  exit 1
}

# TLS 域名决策：已有域名（含重跑时 env 里存着的自己的域名）直接沿用、
# 不再走手动步；没有时交互安装先问一句要不要用自己的域名（手动流，
# 见 maybe_prompt_manual_domain）；不要或非交互时用公网 IP 生成
# sslip.io 临时域名（解析直达本机、立即可用；IPv4 点换横杠、IPv6
# 冒号换横杠，两种写法均可解析出对应记录），走自签直连。
ensure_tls_domain() {
  if [[ -n "${TLS_DOMAIN:-}" ]]; then
    # env 存回的域名先复检再沿用：手改 env 把带逗号/空格的值塞进来时，
    # 它会原样拼进证书 SAN 被 openssl 拒、或拼出怪链接——格式不对就
    # 当没存过处理（警告一句，走下面的临时域名流程）
    local _dom_lc
    _dom_lc=$(printf '%s' "$TLS_DOMAIN" | tr 'A-Z' 'a-z')
    if domain_format_ok "$_dom_lc"; then
      TLS_DOMAIN="$_dom_lc"
      TLS_DOMAIN_AUTO="${TLS_DOMAIN_AUTO:-0}"
      return 0
    fi
    echo "[警告] 配置里存着的域名「$TLS_DOMAIN」格式不对，已忽略（不会用它签证书或拼链接）"
    TLS_DOMAIN=""
  fi
  maybe_prompt_manual_domain
  if [[ -n "${TLS_DOMAIN:-}" ]]; then
    return 0
  fi
  local _ip _bare
  _ip="$(get_ip)"
  _bare="${_ip#[}"; _bare="${_bare%]}"   # 归一化：裸地址
  if [[ "$_bare" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    TLS_DOMAIN="${_bare//./-}.sslip.io"
    TLS_DOMAIN_AUTO=1
    echo "[信息] TLS 域名自动生成（临时）：$TLS_DOMAIN（自签直连）"
  elif [[ "$_bare" == *:* ]]; then
    # sslip.io 的 IPv6 写法：冒号换横杠（:: 自然变成 --），可解析出 AAAA
    TLS_DOMAIN="${_bare//:/-}.sslip.io"
    TLS_DOMAIN_AUTO=1
    echo "[信息] TLS 域名自动生成（临时，IPv6）：$TLS_DOMAIN（自签直连）"
  else
    TLS_DOMAIN="$SNI_SELF"
    TLS_DOMAIN_AUTO=1
    echo "[警告] 未能获取公网 IP（v4/v6 均无），TLS 域名暂用 $SNI_SELF（链接以 IP 直连）"
  fi
}

# 本机网卡上的全部 global 地址（空格分隔，不含探测到的公网 IP）。
# get_ip 拿它做交叉验证（探测值是不是真长在本机网卡上），故独立成
# 函数、不许反过来调用 get_ip（防递归）
nic_ip_set() {
  local _set="" _a
  if command -v ip >/dev/null 2>&1; then
    for _a in $(ip -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1); do
      [[ " $_set " == *" $_a "* ]] || _set="$_set $_a"
    done
  fi
  printf '%s' "${_set# }"
}

# 本机全部可达地址（前后带空格、空格分隔，一次运行内缓存）：公网查询到的
# IP（v4 或 v6）+ 网卡上的全部 global 地址。证书 SAN 收集本机 IP 时用。
_LOCAL_IP_SET=""
local_ip_set() {
  if [[ -n "$_LOCAL_IP_SET" ]]; then printf '%s' "$_LOCAL_IP_SET"; return 0; fi
  local _set="" _ip _a
  _ip=$(get_ip | tr -d '[]')
  [[ -n "$_ip" ]] && _set="$_ip"
  for _a in $(nic_ip_set); do
    [[ " $_set " == *" $_a "* ]] || _set="$_set $_a"
  done
  _LOCAL_IP_SET=" $_set "
  printf '%s' "$_LOCAL_IP_SET"
}

# base64 不换行（兼容 busybox）
b64() { base64 -w 0 2>/dev/null || base64 | tr -d '\n'; }

#----------------------------- 6. 身份与端口 ----------------------------------
# 为域名 TLS 入站挑端口：优选 Cloudflare 中转支持的 HTTPS 端口（将来套 CF 不用再换），
# 全被占才回退随机端口（回退后该链直连可用，但不能套 Cloudflare 橙色云）
pick_vtls_port() {
  local allocated="$1" p
  for p in 443 8443 2053 2083 2087 2096; do
    if [[ "$allocated" != *" $p "* ]] && ! port_in_use "$p"; then
      echo "$p"
      return 0
    fi
  done
  rand_port "$allocated"
}

# auto.env 只解析、从不 source（2026-12-15 深测修复，与 warp.env/
# argo.env 同口径）：旧写法 . "$ENV_FILE" 把状态文件当 shell 代码以
# root 执行，值里混进 ";cmd;# 或 $(cmd) 即注入。解析只认白名单键，
# 值须为双引号包裹且字符集受限（身份/端口/域名/IP 的合法字符都在
# 内），不合格的整行丢弃（缺失字段走既有补齐/重生成路径）。旧版
# env 同为 KEY="value" 格式，原样兼容
ENV_KEYS="UUID PRIVKEY PUBKEY SHORTID PORT_REALITY PORT_VLESS PORT_VMESS PORT_HY2 PORT_TUIC PORT_ANYTLS PORT_SS PORT_TROJAN PORT_NAIVE PORT_VTLS HY2_PASS SS_KEY TROJAN_PASS TUIC_PASS ANYTLS_PASS NAIVE_USER NAIVE_PASS TLS_DOMAIN TLS_DOMAIN_AUTO TLS_CERT_MODE TLS_ACME_CHALLENGE TLS_ACME PUBLIC_IP"
load_env_file() {
  [[ -f "$ENV_FILE" ]] || return 1
  local _line _k _v
  # 缺键给空默认（set -u 下 sbc links 曾因 HY2_PASS 未绑定崩溃）；文件
  # 是事实来源，旧值一并清掉不残留
  for _k in $ENV_KEYS; do printf -v "$_k" '%s' ""; done
  while IFS= read -r _line || [[ -n "$_line" ]]; do
    _line="${_line%$'\r'}"   # CRLF 行兼容（整行曾被丢弃）
    # 键名类须含数字：PORT_HY2/HY2_PASS 曾永远读不回（第四版深测 R1，
    # 幂等重跑 HY2 端口密码全换还报「保持不变」）
    [[ "$_line" =~ ^([A-Z0-9_]+)=\"([A-Za-z0-9+/=_\.:-]*)\"$ ]] || continue
    _k="${BASH_REMATCH[1]}"; _v="${BASH_REMATCH[2]}"
    [[ " $ENV_KEYS " == *" $_k "* ]] || continue
    printf -v "$_k" '%s' "$_v"
  done < "$ENV_FILE"
  # 端口归一：手改 env 的前导零（0443）拼进 JSON 是非法数字，统一
  # 转十进制；非数字端口清掉走补齐，不带坏值进配置
  for _k in PORT_REALITY PORT_VLESS PORT_VMESS PORT_HY2 PORT_TUIC PORT_ANYTLS PORT_SS PORT_TROJAN PORT_NAIVE PORT_VTLS; do
    _v="${!_k:-}"
    # 先剥前导零再查长度/范围：超长数字 10# 算术会回绕（2^64+43→43）
    while [[ "$_v" == 0?* ]]; do _v="${_v#0}"; done
    if [[ "$_v" =~ ^[0-9]{1,5}$ ]] && (( 10#$_v >= 1 && 10#$_v <= 65535 )); then
      printf -v "$_k" '%s' "$((10#$_v))"
    else
      printf -v "$_k" '%s' ""
    fi
  done
  # PUBLIC_IP 字符集/格式复检：坏值清掉（走探测/手填），不进链接与 SAN
  if [[ -n "${PUBLIC_IP:-}" ]] && ! ip_format_ok "$PUBLIC_IP"; then
    echo "[警告] 配置里存着的 PUBLIC_IP 格式不对，已忽略" >&2
    PUBLIC_IP=""
  fi
  return 0
}

# 落盘前字段校验：值将以 KEY="value" 写回 auto.env，字符集外的
# 值（引号/美元符/分号/空格等）一律拒绝落盘，注入在源头掐死
env_value_ok() { [[ "${1:-}" =~ ^[A-Za-z0-9+/=_\.:-]*$ ]]; }

# 落盘身份/端口/域名状态（600 权限）。PORT_VLESS 是旧版七合一对 Reality
# 端口的键名，同值双写一份：万一回退到旧版脚本，旧版能原样读回不漂移
save_env() {
  local _k
  for _k in UUID PRIVKEY PUBKEY SHORTID HY2_PASS SS_KEY TROJAN_PASS TUIC_PASS ANYTLS_PASS NAIVE_USER NAIVE_PASS TLS_DOMAIN TLS_DOMAIN_AUTO TLS_CERT_MODE TLS_ACME_CHALLENGE TLS_ACME PUBLIC_IP; do
    if ! env_value_ok "${!_k:-}"; then
      echo "[错误] 字段 $_k 含非法字符，拒绝写入 $ENV_FILE（防状态文件注入）" >&2
      return 1
    fi
  done
  for _k in PORT_REALITY PORT_VMESS PORT_HY2 PORT_TUIC PORT_ANYTLS PORT_SS PORT_TROJAN PORT_NAIVE PORT_VTLS; do
    if [[ -n "${!_k:-}" && ! "${!_k}" =~ ^[0-9]+$ ]]; then
      echo "[错误] 端口字段 $_k 不是数字（「${!_k}」），拒绝写入 $ENV_FILE" >&2
      return 1
    fi
  done
  # 原子落盘：先写临时文件（先定权限）再改名，中断不会截断 auto.env 丢身份。
  # 临时名带 PID：固定名在两进程并发（装机与菜单同开等）时会互相覆盖
  local _tmp="$ENV_FILE.tmp.$$"; reg_tmp "$_tmp"
  cat > "$_tmp" <<EOF
UUID="$UUID"
PRIVKEY="$PRIVKEY"
PUBKEY="$PUBKEY"
SHORTID="$SHORTID"
PORT_REALITY="$PORT_REALITY"
PORT_VLESS="$PORT_REALITY"
PORT_VMESS="$PORT_VMESS"
PORT_HY2="$PORT_HY2"
PORT_TUIC="$PORT_TUIC"
PORT_ANYTLS="$PORT_ANYTLS"
PORT_SS="$PORT_SS"
PORT_TROJAN="$PORT_TROJAN"
PORT_NAIVE="$PORT_NAIVE"
PORT_VTLS="${PORT_VTLS:-}"
HY2_PASS="$HY2_PASS"
SS_KEY="$SS_KEY"
TROJAN_PASS="$TROJAN_PASS"
TUIC_PASS="$TUIC_PASS"
ANYTLS_PASS="$ANYTLS_PASS"
NAIVE_USER="$NAIVE_USER"
NAIVE_PASS="$NAIVE_PASS"
TLS_DOMAIN="${TLS_DOMAIN:-}"
TLS_DOMAIN_AUTO="${TLS_DOMAIN_AUTO:-1}"
TLS_CERT_MODE="${TLS_CERT_MODE:-self}"
TLS_ACME_CHALLENGE="${TLS_ACME_CHALLENGE:-}"
PUBLIC_IP="${PUBLIC_IP:-}"
EOF
  chmod 600 "$_tmp" || { rm -f "$_tmp"; return 1; }
  mv -f "$_tmp" "$ENV_FILE" || { rm -f "$_tmp"; echo "[错误] 写入 $ENV_FILE 失败" >&2; return 1; }
}

gen_identity() {
  echo "[信息] 生成 UUID、Reality 密钥对与各协议密码…"
  if "$SB_DIR/sing-box" generate uuid >/dev/null 2>&1; then
    UUID=$("$SB_DIR/sing-box" generate uuid)
  else
    UUID=$(cat /proc/sys/kernel/random/uuid)
  fi
  local kp
  kp=$("$SB_DIR/sing-box" generate reality-keypair)
  PRIVKEY=$(echo "$kp" | awk '/PrivateKey/{print $2}' | tr -d '"')
  PUBKEY=$(echo "$kp" | awk '/PublicKey/{print $2}' | tr -d '"')
  SHORTID=$("$SB_DIR/sing-box" generate rand --hex 4 2>/dev/null || openssl rand -hex 4)
  HY2_PASS=$(openssl rand -hex 16)
  SS_KEY=$(openssl rand -base64 16 | tr -d '\n')
  TROJAN_PASS=$(openssl rand -hex 16)
  TUIC_PASS=$(openssl rand -hex 16)
  ANYTLS_PASS=$(openssl rand -hex 16)
  NAIVE_USER=$(openssl rand -hex 6)
  NAIVE_PASS=$(openssl rand -hex 16)
  if [[ -z "$PRIVKEY" || -z "$PUBKEY" || -z "$SHORTID" || -z "$HY2_PASS" || -z "$SS_KEY" \
     || -z "$TROJAN_PASS" || -z "$TUIC_PASS" || -z "$ANYTLS_PASS" || -z "$NAIVE_USER" || -z "$NAIVE_PASS" ]]; then
    echo "[错误] 密钥/密码生成失败"; exit 1
  fi
  local used=" "
  PORT_REALITY=$(rand_port "$used") || { echo "[错误] 端口分配失败"; exit 1; }
  used+=" $PORT_REALITY "
  PORT_VMESS=$(rand_port "$used") || { echo "[错误] 端口分配失败"; exit 1; }
  used+=" $PORT_VMESS "
  PORT_HY2=$(rand_port "$used") || { echo "[错误] 端口分配失败"; exit 1; }
  used+=" $PORT_HY2 "
  PORT_TUIC=$(rand_port "$used") || { echo "[错误] 端口分配失败"; exit 1; }
  used+=" $PORT_TUIC "
  PORT_ANYTLS=$(rand_port "$used") || { echo "[错误] 端口分配失败"; exit 1; }
  used+=" $PORT_ANYTLS "
  PORT_SS=$(rand_port "$used") || { echo "[错误] 端口分配失败"; exit 1; }
  used+=" $PORT_SS "
  PORT_TROJAN=$(rand_port "$used") || { echo "[错误] 端口分配失败"; exit 1; }
  used+=" $PORT_TROJAN "
  PORT_NAIVE=$(rand_port "$used") || { echo "[错误] 端口分配失败"; exit 1; }
  used+=" $PORT_NAIVE "
  PORT_VTLS=$(pick_vtls_port "$used") || { echo "[错误] 端口分配失败"; exit 1; }
  echo "[信息] 端口分配：Reality=$PORT_REALITY VMess-WS=$PORT_VMESS HY2=$PORT_HY2 TUIC=$PORT_TUIC AnyTLS=$PORT_ANYTLS SS=$PORT_SS Trojan=$PORT_TROJAN Naive=$PORT_NAIVE VLESS-WS-TLS=$PORT_VTLS"
  save_env
}

# 缺失凭据/端口的统一补齐（已有值一律不动）：逐个显式分配并校验，不用
# 链式 &&——失败时会留下空值直到写配置才炸。$1=1 表示来源是旧版七合一
# env/sb.json：它的 HY2/TUIC/AnyTLS 密码就是 UUID 本身，按原值补齐，
# 这三条链接逐字不变；其余来源（本版早期 env 等）随机生成。
fill_missing_identity() {
  local _legacy="${1:-0}" _filled=0 _pv _p
  if [[ -z "${HY2_PASS:-}" ]]; then
    if [[ "$_legacy" == "1" ]]; then HY2_PASS="$UUID"; else HY2_PASS=$(openssl rand -hex 16); fi
    _filled=1
  fi
  if [[ -z "${TUIC_PASS:-}" ]]; then
    if [[ "$_legacy" == "1" ]]; then TUIC_PASS="$UUID"; else TUIC_PASS=$(openssl rand -hex 16); fi
    _filled=1
  fi
  if [[ -z "${ANYTLS_PASS:-}" ]]; then
    if [[ "$_legacy" == "1" ]]; then ANYTLS_PASS="$UUID"; else ANYTLS_PASS=$(openssl rand -hex 16); fi
    _filled=1
  fi
  for _pv in TROJAN_PASS NAIVE_PASS; do
    if [[ -z "${!_pv:-}" ]]; then
      printf -v "$_pv" '%s' "$(openssl rand -hex 16)"
      _filled=1
    fi
  done
  if [[ -z "${SS_KEY:-}" ]]; then
    SS_KEY=$(openssl rand -base64 16 | tr -d '\n')
    _filled=1
  fi
  if [[ -z "${NAIVE_USER:-}" ]]; then
    NAIVE_USER=$(openssl rand -hex 6)
    _filled=1
  fi
  # 端口：已有值先过校验再沿用——必须是数字、1–65535、九个端口彼此不
  # 重复，且没被别的进程占着（被本机现有 sb.json 的入站占着的是自家
  # 服务在跑、属正常沿用，不算冲突）。任一不过（0/70000 这类坏值、
  # 与系统服务撞号、两协议共用一口）一律当缺失处理、下面重抽，不让
  # 它原样进配置直到 sing-box check/启动才炸
  local used=" " _own=" " _op
  if [[ -f "$SB_DIR/sb.json" ]]; then
    for _op in $(jq -r '.inbounds[]?.listen_port // empty' "$SB_DIR/sb.json" 2>/dev/null || true); do
      [[ "$_op" =~ ^[0-9]+$ ]] && _own+="$_op "
    done
  fi
  for _pv in PORT_REALITY PORT_VMESS PORT_HY2 PORT_TUIC PORT_ANYTLS PORT_SS PORT_TROJAN PORT_NAIVE PORT_VTLS; do
    _p="${!_pv:-}"
    if [[ "$_p" =~ ^[0-9]+$ ]] && (( 10#$_p >= 1 && 10#$_p <= 65535 )) \
       && [[ "$used" != *" $_p "* ]] \
       && { [[ "$_own" == *" $_p "* ]] || ! port_in_use "$_p"; }; then
      used+=" $_p "
    else
      [[ -n "$_p" ]] && _filled=1
      printf -v "$_pv" '%s' ""
    fi
  done
  for _pv in PORT_REALITY PORT_VMESS PORT_HY2 PORT_TUIC PORT_ANYTLS PORT_SS PORT_TROJAN PORT_NAIVE; do
    if ! [[ "${!_pv:-}" =~ ^[0-9]+$ ]]; then
      _p=$(rand_port "$used") || { echo "[错误] 端口分配失败，无法继续"; exit 1; }
      printf -v "$_pv" '%s' "$_p"
      used+=" $_p "
      _filled=1
    fi
  done
  if ! [[ "${PORT_VTLS:-}" =~ ^[0-9]+$ ]]; then
    PORT_VTLS=$(pick_vtls_port "$used") || { echo "[错误] 端口分配失败，无法继续"; exit 1; }
    _filled=1
  fi
  if (( _filled == 1 )); then
    echo "[信息] 已为新增协议补齐凭据与端口（原有身份与端口不变）"
  fi
  return 0
}

# 从已有 sb.json 导入身份与端口（env 丢失时的兜底）：按 type 定位入站
# （旧版七合一与本版的入站集合不同，按下标取会串位）。Reality 公钥无法
# 从私钥在 shell 里推导，旧版会把公钥存 $SB_DIR/public.key，缺它不用。
# 九个入站的端口与凭据全部读回——包括 SS/Trojan/Naive 的密码与端口、
# HY2/TUIC/AnyTLS 的真实密码（旧版才是 UUID、本版是随机值，一律读
# 现存配置、绝不假定）。读不到的协议记进 IMPORT_MISSING，由调用方在
# 完成提示里明说哪些链接是新生成的，不许笼统宣称「保持不变」
import_identity_from_config() {
  local _sel='[.inbounds[] | select(.type=="vless" and (.tls.reality.enabled==true))][0]'
  local _uuid _priv _sid _pub=""
  _uuid=$(jq -r "$_sel.users[0].uuid // empty" "$SB_DIR/sb.json" 2>/dev/null || true)
  [[ -n "$_uuid" ]] || return 1
  _priv=$(jq -r "$_sel.tls.reality.private_key // empty" "$SB_DIR/sb.json" 2>/dev/null || true)
  _sid=$(jq -r "$_sel.tls.reality.short_id[0] // empty" "$SB_DIR/sb.json" 2>/dev/null || true)
  [[ -n "$_priv" && -n "$_sid" ]] || return 1
  [[ -f "$SB_DIR/public.key" ]] && _pub=$(cat "$SB_DIR/public.key" 2>/dev/null || true)
  [[ -n "$_pub" ]] || return 1
  # 导入字段字符集校验（2026-12-15 深测修复）：sb.json 是外部输入，
  # 身份四件套不合格整份拒绝导入（走重新生成），不带注入值进 env
  [[ "$_uuid" =~ ^[0-9a-fA-F-]{36}$ ]] || return 1
  [[ "$_priv" =~ ^[A-Za-z0-9+/=_-]+$ && "$_pub" =~ ^[A-Za-z0-9+/=_-]+$ ]] || return 1
  [[ "$_sid" =~ ^[0-9a-fA-F]+$ ]] || return 1
  UUID="$_uuid"; PRIVKEY="$_priv"; PUBKEY="$_pub"; SHORTID="$_sid"
  PORT_REALITY=$(jq -r "$_sel.listen_port // empty" "$SB_DIR/sb.json" 2>/dev/null || true)
  PORT_VMESS=$(jq -r '[.inbounds[] | select(.type=="vmess")][0].listen_port // empty' "$SB_DIR/sb.json" 2>/dev/null || true)
  PORT_HY2=$(jq -r '[.inbounds[] | select(.type=="hysteria2")][0].listen_port // empty' "$SB_DIR/sb.json" 2>/dev/null || true)
  PORT_TUIC=$(jq -r '[.inbounds[] | select(.type=="tuic")][0].listen_port // empty' "$SB_DIR/sb.json" 2>/dev/null || true)
  PORT_ANYTLS=$(jq -r '[.inbounds[] | select(.type=="anytls")][0].listen_port // empty' "$SB_DIR/sb.json" 2>/dev/null || true)
  PORT_SS=$(jq -r '[.inbounds[] | select(.type=="shadowsocks")][0].listen_port // empty' "$SB_DIR/sb.json" 2>/dev/null || true)
  PORT_TROJAN=$(jq -r '[.inbounds[] | select(.type=="trojan")][0].listen_port // empty' "$SB_DIR/sb.json" 2>/dev/null || true)
  PORT_NAIVE=$(jq -r '[.inbounds[] | select(.type=="naive")][0].listen_port // empty' "$SB_DIR/sb.json" 2>/dev/null || true)
  PORT_VTLS=$(jq -r '[.inbounds[] | select(.type=="vless" and (.transport.type=="ws"))][0].listen_port // empty' "$SB_DIR/sb.json" 2>/dev/null || true)
  HY2_PASS=$(jq -r '[.inbounds[] | select(.type=="hysteria2")][0].users[0].password // empty' "$SB_DIR/sb.json" 2>/dev/null || true)
  TUIC_PASS=$(jq -r '[.inbounds[] | select(.type=="tuic")][0].users[0].password // empty' "$SB_DIR/sb.json" 2>/dev/null || true)
  ANYTLS_PASS=$(jq -r '[.inbounds[] | select(.type=="anytls")][0].users[0].password // empty' "$SB_DIR/sb.json" 2>/dev/null || true)
  SS_KEY=$(jq -r '[.inbounds[] | select(.type=="shadowsocks")][0].password // empty' "$SB_DIR/sb.json" 2>/dev/null || true)
  TROJAN_PASS=$(jq -r '[.inbounds[] | select(.type=="trojan")][0].users[0].password // empty' "$SB_DIR/sb.json" 2>/dev/null || true)
  NAIVE_USER=$(jq -r '[.inbounds[] | select(.type=="naive")][0].users[0].username // empty' "$SB_DIR/sb.json" 2>/dev/null || true)
  NAIVE_PASS=$(jq -r '[.inbounds[] | select(.type=="naive")][0].users[0].password // empty' "$SB_DIR/sb.json" 2>/dev/null || true)
  # 域名链的域名也读回（sslip 临时域名不读：它由本机 IP 重新生成、结果一致）
  local _dom
  _dom=$(jq -r '[.inbounds[] | select(.type=="vless" and (.transport.type=="ws"))][0].tls.server_name // empty' "$SB_DIR/sb.json" 2>/dev/null || true)
  if [[ -n "$_dom" && "$_dom" != "$SNI_SELF" && "$_dom" != *.sslip.io ]] && domain_format_ok "$_dom"; then
    TLS_DOMAIN="$_dom"; TLS_DOMAIN_AUTO=0
  fi
  # 可选字段逐个校验：端口非数字/凭据含非法字符的清掉，走统一补齐
  # 重新生成，不把 sb.json 里的坏值原样落进 auto.env
  local _pk
  for _pk in PORT_REALITY PORT_VMESS PORT_HY2 PORT_TUIC PORT_ANYTLS PORT_SS PORT_TROJAN PORT_NAIVE PORT_VTLS; do
    if [[ "${!_pk:-}" =~ ^[0-9]+$ ]]; then printf -v "$_pk" '%s' "$((10#${!_pk}))"; else printf -v "$_pk" '%s' ""; fi
  done
  for _pk in HY2_PASS TUIC_PASS ANYTLS_PASS SS_KEY TROJAN_PASS NAIVE_USER NAIVE_PASS; do
    env_value_ok "${!_pk:-}" || printf -v "$_pk" '%s' ""
  done
  # 缺失登记：端口或凭据任一读不到，这条链接就会变，先记下来
  IMPORT_MISSING=""
  [[ -n "$PORT_VMESS" ]] || IMPORT_MISSING="$IMPORT_MISSING VMess"
  [[ -n "$PORT_HY2" && -n "$HY2_PASS" ]] || IMPORT_MISSING="$IMPORT_MISSING Hysteria2"
  [[ -n "$PORT_TUIC" && -n "$TUIC_PASS" ]] || IMPORT_MISSING="$IMPORT_MISSING TUIC"
  [[ -n "$PORT_ANYTLS" && -n "$ANYTLS_PASS" ]] || IMPORT_MISSING="$IMPORT_MISSING AnyTLS"
  [[ -n "$PORT_SS" && -n "$SS_KEY" ]] || IMPORT_MISSING="$IMPORT_MISSING Shadowsocks"
  [[ -n "$PORT_TROJAN" && -n "$TROJAN_PASS" ]] || IMPORT_MISSING="$IMPORT_MISSING Trojan"
  [[ -n "$PORT_NAIVE" && -n "$NAIVE_USER" && -n "$NAIVE_PASS" ]] || IMPORT_MISSING="$IMPORT_MISSING Naive"
  [[ -n "$PORT_VTLS" ]] || IMPORT_MISSING="$IMPORT_MISSING VLESS-WS-TLS"
  return 0
}

load_or_gen_identity() {
  if [[ -f "$ENV_FILE" ]]; then
    load_env_file
    # 旧版七合一（coexist-v1.1.4 及更早）env 兼容：Reality 端口键名是
    # PORT_VLESS，其余 UUID/密钥/VMess/HY2/TUIC/AnyTLS/VTLS 键名与本版
    # 一致，直接沿用——身份完整性只看 UUID/密钥四件套，缺的新协议凭据
    # 与端口走统一补齐，UUID 与已有端口一律不漂移
    local _legacy=0
    if [[ -z "${PORT_REALITY:-}" && -n "${PORT_VLESS:-}" ]]; then
      PORT_REALITY="$PORT_VLESS"
      _legacy=1
    fi
    # 旧版的真证书标记（TLS_ACME=1）映射到本版的证书模式
    if [[ "${TLS_ACME:-0}" == "1" && -z "${TLS_CERT_MODE:-}" ]]; then
      TLS_CERT_MODE="acme"
    fi
    if [[ -n "${UUID:-}" && -n "${PRIVKEY:-}" && -n "${PUBKEY:-}" && -n "${SHORTID:-}" ]]; then
      echo "[信息] 检测到已有配置，身份与端口保持不变（幂等重跑）"
      fill_missing_identity "$_legacy"
      maybe_prompt_public_ip
      ensure_tls_domain
      save_env
      return 0
    fi
    echo "[警告] 已有配置不完整，将尝试从现有配置导入或重新生成身份信息"
  fi
  if [[ -f "$SB_DIR/sb.json" ]] && import_identity_from_config; then
    if [[ -z "${IMPORT_MISSING:-}" ]]; then
      echo "[信息] 已从现有 sing-box 配置导入身份与端口，客户端链接保持不变"
    else
      echo "[信息] 已从现有 sing-box 配置导入身份与端口；以下协议在旧配置里读不到凭据/端口、已重新生成，对应链接是新的（其余链接保持不变）：$IMPORT_MISSING"
    fi
    fill_missing_identity 1
    maybe_prompt_public_ip
    ensure_tls_domain
    save_env
    return 0
  fi
  gen_identity
  maybe_prompt_public_ip
  ensure_tls_domain
  save_env
}

# 证书与私钥是否配对（2026-12-15 第二版评测修复）：沿用旧证前除
# 有效期外再比公钥——mv 私钥/证书两步之间断电会留下新私钥+旧证书
# 的不配对组合，私钥损坏而证书完好时旧判据也不会重签，两种情况
# 都是下次启动 TLS 失败且不自愈。比对证书公钥与私钥导出公钥，
# 任一读不出（损坏/不可解析）即判不配对、走重签
cert_key_paired() {
  local _cp _kp
  _cp=$(openssl x509 -noout -pubkey -in "$1" </dev/null 2>/dev/null) || return 1
  _kp=$(openssl pkey -in "$2" -pubout -passin pass: </dev/null 2>/dev/null) || return 1   # -passin 防加密私钥在 pty 下读 /dev/tty 挂口令提示
  [[ -n "$_cp" && "$_cp" == "$_kp" ]]
}

gen_hy2_cert() {
  # 与主证书同一自检口径（2026-12-15 评测修复）：已存在且剩余
  # 有效期 >30 天才沿用；临期/过期/不可解析则重签。有效期维持
  # 3650 天不改 365：HY2 客户端不查 Chromium 的有效期上限（那是
  # Naive 的事），长有效期少轮换、链接 sni 不变；自检只管临期
  # 与损坏，不对剩余 >365 天动手。生成走临时文件+校验+mv，
  # 失败保留旧证（与 gen_certs 同口径）。
  if [[ "${FORCE_CERT_REGEN:-0}" != "1" && -f "$SB_DIR/hy2-cert.pem" && -f "$SB_DIR/hy2-key.pem" ]] \
     && openssl x509 -noout -checkend 2592000 -in "$SB_DIR/hy2-cert.pem" </dev/null >/dev/null 2>&1 \
     && cert_key_paired "$SB_DIR/hy2-cert.pem" "$SB_DIR/hy2-key.pem"; then
    return 0
  fi
  echo "[信息] 生成 Hysteria2 自签证书…"
  local _kc="$SB_DIR/hy2-key.pem.tmp.$$" _cc="$SB_DIR/hy2-cert.pem.tmp.$$"; reg_tmp "$_kc"; reg_tmp "$_cc"
  if ! openssl req -x509 -newkey rsa:2048 -keyout "$_kc" -out "$_cc" \
      -days 3650 -nodes -subj "/CN=${SNI_HY2}" \
      -addext "subjectAltName=DNS:${SNI_HY2}" </dev/null >/dev/null 2>&1 \
     || [[ ! -s "$_cc" || ! -s "$_kc" ]] \
     || ! openssl x509 -noout -in "$_cc" >/dev/null 2>&1; then
    rm -f "$_kc" "$_cc"
    echo "[错误] 自签证书生成失败（旧证书如有已保留）"; exit 1
  fi
  chmod 600 "$_kc"
  mv -f "$_kc" "$SB_DIR/hy2-key.pem" && mv -f "$_cc" "$SB_DIR/hy2-cert.pem" \
    || { rm -f "$_kc" "$_cc"; echo "[错误] 自签证书落盘失败"; exit 1; }
}

# Trojan/TUIC/AnyTLS/Naive/域名链共用的自签证书（CN=$SNI_SELF）；
# HY2 用自己的 hy2-cert.pem（既有链接的 sni 不变），两者互不影响
gen_certs() {
  if [[ "${FORCE_CERT_REGEN:-0}" != "1" && -f "$SB_DIR/cert.pem" && -f "$SB_DIR/private.key" ]]; then
    # 自签证书已存在：只在两种情况下重签，其余沿用旧证——
    # ① 剩余有效期 ≤30 天（365 天新证的到期自检，防一年后悄悄过期）；
    # ② 剩余有效期 >365 天（v1.2.3 及更早的 -days 36500 旧证：Chromium
    #    系 Naive 客户端以 cert validity too long 拒连，重签为 365 天即修，
    #    已装机器下次重跑安装/更新证书时自动换掉旧证）。
    # 判据只用 openssl x509 -checkend（不解析日期串）：-checkend N 秒
    # 返回 0 当且仅当证书在 N 秒内不会过期。证书不可解析时同样重签。
    # 重签对使用者无感：链接不带证书指纹，客户端基本是放行模式。
    if openssl x509 -noout -checkend 2592000 -in "$SB_DIR/cert.pem" >/dev/null 2>&1 \
      && ! openssl x509 -noout -checkend 31536000 -in "$SB_DIR/cert.pem" >/dev/null 2>&1 \
      && cert_key_paired "$SB_DIR/cert.pem" "$SB_DIR/private.key"; then
      echo "[信息] 自签证书已存在，跳过生成"
      return 0
    fi
    echo "[信息] 自签证书需重签（剩余有效期 ≤30 天、旧版超长有效期，或证书与私钥不配对/私钥损坏），重新生成…"
    # 不先删旧证（2026-12-15 评测修复）：新证生成到临时文件、校验
    # 通过才 mv 覆盖，任一步失败旧证原样保留、服务下次重启仍有证
  fi
  # SAN 带上自签伪装域名；有 TLS 域名时一并带上，域名链用同一张证书
  # （进 SAN 前再过一遍格式校验：env 存回的值在 ensure_tls_domain 已复
  # 检，这里是第二道关，防其他入口带着坏值进来被 openssl 当场拒）
  local _san="DNS:$SNI_SELF"
  if [[ -n "${TLS_DOMAIN:-}" && "$TLS_DOMAIN" != "$SNI_SELF" ]] && domain_format_ok "$TLS_DOMAIN"; then
    _san="DNS:$SNI_SELF,DNS:$TLS_DOMAIN"
  fi
  # 再带上本机公网 IP（IP SAN）：纯 IP 型机器（无域名）按 IP 直连时，
  # 不允许 insecure 的客户端靠它完成 TLS 校验；拿不到的地址跳过该项
  local _lip
  for _lip in $(local_ip_set); do
    # 只带公网 IP（2026-12-15 评测修复）：证书对任何连上来的客户端
    # 呈现，内网/ULA 地址进 SAN 等于把内网编址广播出去。域名 SAN
    # 不受此过滤；无公网 IP 时 SAN 至少还有伪装域名（及 TLS 域名）
    if [[ "$_lip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ || "$_lip" == *:* ]] && ip_is_public "$_lip"; then
      _san="$_san,IP:$_lip"
    fi
  done
  echo "[信息] 生成自签证书（CN=$SNI_SELF，SAN=$_san）…"
  # 每一步都判成败：私钥生成失败、req 两种方式都失败、或产物为空/
  # 不可解析，任一情况都当场报错中止——只验「文件存在」会让空/残缺
  # 的证书混过去，到服务启动或客户端校验时才暴露、离根因很远
  local _key_tmp="$SB_DIR/private.key.tmp.$$" _cert_tmp="$SB_DIR/cert.pem.tmp.$$"; reg_tmp "$_key_tmp"; reg_tmp "$_cert_tmp"
  openssl ecparam -genkey -name prime256v1 -out "$_key_tmp" </dev/null 2>/dev/null \
    || { rm -f "$_key_tmp"; echo "[错误] 证书私钥生成失败（openssl ecparam，旧证书如有已保留）"; exit 1; }
  [[ -s "$_key_tmp" ]] || { rm -f "$_key_tmp"; echo "[错误] 证书私钥生成失败（产物为空，旧证书如有已保留）"; exit 1; }
  # 必须带 SAN：现代 TLS 会拒绝只有 CN 的证书
  # （x509: certificate relies on legacy Common Name field）
  if ! openssl req -new -x509 -days 365 -key "$_key_tmp" \
      -out "$_cert_tmp" -subj "/CN=$SNI_SELF" \
      -addext "subjectAltName=$_san" </dev/null 2>/dev/null; then
    # 老版本 OpenSSL 不支持 -addext，回退到配置文件方式
    local _cnf
    _cnf=$(mktemp); reg_tmp "$_cnf"
    cat > "$_cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $SNI_SELF
[ext]
subjectAltName = $_san
EOF
    if ! openssl req -new -x509 -days 365 -key "$_key_tmp" \
        -out "$_cert_tmp" -config "$_cnf" </dev/null 2>/dev/null; then
      rm -f "$_cnf" "$_key_tmp" "$_cert_tmp"
      echo "[错误] 证书生成失败（openssl req 两种方式均失败，旧证书如有已保留）"; exit 1
    fi
    rm -f "$_cnf"
  fi
  if [[ ! -s "$_cert_tmp" || ! -s "$_key_tmp" ]] \
     || ! openssl x509 -noout -in "$_cert_tmp" >/dev/null 2>&1; then
    rm -f "$_key_tmp" "$_cert_tmp"
    echo "[错误] 证书生成失败（产物缺失/为空/不可解析，旧证书如有已保留）"; exit 1
  fi
  chmod 600 "$_key_tmp" 2>/dev/null || true
  mv -f "$_key_tmp" "$SB_DIR/private.key" && mv -f "$_cert_tmp" "$SB_DIR/cert.pem" \
    || { rm -f "$_key_tmp" "$_cert_tmp"; echo "[错误] 证书落盘失败"; exit 1; }
  echo "[信息] 自签证书生成成功"
}

#----------------------------- 6.5 VTLS 真证书（核心内置 ACME） ----------------
# 自有域名验完解析后顺手试签 Let's Encrypt 真证书：用官方核心
# （sing-box 1.14）内置的 ACME（certificate provider 形态，证书与账户
# 存在 $SB_DIR/acme 下、按域名分目录，核心后台自动续期），脚本只做
# 三件事：按本机情况排验证方式、服务起来后限时验呈现的证书是不是
# 公网受信任的真证书、不行就回落自签。不要令牌、不问邮箱（核心以
# 空 contact 建账户，实测可签）。失败不许卡死安装：进程在签发失败
# 时照常运行（实测），脚本这边也有界等待 + 回落兜底。
# 注意：cert.pem 是 TUIC/AnyTLS/Trojan/Naive/VTLS 五家共用的自签，
# 真证书只给 VTLS 一家用（provider 独立存储），互不影响。

# 仓里已签下的证书路径：$1=域名，命中回显路径
acme_stored_cert() {
  local _f
  for _f in "$SB_DIR/acme/certificates"/*/"$1/$1.crt"; do
    [[ -f "$_f" ]] && { printf '%s' "$_f"; return 0; }
  done
  return 1
}

# 验证方式判定（输出空格分隔的尝试顺序，空 = 一条都走不通）：
# HTTP-01 要 80 空闲（核心临时在 80 应答）；TLS-ALPN-01 在 VTLS 就
# 是 443 时借它自己的监听应答（最稳），VTLS 不在 443 时核心要自己
# 占 443 应答、需 443 空闲。排序：VTLS=443 先 ALPN 后 HTTP（443 是
# 这条链必须放行的口子）；VTLS≠443 先 HTTP 后 ALPN（80 最常放行，
# 且日后用户开黄云时 HTTP 还能续期，ALPN 只作 443 空闲时的兜底）。
# 80 被已有网站占用绝不抢占——port_in_use 判到占用就整条跳过。
acme_challenge_plan() {
  local _http=0 _alpn=0 _plan=""
  port_in_use 80 || _http=1
  if [[ "${PORT_VTLS:-}" == "443" ]] || ! port_in_use 443; then _alpn=1; fi
  if [[ "${PORT_VTLS:-}" == "443" ]]; then
    (( _alpn == 1 )) && _plan="$_plan tls-alpn-01"
    (( _http == 1 )) && _plan="$_plan http-01"
  else
    (( _http == 1 )) && _plan="$_plan http-01"
    (( _alpn == 1 )) && _plan="$_plan tls-alpn-01"
  fi
  printf '%s' "${_plan# }"
}

# 给 HTTP-01 在本地防火墙开 80/tcp（走第 8 节的防火墙助手，三家口径
# 与 open_firewall 一致），并记进防火墙记录：它是粘性规则——
# open_firewall 不回收它（核心续期时还要在 80 应答，撤了续期必挂），
# 卸载时随记录一并删
acme_open_port80() {
  fw_apply_one allow 80 tcp
  fw_reload_persist
  if ! fw_recorded_pairs | grep -qx '80/tcp'; then
    reg_tmp "$FW_RULES_FILE.tmp.$$"
    { fw_recorded_pairs; printf '%s\n' '80/tcp'; } | sort -u > "$FW_RULES_FILE.tmp.$$" \
      && mv -f "$FW_RULES_FILE.tmp.$$" "$FW_RULES_FILE"
  fi
}

# 证书模式决策（写配置前调用）：$1=1 才真去试签（域名刚在交互里定
# 下、或菜单里明确选了更新证书/改域名时）；不试签时只维护既有状态
# ——已是 acme 就保持 acme（仓里有证书核心直接用，没有核心起来后
# 自己补签，验证步把关），其余照旧自签。试签也只定「意向」：配置
# 先按 acme 写，服务起来后由 acme_verify_or_fallback 验真伪。
ensure_vtls_cert() {
  local _attempt="${1:-0}"
  ACME_CHALLENGES=""
  if ! is_user_domain; then
    TLS_CERT_MODE="self"; TLS_ACME_CHALLENGE=""
    return 0
  fi
  local _crt
  if [[ "${TLS_CERT_MODE:-self}" == "acme" ]] && _crt=$(acme_stored_cert "$TLS_DOMAIN") \
     && openssl x509 -checkend 2592000 -noout -in "$_crt" >/dev/null 2>&1; then
    echo "[信息] 已有 Let's Encrypt 真证书（$TLS_DOMAIN，到期还远，核心自动续期），继续使用"
    return 0
  fi
  if [[ "$_attempt" != "1" ]]; then
    if [[ "${TLS_CERT_MODE:-self}" == "acme" ]]; then
      # 重跑不主动试签，但已是 acme 的把尝试顺序备好，验证步可换方式兜底
      ACME_CHALLENGES=$(acme_challenge_plan)
      TLS_ACME_CHALLENGE="${ACME_CHALLENGES%% *}"
    else
      TLS_CERT_MODE="self"; TLS_ACME_CHALLENGE=""
    fi
    return 0
  fi
  ACME_CHALLENGES=$(acme_challenge_plan)
  if [[ -z "$ACME_CHALLENGES" ]]; then
    TLS_CERT_MODE="self"; TLS_ACME_CHALLENGE=""
    echo "[警告] 80 与 443 都被占用，这次没法试签真证书：域名链先用自签证书（运行 sbc 选「更新证书」可重试）"
    return 0
  fi
  TLS_CERT_MODE="acme"
  TLS_ACME_CHALLENGE="${ACME_CHALLENGES%% *}"
  # 80 只在真轮到 HTTP-01 时才开（ALPN 先成就不多开一个口子）
  [[ "$TLS_ACME_CHALLENGE" == "http-01" ]] && acme_open_port80
  echo "[信息] $TLS_DOMAIN 解析已验通，顺手试签 Let's Encrypt 真证书（核心内置 ACME，先试 $TLS_ACME_CHALLENGE，签发最长约 3 分钟，不要关闭终端）…"
  echo "       签不成会自动回落自签证书，安装照常完成。"
}

# VTLS 当前呈现的证书是不是公网受信任的（链校验 + 域名匹配都过）。
# staging 证书与自签都过不了系统信任校验，天然被挡下。回环先走
# 127.0.0.1、连不上再试 [::1]：bindv6only=1 或核心只绑 v6 的机器上
# 只验 v4 回环会假阴性、触发不必要的自签回落
vtls_cert_trusted() {
  local _host _out
  for _host in "127.0.0.1" "[::1]"; do
    _out=$(echo | openssl s_client -connect "${_host}:${PORT_VTLS}" -servername "$TLS_DOMAIN" \
      -verify_hostname "$TLS_DOMAIN" 2>/dev/null || true)
    if [[ -z "$_out" ]]; then
      # 老版 openssl 的 s_client 没有 -verify_hostname：退回只验链
      _out=$(echo | openssl s_client -connect "${_host}:${PORT_VTLS}" -servername "$TLS_DOMAIN" 2>/dev/null || true)
    fi
    printf '%s' "$_out" | grep -q "Verify return code: 0" && return 0
  done
  return 1
}

# 以真实客户端姿势验域名链：不跳过证书校验地做一次 WS 握手（curl
# 会带 ALPN 并验信任链），101 才算真能用。只验 s_client 的信任链会
# 假通过——ALPN 协商坏了时 s_client 照样过、真实客户端全灭（实测）。
# 回环同样 v4 优先、失败再试 v6（理由同 vtls_cert_trusted）
vtls_real_handshake() {
  local _host _code
  for _host in "127.0.0.1" "[::1]"; do
    _code=$(curl -s --max-time 8 --resolve "${TLS_DOMAIN}:${PORT_VTLS}:${_host}" \
      "https://${TLS_DOMAIN}:${PORT_VTLS}/${UUID}-vt" \
      -H "Connection: Upgrade" -H "Upgrade: websocket" \
      -H "Sec-WebSocket-Version: 13" -H "Sec-WebSocket-Key: x3JJHMbDL1EzLkh9GBhXDw==" \
      -o /dev/null -w '%{http_code}' 2>/dev/null || true)
    [[ "$_code" == "101" ]] && return 0
  done
  return 1
}

# 服务起来后的把关（acme 意向时调用）：每 5 秒验一次（呈现证书受
# 信任 + 真实 WS 握手能通），最长约 3 分钟没等到就换下一种验证方式
# 重写配置重启再验（与 ensure_vtls_cert「签发最长约 3 分钟」的文案
# 对齐：Let's Encrypt 多点验证优先走 AAAA 时更慢，等太短会在签发
# 完成前误判失败）；全不行回落自签（重写配置 + 重启 + 提示菜单
# 「更新证书」可重试）。成功与回落都会 save_env 落定模式。返回 0=
# 真证书生效，1=已回落自签。
acme_verify_or_fallback() {
  [[ "${TLS_CERT_MODE:-self}" == "acme" ]] || return 0
  local _tries="${ACME_VERIFY_TRIES:-36}" _i _rest
  while true; do
    for _i in $(seq 1 "$_tries"); do
      if vtls_cert_trusted && vtls_real_handshake; then
        echo "[信息] Let's Encrypt 真证书已生效（$TLS_DOMAIN，核心自动续期）"
        DOMAIN_ORANGE_NOTE="备注：域名 $TLS_DOMAIN 用的是 Let's Encrypt 真证书（核心自动续期），VTLS 链接已去掉「允许不安全」。现在可以去面板把这条记录的黄云打开，SSL 模式选「完全（严格）」即可；链接不用换。"
        save_env
        return 0
      fi
      sleep 5
    done
    _rest="${ACME_CHALLENGES#* }"
    if [[ -n "$_rest" && "$_rest" != "$ACME_CHALLENGES" ]]; then
      ACME_CHALLENGES="$_rest"
      TLS_ACME_CHALLENGE="${_rest%% *}"
      echo "[警告] 真证书还没签下来，换 $TLS_ACME_CHALLENGE 方式再试一轮（最长约 3 分钟）…"
      [[ "$TLS_ACME_CHALLENGE" == "http-01" ]] && acme_open_port80
      # write_config 校验失败是 exit 退出：放子进程里挡住，失败就放弃
      # 换方式、直接走下面的回落自签（磁盘上仍是上一份可用配置）
      if ! ( write_config ); then
        echo "[错误] 换验证方式时新配置校验失败，放弃换方式，直接回落自签"
        break
      fi
      restart_service
      continue
    fi
    break
  done
  echo "[警告] 真证书这次没签成（多半是 80/443 公网进不来或被占用），域名链回落自签证书，安装照常完成；放行端口后运行 sbc 选「更新证书」可重试。"
  TLS_CERT_MODE="self"
  TLS_ACME_CHALLENGE=""
  ACME_CHALLENGES=""
  DOMAIN_ORANGE_NOTE="备注：域名 $TLS_DOMAIN 这条记录现在是灰云（仅解析）。装完了，你可以去面板把它的黄云（橙色云代理）打开；注意 SSL 模式选「完全」，不要选「完全（严格）」——源站是自签证书，严格模式会报错。链接不用换。真证书这次没签成，放行 80/443 后运行 sbc 选「更新证书」可重试。"
  # 先写配置成功再落 env：裸调用 write_config 的 exit 会把整个安装
  # 杀掉、还留下 env 已是 self、配置仍是 acme 的不一致。子进程挡住
  # exit，失败就保留原配置与原 env 不动、只报错返回，安装照常收尾
  if ! ( write_config ); then
    echo "[错误] 回落自签时新配置校验失败：已保留原配置不变，请稍后运行 sbc 选「更新证书」重试"
    TLS_CERT_MODE="acme"
    return 1
  fi
  save_env
  restart_service
  return 1
}

#----------------------------- 6.9 写操作事务（备份—写—验—回滚）--------------
# 菜单里的写操作（改域名/换端口/重置身份/更新证书/WARP 切换）统一走这套
# 节奏：先 state_backup 备份 env＋配置＋WARP 状态＋证书，写配置走
# apply_write_config（子进程跑 write_config、挡住它校验失败时的 exit），
# 失败 state_rollback 恢复并重启旧配置；全部成功后 state_clear_backup。
# 备份在「重启验活成功之后」才删——回滚途中再失败，备份仍在手边。
state_backup() {
  local _f
  for _f in "$ENV_FILE" "$SB_DIR/sb.json" "$WARP_ENV_FILE" \
            "$SB_DIR/cert.pem" "$SB_DIR/private.key" \
            "$SB_DIR/hy2-cert.pem" "$SB_DIR/hy2-key.pem"; do
    if [[ -f "$_f" ]]; then
      # 备份失败不许静默：拿残缺备份或上一轮残留的 .bak 去回滚，会恢
      # 复出新旧混合的状态、比不回滚更糟——立即报错中止本次操作
      cp -f "$_f" "$_f.bak" || { echo "[错误] 备份 $_f 失败（磁盘满或权限问题），本次操作已中止、未做任何修改" >&2; return 1; }
    else
      rm -f "$_f.bak"
    fi
  done
}

state_clear_backup() {
  rm -f "$ENV_FILE.bak" "$SB_DIR/sb.json.bak" "$WARP_ENV_FILE.bak" \
        "$SB_DIR/cert.pem.bak" "$SB_DIR/private.key.bak" \
        "$SB_DIR/hy2-cert.pem.bak" "$SB_DIR/hy2-key.pem.bak"
}

# 单个文件的恢复：有 .bak 就恢复，没有就删掉现文件——「原本不存在」
# 对全部文件一视同仁，不让没备份的新文件留下来冒充旧状态
state_restore_one() {
  local _f="$1"
  if [[ -f "$_f.bak" ]]; then
    cp -f "$_f.bak" "$_f" || true
  else
    rm -f "$_f"
  fi
}

# 恢复备份并重启旧配置。重启验活成功才清备份，失败则保留备份并明确报错
state_rollback() {
  local _f
  state_restore_one "$ENV_FILE"
  state_restore_one "$SB_DIR/sb.json"
  state_restore_one "$WARP_ENV_FILE"
  for _f in cert.pem private.key hy2-cert.pem hy2-key.pem; do
    state_restore_one "$SB_DIR/$_f"
  done
  # env 回读改 grep 解析（与 warp.env/argo.env 的「只解析、从不 source」
  # 同口径）：回滚是补救路径，更不该把状态文件当 shell 代码跑一遍
  local _k _v
  for _k in UUID PRIVKEY PUBKEY SHORTID PORT_REALITY PORT_VLESS PORT_VMESS PORT_HY2 \
            PORT_TUIC PORT_ANYTLS PORT_SS PORT_TROJAN PORT_NAIVE PORT_VTLS \
            HY2_PASS SS_KEY TROJAN_PASS TUIC_PASS ANYTLS_PASS NAIVE_USER NAIVE_PASS \
            TLS_DOMAIN TLS_DOMAIN_AUTO TLS_CERT_MODE TLS_ACME_CHALLENGE PUBLIC_IP; do
    _v=""
    if [[ -f "$ENV_FILE" ]]; then
      _v=$(grep "^${_k}=" "$ENV_FILE" 2>/dev/null | cut -d'"' -f2 || true)
    fi
    # 空值也回写（2026-12-15 评测修复）：旧 env 里是空、操作中改成
    # 非空时，跳过空值会让内存变量停留在未回滚的新值；grep 无匹配
    # （键不存在）时 _v 同样为空，回写为空正好覆盖该情形。env 文件
    # 整个不存在（无 .bak，全新装机失败被 state_restore_one 删除）时
    # 同样全部置空（2026-12-15 第二版评测修复）：旧写法整段跳过，
    # 内存变量停留在操作中的新值，同会话后续操作会用未回滚的值
    printf -v "$_k" '%s' "$_v"
  done
  if ( setup_service ); then
    state_clear_backup
  else
    echo "[错误] 已恢复修改前的配置，但服务重启失败；备份文件（*.bak）仍保留在 $SB_DIR，请手动处理" >&2
  fi
}

# 子进程跑 write_config：它校验失败时是 exit 退出，在子进程里挡住，
# 失败即回滚到 state_backup 时的状态并返回 1，调用方据此中止本次操作
apply_write_config() {
  if ! ( write_config ); then
    echo "[错误] 新配置生成/校验失败，已自动回滚到修改前的状态，本次操作未生效"
    state_rollback
    return 1
  fi
  return 0
}

#----------------------------- 7. 写配置 --------------------------------------
write_config() {
  echo "[信息] 写入 sing-box 配置（九个入站）…"
  # 域名 TLS 入站的 tls 段两种形态：默认本地自签证书（与七合一 VTLS
  # 口径对齐，链接带 allowInsecure）；自有域名且 ACME 意向成立时改走
  # 核心内置 ACME 真证书（certificate provider，见 6.5 节）——意向只
  # 是先按 acme 写配置，服务起来后验证步验到真证书才算数，验不到
  # 回落自签重写。其余入站始终用共用自签 cert.pem，不受影响。
  local _tls_sni="${TLS_DOMAIN:-$SNI_SELF}" vtls_tls _acme_json=""
  if [[ "${TLS_CERT_MODE:-self}" == "acme" ]] && is_user_domain; then
    local _dis_http=false _dis_alpn=false
    case "${TLS_ACME_CHALLENGE:-}" in
      http-01) _dis_alpn=true ;;
      tls-alpn-01) _dis_http=true ;;
    esac
    _acme_json="  \"certificate_providers\": [{\"type\": \"acme\", \"tag\": \"acme-vtls\", \"domain\": [\"$_tls_sni\"], \"data_directory\": \"$SB_DIR/acme\", \"disable_http_challenge\": $_dis_http, \"disable_tls_alpn_challenge\": $_dis_alpn}],
"
    # alpn 必须显式写 http/1.1：provider 模式下核心的 TLS 配置不带
    # 它时，带 ALPN 的客户端（curl / 多数 sing-box 客户端）会被服务器
    # 以 no_application_protocol 告警直接拒绝（USARM 实测定位）；
    # 文件证书模式没这毛病，故只在 acme 分支加
    vtls_tls="\"enabled\": true, \"server_name\": \"$_tls_sni\", \"alpn\": [\"http/1.1\"], \"certificate_provider\": \"acme-vtls\""
  else
    vtls_tls="\"enabled\": true, \"server_name\": \"$_tls_sni\", \"certificate_path\": \"$SB_DIR/cert.pem\", \"key_path\": \"$SB_DIR/private.key\""
  fi
  # WARP 出站：状态在 warp.env（菜单 WARP 出站管理）；关闭或注册参数不全时
  # 不生成任何 WARP 配置（零成本），换端口/身份/域名等重写配置时原样保留
  load_warp_env
  local _warp_tail="" _ep_tail="" _warp_route=""
  if [[ "$WARP_MODE" != "off" ]]; then
    if warp_profile_complete; then
      local _ep
      _ep=$(warp_endpoint_json)
      _ep_tail=",
  \"endpoints\": [$_ep]"
      # route 字段与探针共用 warp_route_extra 一处生成：有 v6 出口时
      # 两种模式都显式让 v6 目标直连、其余落 warp（分流写在 route
      # 本身，与菜单文案一致）
      _warp_route=$(warp_route_extra)
    else
      echo "[警告] WARP 模式为 $WARP_MODE 但注册参数不齐全，本次配置不启用 WARP（可在菜单「WARP 出站」里重新开启）"
    fi
  fi
  # 尾段组装：受限/无 v6 出口自适应（restricted_net_tail）判假时返回空；判真时
  # 其 route 对象需与 WARP 的 route 字段合并（把 _warp_route 作为 $1 传入）。
  # DNS 外部解析探活先在主 shell 预热（结果缓存、子 shell 继承，见
  # dns_external_pick）；纯 v6 且 WARP 未兜底时走 DNS64、不探外部
  if [[ -n "$_warp_route" ]] || ! no_v4_egress; then dns_external_pick; fi
  local _net_tail
  _net_tail=$(restricted_net_tail "$_warp_route")
  if [[ -n "$_warp_route" && -z "$_net_tail" ]]; then
    _warp_tail="$_ep_tail,
  \"route\": {$_warp_route}"
  else
    _warp_tail="$_ep_tail$_net_tail"
  fi
  if restricted_net_env; then echo "[信息] 检测到受限容器网络，已启用受限网络自适应（DNS 按外部探活结果选择）"; fi
  if no_v6_egress; then echo "[信息] 检测到本机无 IPv6 出口，已启用 IPv4 优先解析（IPv6 目标快速失败、回落 v4）"; fi
  if no_v4_egress && [[ "$WARP_MODE" == "off" ]]; then
    echo "[警告] 检测到本机无 IPv4 出口且 WARP 未开启：域名经 DNS64 解析可用，但 IPv4 字面地址不可达（配置已让其快速失败）；需要 v4 字面可达请在菜单开启 WARP 出站"
  fi
  # 先写临时文件、校验通过再改名：校验失败时旧 sb.json 原样保留，不留
  # 「env 已是新值、配置已被坏文件覆盖」的半成品
  local _cfg_tmp="$SB_DIR/sb.json.tmp.$$"; reg_tmp "$_cfg_tmp"
  cat > "$_cfg_tmp" <<EOF
{
  "log": {"level": "info", "timestamp": true},
  "inbounds": [
    {
      "type": "vless", "tag": "reality-in",
      "listen": "::", "listen_port": $PORT_REALITY,
      "users": [{"uuid": "$UUID", "flow": "xtls-rprx-vision"}],
      "tls": {
        "enabled": true, "server_name": "$SNI_REALITY",
        "reality": {
          "enabled": true,
          "handshake": {"server": "$SNI_REALITY", "server_port": 443},
          "private_key": "$PRIVKEY",
          "short_id": ["$SHORTID"]
        }
      }
    },
    {
      "type": "vmess", "tag": "vmess-ws-in",
      "listen": "::", "listen_port": $PORT_VMESS,
      "users": [{"uuid": "$UUID", "alterId": 0}],
      "transport": {
        "type": "ws", "path": "${UUID}-vm",
        "max_early_data": 2048, "early_data_header_name": "Sec-WebSocket-Protocol"
      },
      "tls": {"enabled": false}
    },
    {
      "type": "hysteria2", "tag": "hy2-in",
      "listen": "::", "listen_port": $PORT_HY2,
      "users": [{"name": "main", "password": "$HY2_PASS"}],
      "tls": {
        "enabled": true, "server_name": "$SNI_HY2",
        "certificate_path": "$SB_DIR/hy2-cert.pem",
        "key_path": "$SB_DIR/hy2-key.pem"
      }
    },
    {
      "type": "tuic", "tag": "tuic-in",
      "listen": "::", "listen_port": $PORT_TUIC,
      "users": [{"uuid": "$UUID", "password": "$TUIC_PASS"}],
      "congestion_control": "bbr",
      "tls": {
        "enabled": true, "alpn": ["h3"],
        "certificate_path": "$SB_DIR/cert.pem",
        "key_path": "$SB_DIR/private.key"
      }
    },
    {
      "type": "anytls", "tag": "anytls-in",
      "listen": "::", "listen_port": $PORT_ANYTLS,
      "users": [{"password": "$ANYTLS_PASS"}],
      "padding_scheme": [],
      "tls": {
        "enabled": true,
        "certificate_path": "$SB_DIR/cert.pem",
        "key_path": "$SB_DIR/private.key"
      }
    },
    {
      "type": "shadowsocks", "tag": "ss-in",
      "listen": "::", "listen_port": $PORT_SS,
      "method": "$SS_METHOD",
      "password": "$SS_KEY"
    },
    {
      "type": "trojan", "tag": "trojan-in",
      "listen": "::", "listen_port": $PORT_TROJAN,
      "users": [{"password": "$TROJAN_PASS"}],
      "tls": {
        "enabled": true, "server_name": "$SNI_SELF",
        "certificate_path": "$SB_DIR/cert.pem",
        "key_path": "$SB_DIR/private.key"
      }
    },
    {
      "type": "naive", "tag": "naive-in",
      "listen": "::", "listen_port": $PORT_NAIVE,
      "users": [{"username": "$NAIVE_USER", "password": "$NAIVE_PASS"}],
      "tls": {
        "enabled": true, "server_name": "$SNI_SELF",
        "certificate_path": "$SB_DIR/cert.pem",
        "key_path": "$SB_DIR/private.key"
      }
    },
    {
      "type": "vless", "tag": "vtls-in",
      "listen": "::", "listen_port": ${PORT_VTLS:-443},
      "users": [{"uuid": "$UUID"}],
      "transport": {
        "type": "ws", "path": "${UUID}-vt",
        "max_early_data": 2048, "early_data_header_name": "Sec-WebSocket-Protocol"
      },
      "tls": { $vtls_tls }
    }
  ],
${_acme_json}  "outbounds": [{"type": "direct", "tag": "direct"}]${_warp_tail}
}
EOF
  chmod 600 "$_cfg_tmp"   # 内含 Reality 私钥等凭据，按密钥文件对待
  if ! "$SB_DIR/sing-box" check -c "$_cfg_tmp" >/dev/null 2>&1; then
    rm -f "$_cfg_tmp"
    echo "[错误] 配置校验失败（旧配置未动）"
    exit 1
  fi
  mv -f "$_cfg_tmp" "$SB_DIR/sb.json"
  echo "[信息] 配置校验通过"
}

#----------------------------- 7.5 cron 守护 ----------------------------------
# Argo 隧道与无 systemd 时的 sing-box 自启都依赖 crontab 的 @reboot 条目，
# 但装好 crontab 命令不等于 cron 守护在运行（RHEL 系装完 cronie 默认不
# 启用），这里统一保证
ensure_cron_running() {
  if [[ -d /run/systemd/system ]] || pidof systemd >/dev/null 2>&1; then
    local unit=""
    if systemctl cat cron >/dev/null 2>&1; then unit="cron";
    elif systemctl cat crond >/dev/null 2>&1; then unit="crond"; fi
    if [[ -n "$unit" ]]; then
      systemctl enable --now "$unit" >/dev/null 2>&1 || true
      if systemctl is-active --quiet "$unit"; then
        echo "[信息] cron 服务运行中（$unit），@reboot 自启可用"
        return 0
      fi
    fi
    echo "[警告] 未能启用 cron 服务：重启后 Argo 隧道（及无 systemd 时的 sing-box）无法自动拉起，请手动启用 cron/crond 服务"
  else
    # 无 systemd（OpenRC/sysvinit 等）：本节开头承诺的「统一保证」在这
    # 类系统上落地为验活——守护在跑就明说，不在就警告（脚本无权替这
    # 类系统拉起服务，只能提醒），不让整段静默落空
    if pgrep -x cron >/dev/null 2>&1 || pgrep -x crond >/dev/null 2>&1 || pgrep -x dcron >/dev/null 2>&1; then
      echo "[信息] cron 守护运行中（非 systemd 环境），@reboot 自启可用"
    else
      echo "[警告] 未检测到 cron 守护进程：重启后 Argo 隧道（及无 systemd 时的 sing-box）无法自动拉起，请手动启动 cron 服务"
    fi
  fi
}

#----------------------------- 8. 防火墙 --------------------------------------
# 规则生命周期（记录文件 $FW_RULES_FILE，每行一个「端口/协议」）：
# 按协议最小化放行——Reality/VMess/AnyTLS/Trojan/Naive/VTLS 只走 TCP、
# HY2/TUIC 只走 UDP、SS 两者都要，不再九端口 TCP+UDP 全开白扩攻击面。
# 每次 open_firewall 按期望集全量放行（各后端都幂等），再把记录里有、
# 期望里没有的旧规则逐条回收（换端口/重置身份后旧口不再留着）；卸载
# 按记录逐条删。80/tcp 是 ACME 的粘性记录：open_firewall 不回收它
# （核心续期要用），只在卸载时随记录删除。

# 当前应放行的「端口/协议」集合（每行一个，排序去重）
fw_desired_pairs() {
  printf '%s\n' \
    "${PORT_REALITY:-}/tcp" "${PORT_VMESS:-}/tcp" "${PORT_HY2:-}/udp" "${PORT_TUIC:-}/udp" \
    "${PORT_ANYTLS:-}/tcp" "${PORT_SS:-}/tcp" "${PORT_SS:-}/udp" "${PORT_TROJAN:-}/tcp" \
    "${PORT_NAIVE:-}/tcp" "${PORT_VTLS:-}/tcp" | grep -E '^[0-9]+/(tcp|udp)$' | sort -u
}

fw_recorded_pairs() {
  [[ -f "$FW_RULES_FILE" ]] || return 0
  grep -E '^[0-9]+/(tcp|udp)$' "$FW_RULES_FILE" 2>/dev/null | sort -u || true
}

fw_write_record() {  # 标准输入读入「端口/协议」行，排序去重后原子落盘
  reg_tmp "$FW_RULES_FILE.tmp.$$"
  sort -u > "$FW_RULES_FILE.tmp.$$" && mv -f "$FW_RULES_FILE.tmp.$$" "$FW_RULES_FILE"
}

# 对单个「端口/协议」在各后端执行 allow|delete：firewalld（永久规则）、
# ufw、iptables＋ip6tables 三家口径一致，全部 || true——单个后端失败
# （含个别版本 firewall-cmd 对 ALREADY_ENABLED 返回非零）不许中断安装
# ufw status 先捕获再判：直接管道 grep -q 时 grep 命中即退出、ufw 写
# 剩余输出吃 SIGPIPE，pipefail 下整条管道判失败、active 被误判未启用
ufw_active() {
  command -v ufw >/dev/null 2>&1 || return 1
  local _s
  _s=$(ufw status 2>/dev/null || true)
  [[ "$_s" == *"Status: active"* ]]
}

fw_apply_one() {  # $1=allow|delete $2=port $3=proto
  local _act="$1" _p="$2" _pr="$3"
  if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
    if [[ "$_act" == "allow" ]]; then
      firewall-cmd --permanent --add-port="${_p}/${_pr}" >/dev/null 2>&1 || true
    else
      firewall-cmd --permanent --remove-port="${_p}/${_pr}" >/dev/null 2>&1 || true
    fi
  fi
  if ufw_active; then
    if [[ "$_act" == "allow" ]]; then
      ufw allow "${_p}/${_pr}" >/dev/null 2>&1 || true
    else
      ufw delete allow "${_p}/${_pr}" >/dev/null 2>&1 || true
    fi
  fi
  if command -v iptables >/dev/null 2>&1; then
    if [[ "$_act" == "allow" ]]; then
      iptables -C INPUT -p "$_pr" --dport "$_p" -j ACCEPT 2>/dev/null \
        || iptables -I INPUT 1 -p "$_pr" --dport "$_p" -j ACCEPT 2>/dev/null || true
    else
      iptables -D INPUT -p "$_pr" --dport "$_p" -j ACCEPT 2>/dev/null || true
    fi
  fi
  if command -v ip6tables >/dev/null 2>&1; then
    if [[ "$_act" == "allow" ]]; then
      ip6tables -C INPUT -p "$_pr" --dport "$_p" -j ACCEPT 2>/dev/null \
        || ip6tables -I INPUT 1 -p "$_pr" --dport "$_p" -j ACCEPT 2>/dev/null || true
    else
      ip6tables -D INPUT -p "$_pr" --dport "$_p" -j ACCEPT 2>/dev/null || true
    fi
  fi
}

fw_reload_persist() {
  if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
    firewall-cmd --reload >/dev/null 2>&1 || true
  fi
  if command -v iptables >/dev/null 2>&1; then
    command -v netfilter-persistent >/dev/null 2>&1 && netfilter-persistent save >/dev/null 2>&1 || true
  fi
}

open_firewall() {
  local _desired _recorded _stale _pair _p _ufw_s
  _desired=$(fw_desired_pairs)
  if [[ -f "$FW_RULES_FILE" ]]; then
    _recorded=$(fw_recorded_pairs)
  else
    # 无记录（旧版装机或全新机）：按旧版「九端口 TCP+UDP 全放行」的形
    # 状假定既有记录，让下面的回收把旧版多开的那半边一并清掉；全新
    # 机上这些删除都是查无此规则的无操作
    _recorded=$(for _p in ${PORT_REALITY:-} ${PORT_VMESS:-} ${PORT_HY2:-} ${PORT_TUIC:-} ${PORT_ANYTLS:-} ${PORT_SS:-} ${PORT_TROJAN:-} ${PORT_NAIVE:-} ${PORT_VTLS:-}; do
        printf '%s\n' "$_p/tcp" "$_p/udp"
      done | grep -E '^[0-9]+/(tcp|udp)$' | sort -u)
  fi
  echo "[信息] 放行防火墙端口（按协议拆分）：$(printf '%s' "$_desired" | tr '\n' ' ')…"
  while IFS= read -r _pair; do
    [[ -n "$_pair" ]] || continue
    fw_apply_one allow "${_pair%/*}" "${_pair#*/}"
  done <<< "$_desired"
  # 回收旧规则：记录里有、期望里没有的（80/tcp 粘性记录除外）
  _stale=$(comm -23 <(printf '%s\n' "$_recorded") <(printf '%s\n' "$_desired") | grep -vx '80/tcp' || true)
  if [[ -n "${_stale// }" ]]; then
    echo "[信息] 回收不再使用的旧防火墙规则：$(printf '%s' "$_stale" | tr '\n' ' ')"
    while IFS= read -r _pair; do
      [[ -n "$_pair" ]] || continue
      fw_apply_one delete "${_pair%/*}" "${_pair#*/}"
    done <<< "$_stale"
  fi
  fw_reload_persist
  # 落盘新记录：期望集＋粘性的 80/tcp（此前记过就保留）
  if printf '%s\n' "$_recorded" | grep -qx '80/tcp'; then
    { printf '%s\n' "$_desired"; printf '%s\n' '80/tcp'; } | fw_write_record
  else
    printf '%s\n' "$_desired" | fw_write_record
  fi
  # 验活：任一后端能查到第一个端口（Reality，TCP）的规则即算放行成功
  local first_port="${PORT_REALITY:-}" fw_ok=0
  if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null \
     && firewall-cmd --list-ports 2>/dev/null | grep -qw "${first_port}/tcp"; then
    fw_ok=1
  elif ufw_active && { _ufw_s=$(ufw status 2>/dev/null || true); grep -qw "$first_port" <<<"$_ufw_s"; }; then
    fw_ok=1
  elif command -v iptables >/dev/null 2>&1 \
     && iptables -C INPUT -p tcp --dport "$first_port" -j ACCEPT 2>/dev/null; then
    fw_ok=1
  elif command -v ip6tables >/dev/null 2>&1 \
     && ip6tables -C INPUT -p tcp --dport "$first_port" -j ACCEPT 2>/dev/null; then
    fw_ok=1
  fi
  if (( fw_ok == 1 )); then
    echo "[信息] 防火墙已放行"
  else
    echo "[警告] 未能确认防火墙放行成功（本机可能使用纯 nftables 等未覆盖的防火墙）"
    echo "[警告] 请手动按协议放行：Reality/VMess/AnyTLS/Trojan/Naive/VTLS 走 TCP、HY2/TUIC 走 UDP、SS 两者（端口见上），云厂商安全组同样需要放行"
  fi
}

fix_selinux() {
  if command -v getenforce >/dev/null 2>&1 && [[ "$(getenforce 2>/dev/null)" == "Enforcing" ]]; then
    # 先试窄修复：给九个端口打 semanage 标签（http_port_t 是服务类端口
    # 的通用标签），全成功就保持 Enforcing、不动系统级策略；任一步
    # 失败（或没有 semanage）才回退整机 Permissive 并醒目提示
    if command -v semanage >/dev/null 2>&1; then
      local _ok=1 _pair
      for _pair in $(fw_desired_pairs); do
        semanage port -a -t http_port_t -p "${_pair#*/}" "${_pair%/*}" 2>/dev/null \
          || semanage port -m -t http_port_t -p "${_pair#*/}" "${_pair%/*}" 2>/dev/null \
          || _ok=0
      done
      if (( _ok == 1 )); then
        echo "[信息] SELinux 为 Enforcing：已给九个节点端口打上 semanage 端口标签，保持 Enforcing 不变"
        return 0
      fi
      echo "[警告] semanage 端口打标未全部成功，回退到 Permissive 方案"
    fi
    echo "[警告] 检测到 SELinux 为 Enforcing 且无法用端口标签放行，切换为 Permissive（卸载时不自动还原，卸载结尾会再提醒）…"
    setenforce 0 2>/dev/null || true
    [[ -f /etc/selinux/config ]] && sed -i 's/^SELINUX=enforcing/SELINUX=permissive/' /etc/selinux/config
  fi
}

ensure_time_sync() {
  if command -v timedatectl >/dev/null 2>&1; then
    timedatectl set-ntp true >/dev/null 2>&1 || true
  fi
}

#----------------------------- 9. 服务 ----------------------------------------
setup_service() {
  # 重启前重探 DNS（刚写完配置的安装路径 120 秒内自动跳过，见
  # dns_reprobe_on_restart；更新核心/回滚等独立重启在此真探）
  dns_reprobe_on_restart
  echo "[信息] 配置并启动服务…"
  if [[ -d /run/systemd/system ]] || pidof systemd >/dev/null 2>&1; then
    # 服务名处理（沿用旧版七合一）：旧版用通名 sing-box.service，若是本
    # 脚本家族装的（ExecStart 指向 $SB_DIR）则迁移到专属名 $UNIT；若是
    # 别人装的 sing-box 则不碰它，只警告，本脚本用专属名与其共存
    local legacy_unit="/etc/systemd/system/sing-box.service"
    if [[ -f "$legacy_unit" ]]; then
      if grep -q "$SB_DIR/sing-box" "$legacy_unit"; then
        systemctl disable --now sing-box >/dev/null 2>&1 || true
        rm -f "$legacy_unit"
        echo "[信息] 已把服务名从 sing-box 迁移为 $UNIT"
      else
        echo "[警告] 检测到已存在的 sing-box 服务（非本脚本安装）：本脚本改用 $UNIT 与其共存，请注意端口不要冲突"
      fi
    fi
    # unit 原子落盘（先写临时文件再改名），别让写一半的 unit 被
    # daemon-reload 读到；收紧项：ProtectSystem=strict 把系统目录只读
    # 挂载，服务只需写 $SB_DIR（配置/证书/ACME 数据都在里面），单独
    # 以 ReadWritePaths 放行——核心不写家目录与其他路径，实测无碍
    local _unit_tmp="/etc/systemd/system/${UNIT}.service.tmp"; reg_tmp "$_unit_tmp"
    cat > "$_unit_tmp" <<EOF
[Unit]
Description=sing-box-coexist service
After=network.target nss-lookup.target

[Service]
User=root
WorkingDirectory=$SB_DIR
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
Environment=GOMEMLIMIT=128MiB
Environment=GOGC=50
ExecStart=$SB_DIR/sing-box run -c $SB_DIR/sb.json
Restart=on-failure
RestartSec=10
LimitNOFILE=infinity
ProtectSystem=strict
ReadWritePaths=$SB_DIR

[Install]
WantedBy=multi-user.target
EOF
    [[ -s "$_unit_tmp" ]] || { echo "[错误] 服务 unit 写盘失败（产物为空）" >&2; rm -f "$_unit_tmp"; return 1; }
    mv -f "$_unit_tmp" "/etc/systemd/system/${UNIT}.service" \
      || { echo "[错误] 服务 unit 落盘失败" >&2; rm -f "$_unit_tmp"; return 1; }
    systemctl daemon-reload || { echo "[错误] systemctl daemon-reload 失败" >&2; return 1; }
    systemctl enable "$UNIT" >/dev/null 2>&1 || true
    systemctl restart "$UNIT" || true
    sleep 2
    if systemctl is-active --quiet "$UNIT"; then
      echo "[信息] sing-box-coexist 运行中"
    else
      echo "[错误] 服务启动失败，日志如下："
      journalctl -u "$UNIT" --no-pager -n 20 2>/dev/null || true
      exit 1
    fi
  else
    echo "[警告] 未检测到 systemd，改用后台方式启动（带同样的内存刹车参数）"
    pkill -f "$SB_DIR/sing-box run -c $SB_DIR/sb.json" >/dev/null 2>&1 || true
    GOMEMLIMIT=128MiB GOGC=50 nohup "$SB_DIR/sing-box" run -c "$SB_DIR/sb.json" \
      >/var/log/sing-box-coexist.log 2>&1 9>&- &
    sleep 2
    pgrep -f "$SB_DIR/sing-box run -c $SB_DIR/sb.json" >/dev/null || { echo "[错误] 后台启动失败"; exit 1; }
    if command -v crontab >/dev/null 2>&1; then
      (crontab -l 2>/dev/null | grep -v "sing-box-coexist" ; echo "@reboot sleep 10 && GOMEMLIMIT=128MiB GOGC=50 $SB_DIR/sing-box run -c $SB_DIR/sb.json >/var/log/sing-box-coexist.log 2>&1") | crontab - >/dev/null 2>&1 || true
    fi
    echo "[信息] sing-box-coexist 已在后台启动"
  fi
}

# 重启并验活：验活通过返回 0、失败返回 1（此前恒返回 0，调用方看
# 返回值时感知不到失败）。不关心成败的调用方请显式 || true 承接——
# 本函数自己的 [错误] 输出与日志摘录照常打，不会静默
restart_service() {
  # 重启前重探 DNS：默认外部、外部不行内部，全程贯彻（菜单重启与
  # 各写操作后的重启都经此处；刚写完配置的 120 秒内不重复探）
  dns_reprobe_on_restart
  # 分流只认 systemd 是否真在跑：无 systemd 的机器上残留 unit 文件会让
  # 「is-active 或 unit 存在」的旧判法误入 systemctl 路径、失败后永不回退
  if [[ -d /run/systemd/system ]] || pidof systemd >/dev/null 2>&1; then
    systemctl restart "$UNIT" && echo "[信息] 已重启" || echo "[错误] 重启失败"
    # 重启后验活（与 setup_service 对齐）：systemctl restart 返回成功不等于进程
    # 活着——新配置若端口冲突，进程随即退出，不验活就会打印新链接报喜（静默失败）
    sleep 2
    if systemctl is-active --quiet "$UNIT"; then
      return 0
    fi
    echo "[错误] 重启后服务未运行，日志如下："
    journalctl -u "$UNIT" --no-pager -n 20 2>/dev/null || true
    return 1
  else
    pkill -f "$SB_DIR/sing-box run -c $SB_DIR/sb.json" >/dev/null 2>&1 || true
    sleep 1
    GOMEMLIMIT=128MiB GOGC=50 nohup "$SB_DIR/sing-box" run -c "$SB_DIR/sb.json" \
      >/var/log/sing-box-coexist.log 2>&1 9>&- &
    sleep 2
    if pgrep -f "$SB_DIR/sing-box run -c $SB_DIR/sb.json" >/dev/null 2>&1; then
      echo "[信息] 已重启（后台模式）"
      return 0
    fi
    echo "[错误] 重启后服务未运行（后台模式），日志最后几行："
    tail -n 10 /var/log/sing-box-coexist.log 2>/dev/null || true
    return 1
  fi
}

setup_shortcut() {
  # 主脚本副本留在 SB_DIR（离线管理、sbc 快捷方式、更新脚本都指它）：
  # 本地文件运行时直接拷；管道运行时本地没有文件，从 GitHub 拉一份
  # 校验后存。副本存不下来 sbc 就装不上，只警告不中断安装
  if [[ -f "${BASH_SOURCE[0]:-}" && "${BASH_SOURCE[0]}" != "$SB_DIR/sing-box-coexist.sh" ]]; then
    cp -f "${BASH_SOURCE[0]}" "$SB_DIR/sing-box-coexist.sh" 2>/dev/null || true
    chmod 755 "$SB_DIR/sing-box-coexist.sh" 2>/dev/null || true
  fi
  if [[ ! -f "$SB_DIR/sing-box-coexist.sh" ]]; then
    # 副本只取与当前运行版本相同的 coexist-v tag：拉 main 会让 sbc 之后
    # 跑未发布/不一致的副本，与自更新「不回落 main」同口径；tag 取不
    # 到就不存副本（下面统一警告），绝不拿未发布代码顶上
    # 管道运行时本地没有文件：拉同版本 tag 副本，完整性与自更新同
    # 口径 fail-closed（GitHub Contents API 的 git blob sha 校验，
    # 2026-12-15 深测修复：旧写法只查 shebang+字符串，该副本随后被
    # sbc 以 sudo 执行）。本地文件运行走上面的直接拷贝、不联网，
    # 离线安装不受影响；校验值取不到就不存副本、统一警告
    local tmp
    tmp=$(mktemp); reg_tmp "$tmp"
    if fetch_latest_script "$tmp" "$SCRIPT_VERSION"; then
      install -m 755 "$tmp" "$SB_DIR/sing-box-coexist.sh" || true
    fi
    rm -f "$tmp"
  fi
  if [[ ! -f "$SB_DIR/sing-box-coexist.sh" ]]; then
    echo "[警告] 主脚本副本没存下来，sbc 快捷命令这次装不上（可稍后重跑安装）"
    return 0
  fi
  write_sbc_wrapper
  echo "[信息] 快捷命令已安装：sbc（直接敲 sbc 打开管理菜单，自动提权）"
}

# sbc 快捷方式只是一个小包装：本体在 SB_DIR，非 root 运行时它自己
# sudo 提权，用户只敲 sbc 就行，不用敲 sudo
write_sbc_wrapper() {
  cat > /usr/local/bin/sbc <<EOF
#!/bin/bash
# sing-box-coexist 管理快捷方式（本体：$SB_DIR/sing-box-coexist.sh；非 root 自动 sudo 提权）
TARGET="$SB_DIR/sing-box-coexist.sh"
[[ -f "\$TARGET" ]] || { echo "[错误] 找不到 \$TARGET（可能已被卸载）"; exit 1; }
SUDO=""
if [[ \$EUID -ne 0 ]]; then
  command -v sudo >/dev/null 2>&1 || { echo "[错误] 需要 root：请先装 sudo 或改用 root 运行"; exit 1; }
  SUDO="sudo"
fi
if [[ \$# -eq 0 ]]; then
  exec \$SUDO "\$TARGET" menu
fi
exec \$SUDO "\$TARGET" "\$@"
EOF
  chmod 755 /usr/local/bin/sbc
  # 旧版七合一的快捷命令是 sbox（本体脚本的副本）：它还是本家族的文件
  # （旧脚本本体或本包装）时，一并换成指向同一本体的包装，老习惯可用；
  # 来历不明的同名文件不碰。首次安装没有 sbox 时也顺手装一份
  if [[ ! -e /usr/local/bin/sbox ]] \
     || grep -qE "sing-box 全自动一键安装脚本|sing-box-coexist" /usr/local/bin/sbox 2>/dev/null; then
    cp -f /usr/local/bin/sbc /usr/local/bin/sbox 2>/dev/null && chmod 755 /usr/local/bin/sbox 2>/dev/null || true
  fi
}

# 远端最高的 coexist-v 正式版 tag（不带前缀的版本号）：取全部 Release、
# 排除 draft 与 prerelease 后按版本序取最高——按创建时间取「最近一个」
# 会在给旧支补发补丁版时把脚本「更新」成降级。取不到输出空。
latest_coexist_version() {
  curl -fsSL --proto '=https' --proto-redir '=https' --max-time 15 "https://api.github.com/repos/${REPO}/releases?per_page=100" 2>/dev/null \
    | jq -r '.[] | select(.draft | not) | select(.prerelease | not) | .tag_name // empty' 2>/dev/null \
    | sed -n 's/^coexist-v//p' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n 1 || true
}

# git blob 对象的 sha1（"blob <字节数>\0" + 内容）：与 GitHub Contents
# API 给出的文件 sha 是同一算法。sha1sum 在 coreutils 里、依赖已保证
git_blob_sha1() {
  local _f="$1" _size
  _size=$(wc -c < "$_f" | tr -d ' ')
  { printf 'blob %s\0' "$_size"; cat "$_f"; } | sha1sum 2>/dev/null | awk '{print $1}'
}

# 拉最新版脚本到 $1：只跟随最高的 coexist-v 正式 Release（按前缀取版、
# 不串到别的版本线）；取不到 tag 直接失败——不再回落 main 分支的未发布
# 代码（那会把「更新」变成装上未经发布的版本）。完整性与核心下载同
# 口径 fail-closed：期望值取自 GitHub API（该 tag 下脚本文件的 git
# blob sha），下载内容算出的 blob sha 对不上即弃——CDN 镜像被污染时，
# 一份「带标识、语法合法」的脚本也过不了这一关；校验值取不到单独报错
fetch_latest_script() {
  local dest="$1"
  local ts url tag=""
  ts=$(date +%s)
  local _ver="${2:-}"
  # $2 指定版本（setup_shortcut 取与当前运行版本相同的 tag 副本）；
  # 版本号拼进 URL 前过白名单，防 API 返回 ../ 类逃逸
  [[ -n "$_ver" ]] || _ver=$(latest_coexist_version)
  if [[ -n "$_ver" && ! "$_ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "[错误] 远端版本号格式异常（「$_ver」），脚本未更新" >&2
    return 1
  fi
  [[ -n "$_ver" ]] && tag="coexist-v${_ver}"
  if [[ -z "$tag" ]]; then
    echo "[错误] 没取到任何 coexist-v 正式版 Release，脚本未更新" >&2
    return 1
  fi
  local _want_sha
  _want_sha=$(curl -fsSL --proto '=https' --proto-redir '=https' --retry 2 --max-time 15 \
    "https://api.github.com/repos/${REPO}/contents/sing-box-coexist.sh?ref=${tag}" 2>/dev/null \
    | jq -r '.sha // empty' 2>/dev/null || true)
  if [[ -z "$_want_sha" ]]; then
    echo "[错误] 无法取得 ${tag} 的官方校验值（api.github.com 不可达），脚本未更新" >&2
    return 1
  fi
  local urls=(
    "https://raw.githubusercontent.com/${REPO}/${tag}/sing-box-coexist.sh?t=${ts}"
    "https://cdn.jsdelivr.net/gh/${REPO}@${tag}/sing-box-coexist.sh"
  )
  for url in "${urls[@]}"; do
    if curl -fsSL --proto '=https' --proto-redir '=https' --max-time 60 --retry 2 "$url" -o "$dest" \
       && grep -q "sing-box-coexist 一键安装脚本" "$dest" \
       && bash -n "$dest" 2>/dev/null \
       && [[ "$(git_blob_sha1 "$dest")" == "$_want_sha" ]]; then
      return 0
    fi
    echo "[警告] 从 ${url%%\?*} 获取失败或完整性校验不通过，尝试备用源…"
  done
  return 1
}

# 更新脚本到最新版：替换 SB_DIR 里的主脚本副本并刷新 sbc 包装；
# 成功返回 0，菜单里接着 exec 新版进菜单
do_update_script() {
  echo "[信息] 正在从 GitHub 拉取最新脚本…"
  local tmpfile
  tmpfile=$(mktemp); reg_tmp "$tmpfile"
  if fetch_latest_script "$tmpfile"; then
    local newver=""
    newver=$(grep -m1 '^SCRIPT_VERSION=' "$tmpfile" | cut -d'"' -f2 || true)
    # 版本号解析不出来 = 视为失败、禁止覆盖：此前空值会让下面的版本
    # 守卫整体跳过，一份解析不出版本的脚本也能把本体换掉
    if [[ -z "$newver" || ! "$newver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      rm -f "$tmpfile"
      echo "[错误] 下载到的脚本解析不出版本号，已放弃更新（未覆盖现有脚本）"
      return 1
    fi
    # 版本比较：不高于当前版本就不覆盖（同版重装/取到旧版都只提示）
    if ! ver_newer "$newver" "$SCRIPT_VERSION"; then
      rm -f "$tmpfile"
      echo "[信息] 脚本已是最新（当前 v${SCRIPT_VERSION}，远端 v${newver}），未做更新"
      return 0
    fi
    install -m 755 "$tmpfile" "$SB_DIR/sing-box-coexist.sh"
    rm -f "$tmpfile"
    write_sbc_wrapper
    echo "[完成] 脚本已更新到 v$newver"
    return 0
  fi
  rm -f "$tmpfile"
  echo "[错误] 下载失败，请检查网络后重试"
  return 1
}

#----------------------------- 9.5 域名链本地握手自检 ------------------------------
# 装完在本机经 127.0.0.1 对域名链做一次 WS 握手（-k 不验链，自签与
# ACME 真证书都适用；真证书的信任校验在 acme_verify_or_fallback 里
# 单独做），确认服务真的在目标端口按预期应答。过不了只警告、不回
# 滚——配置和链接照常落地，修好后 sbc 里重看链接即可。
vtls_local_check() {
  [[ -n "${TLS_DOMAIN:-}" && -n "${PORT_VTLS:-}" && -n "${UUID:-}" ]] || return 0
  local _i _code
  for _i in $(seq 1 10); do
    # WS 握手成功（101）后连接保持开启，curl 会以超时退出（28）——先捕获状态码再比较
    _code=$(curl -sk --max-time 5 --resolve "${TLS_DOMAIN}:${PORT_VTLS}:127.0.0.1" \
      "https://${TLS_DOMAIN}:${PORT_VTLS}/${UUID}-vt" \
      -H "Connection: Upgrade" -H "Upgrade: websocket" \
      -H "Sec-WebSocket-Version: 13" -H "Sec-WebSocket-Key: x3JJHMbDL1EzLkh9GBhXDw==" \
      -o /dev/null -w '%{http_code}' 2>/dev/null || true)
    if [[ "$_code" == "101" ]]; then
      echo "[信息] 域名链本地握手自检通过（${TLS_DOMAIN}:${PORT_VTLS}）"
      return 0
    fi
    sleep 2
  done
  echo "[警告] 域名链本地握手自检未通过（服务日志：journalctl -u $UNIT），链接先照常保存，修好后运行 sbc 看链接"
}

#----------------------------- 9.6 WARP 出站 ----------------------------------
# sing-box 内置 WireGuard 出口：不开 TUN、不加常驻进程，关闭时配置里不生成
# 任何 WARP 内容（零成本）。注册参数由 wgcf 一次性生成（下载→注册→删除，
# 绝不常驻），全部落在 warp.env（600 权限，只用 grep 解析、从不 source），
# 之后可经菜单「WARP 出站」开关、切换模式。
# 模式：off=关闭；ipv4=IPv4 目的地经 WARP（给纯 IPv6 机器补 IPv4 出口：
# route 为 final: warp，无 v6 出口时域名先按 ipv4_only 只解析出 v4 再经
# WARP 出去）；all=全部流量经 WARP。两种开启模式在机器有 IPv6 出口时
# 都让 IPv6 目标直连（见 warp_route_extra），WARP 只承载 IPv4 目标。

# 读取 warp.env 到全局变量；文件不存在或字段被污染时按关闭处理
load_warp_env() {
WARP_MODE="off"; WARP_PRIVATE_KEY=""; WARP_V4=""; WARP_V6=""
WARP_RESERVED=""; WARP_PEER_KEY=""; WARP_ENDPOINT_HOST=""; WARP_ENDPOINT_PORT=""
WARP_MTU=""; WARP_ACCOUNT="free"; WARP_LICENSE=""
[[ -f "$WARP_ENV_FILE" ]] || return 0
local _v
_v=$(grep '^WARP_MODE=' "$WARP_ENV_FILE" 2>/dev/null | cut -d'"' -f2 || true)
case "$_v" in off|ipv4|all) WARP_MODE="$_v";; esac
WARP_PRIVATE_KEY=$(grep '^WARP_PRIVATE_KEY=' "$WARP_ENV_FILE" 2>/dev/null | cut -d'"' -f2 || true)
WARP_V4=$(grep '^WARP_V4=' "$WARP_ENV_FILE" 2>/dev/null | cut -d'"' -f2 || true)
WARP_V6=$(grep '^WARP_V6=' "$WARP_ENV_FILE" 2>/dev/null | cut -d'"' -f2 || true)
local _stored_reserved
_stored_reserved=$(grep '^WARP_RESERVED=' "$WARP_ENV_FILE" 2>/dev/null | cut -d'"' -f2 || true)
# 存量迁移（H3）：旧版按 client_id 推导的 reserved 会让 Cloudflare 不回
# 握手，现行口径是永不使用 reserved——读到非空就无条件清掉并回写文件，
# 让旧装机升级后自愈，不必等用户手动强制重注册
WARP_RESERVED=""
if [[ -n "$_stored_reserved" ]]; then
  # 先把其余字段读完再回写（save_warp_env 写的是全局变量的当前值）
  WARP_PEER_KEY=$(grep '^WARP_PEER_KEY=' "$WARP_ENV_FILE" 2>/dev/null | cut -d'"' -f2 || true)
  WARP_ENDPOINT_HOST=$(grep '^WARP_ENDPOINT_HOST=' "$WARP_ENV_FILE" 2>/dev/null | cut -d'"' -f2 || true)
  WARP_ENDPOINT_PORT=$(grep '^WARP_ENDPOINT_PORT=' "$WARP_ENV_FILE" 2>/dev/null | cut -d'"' -f2 || true)
  WARP_MTU=$(grep '^WARP_MTU=' "$WARP_ENV_FILE" 2>/dev/null | cut -d'"' -f2 || true)
  _v=$(grep '^WARP_ACCOUNT=' "$WARP_ENV_FILE" 2>/dev/null | cut -d'"' -f2 || true)
  case "$_v" in free|plus|custom) WARP_ACCOUNT="$_v";; esac
  WARP_LICENSE=$(grep '^WARP_LICENSE=' "$WARP_ENV_FILE" 2>/dev/null | cut -d'"' -f2 || true)
  save_warp_env
  echo "[信息] 已清除 warp.env 里旧版遗留的 reserved 参数（现行版本不再使用它）" >&2
fi
WARP_PEER_KEY=$(grep '^WARP_PEER_KEY=' "$WARP_ENV_FILE" 2>/dev/null | cut -d'"' -f2 || true)
WARP_ENDPOINT_HOST=$(grep '^WARP_ENDPOINT_HOST=' "$WARP_ENV_FILE" 2>/dev/null | cut -d'"' -f2 || true)
WARP_ENDPOINT_PORT=$(grep '^WARP_ENDPOINT_PORT=' "$WARP_ENV_FILE" 2>/dev/null | cut -d'"' -f2 || true)
WARP_MTU=$(grep '^WARP_MTU=' "$WARP_ENV_FILE" 2>/dev/null | cut -d'"' -f2 || true)
_v=$(grep '^WARP_ACCOUNT=' "$WARP_ENV_FILE" 2>/dev/null | cut -d'"' -f2 || true)
case "$_v" in free|plus|custom) WARP_ACCOUNT="$_v";; esac
WARP_LICENSE=$(grep '^WARP_LICENSE=' "$WARP_ENV_FILE" 2>/dev/null | cut -d'"' -f2 || true)
# 字符集校验：私钥字段异常说明状态文件被污染，整份状态视为不可用，
# 宁可日后重新注册，也不拿坏参数生成配置
if [[ -n "$WARP_PRIVATE_KEY" && ! "$WARP_PRIVATE_KEY" =~ ^[A-Za-z0-9+/]{42,44}={0,2}$ ]]; then
echo "[警告] warp.env 中的 WARP 私钥格式异常，已忽略现有 WARP 状态" >&2
WARP_MODE="off"; WARP_PRIVATE_KEY=""; WARP_V4=""; WARP_V6=""; WARP_RESERVED=""
WARP_PEER_KEY=""; WARP_ENDPOINT_HOST=""; WARP_ENDPOINT_PORT=""; WARP_MTU=""
WARP_ACCOUNT="free"; WARP_LICENSE=""
fi
# MTU 只接受数字：坏值拼进配置会生成非法 JSON，宁可按未存处理
# （生成 endpoint 时 warp_effective_mtu 以默认 1280 为原值再夹取）
if [[ -n "$WARP_MTU" && ! "$WARP_MTU" =~ ^[0-9]+$ ]]; then
WARP_MTU=""
fi
# 前导零归一（01280 拼进 JSON 是非法数字、整装中止）；超长先剥零查长防回绕
while [[ "$WARP_MTU" == 0?* ]]; do WARP_MTU="${WARP_MTU#0}"; done
[[ "$WARP_MTU" =~ ^[0-9]{1,5}$ ]] || WARP_MTU=""
# 其余字段一并校验（与私钥同等处理：任一非空字段被污染就整份状态
# 作废，不拿坏值拼 JSON——PORT 此前裸拼进 endpoint 的数字字段，HOST/
# V4/V6/PEER_KEY/LICENSE 污染同样能生成坏配置或假 WARP）
local _bad=0
if [[ -n "$WARP_PEER_KEY" && ! "$WARP_PEER_KEY" =~ ^[A-Za-z0-9+/]{42,44}={0,2}$ ]]; then _bad=1; fi
while [[ "$WARP_ENDPOINT_PORT" == 0?* ]]; do WARP_ENDPOINT_PORT="${WARP_ENDPOINT_PORT#0}"; done
if [[ -n "$WARP_ENDPOINT_PORT" && ! "$WARP_ENDPOINT_PORT" =~ ^[0-9]{1,5}$ ]]; then _bad=1; fi
if [[ "$WARP_ENDPOINT_PORT" =~ ^[0-9]{1,5}$ ]] && (( 10#$WARP_ENDPOINT_PORT < 1 || 10#$WARP_ENDPOINT_PORT > 65535 )); then _bad=1; fi
if [[ -n "$WARP_ENDPOINT_HOST" && ! "$WARP_ENDPOINT_HOST" =~ ^[A-Za-z0-9.-]+$ && ! "$WARP_ENDPOINT_HOST" =~ ^[0-9a-fA-F:]+$ ]]; then _bad=1; fi
if [[ -n "$WARP_V4" ]] && ! ip_format_ok "$WARP_V4"; then _bad=1; fi
if [[ -n "$WARP_V6" ]] && ! ip_format_ok "$WARP_V6"; then _bad=1; fi
if [[ -n "$WARP_LICENSE" && ! "$WARP_LICENSE" =~ ^[A-Za-z0-9+/=_-]+$ ]]; then _bad=1; fi
if (( _bad == 1 )); then
echo "[警告] warp.env 中的 WARP 参数格式异常，已忽略现有 WARP 状态" >&2
WARP_MODE="off"; WARP_PRIVATE_KEY=""; WARP_V4=""; WARP_V6=""; WARP_RESERVED=""
WARP_PEER_KEY=""; WARP_ENDPOINT_HOST=""; WARP_ENDPOINT_PORT=""; WARP_MTU=""
WARP_ACCOUNT="free"; WARP_LICENSE=""
fi
return 0
}

# 注册参数是否齐全（生成 endpoint 配置的最低要求）
warp_profile_complete() {
[[ -n "$WARP_PRIVATE_KEY" && -n "$WARP_V4" && -n "$WARP_PEER_KEY" \
&& -n "$WARP_ENDPOINT_HOST" && -n "$WARP_ENDPOINT_PORT" ]]
}

# 原子落盘：先写临时文件再改名，避免中途断电/中断留下半份 warp.env。
# 临时名带 PID 防并发覆盖；权限先在临时文件上定好再改名（与 sb.json/
# auto.env 同口径，不靠 umask 兜底）
save_warp_env() {
while [[ "${WARP_MTU:-}" == 0?* ]]; do WARP_MTU="${WARP_MTU#0}"; done
while [[ "${WARP_ENDPOINT_PORT:-}" == 0?* ]]; do WARP_ENDPOINT_PORT="${WARP_ENDPOINT_PORT#0}"; done
local _tmp="$WARP_ENV_FILE.tmp.$$"; reg_tmp "$_tmp"
{
printf 'WARP_MODE="%s"\n' "${WARP_MODE:-off}"
printf 'WARP_PRIVATE_KEY="%s"\n' "$WARP_PRIVATE_KEY"
printf 'WARP_V4="%s"\n' "$WARP_V4"
printf 'WARP_V6="%s"\n' "$WARP_V6"
printf 'WARP_RESERVED="%s"\n' "$WARP_RESERVED"
printf 'WARP_PEER_KEY="%s"\n' "$WARP_PEER_KEY"
printf 'WARP_ENDPOINT_HOST="%s"\n' "$WARP_ENDPOINT_HOST"
printf 'WARP_ENDPOINT_PORT="%s"\n' "$WARP_ENDPOINT_PORT"
printf 'WARP_MTU="%s"\n' "$WARP_MTU"
printf 'WARP_ACCOUNT="%s"\n' "${WARP_ACCOUNT:-free}"
printf 'WARP_LICENSE="%s"\n' "$WARP_LICENSE"
} > "$_tmp" || { rm -f "$_tmp"; return 1; }
chmod 600 "$_tmp" || { rm -f "$_tmp"; return 1; }
mv -f "$_tmp" "$WARP_ENV_FILE" || { rm -f "$_tmp"; return 1; }
chmod 600 "$WARP_ENV_FILE"
}

warp_mode_desc() {
case "${WARP_MODE:-off}" in
ipv4) echo "IPv4 经 WARP（域名按 IPv4 解析后经 WARP）";;
all) echo "全部流量经 WARP（有 IPv6 出口时 IPv6 目标直连）";;
*) echo "关闭";;
esac
}

# 上联 MTU：v4 与 v6 两条默认路由的网卡都看、取较小值——WireGuard
# 端点是双栈解析、握手可能走任一族，只按一块网卡（旧版先 v4）算在
# 双默认路由异网卡异 MTU 时会偏大，偏大正是「连上没流量」；取不到时
# 输出空，调用方按原值处理、不报错。
uplink_mtu() {
command -v ip >/dev/null 2>&1 || return 0
local _dev _mtu _best=""
for _dev in $( { restricted_net_dev; ip -6 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}'; } | awk 'NF && !seen[$0]++'); do
_mtu=$(ip -o link show dev "$_dev" 2>/dev/null | grep -o 'mtu [0-9]*' | head -n 1 | awk '{print $2}')
[[ "$_mtu" =~ ^[0-9]+$ ]] || continue
if [[ -z "$_best" ]] || (( _mtu < _best )); then _best="$_mtu"; fi
done
printf '%s' "$_best"
}

# WARP 端点实际 MTU：wgcf 默认写 1280；上联 MTU 小时须留封装余量，否则
# TLS 大包丢包、体感「连上没流量」（2026-11-27 ASCS 实证：上联 1280 时
# 1280 与 1200 均不通、1152 通）。规则：min(原值, 上联-128)；上联本身
# 小于 704 时不再强抬 576 下限——抬回去反而超过链路预算、照样丢大包
# （等价于下限取 min(576, 上联-128)）；上联取不到时原值不动——上联
# 1500 的机器生成的配置与此前逐字节一致。
warp_effective_mtu() {
local _mtu="${WARP_MTU:-1280}" _up
[[ "$_mtu" =~ ^[0-9]+$ ]] || _mtu=1280
_up=$(uplink_mtu)
if [[ "$_up" =~ ^[0-9]+$ ]]; then
local _cap=$((_up - 128))
if (( _cap > 0 && _cap < _mtu )); then
_mtu=$_cap
fi
fi
printf '%s' "$_mtu"
}

# 生成 sing-box 的 WireGuard endpoint JSON（调用前须 load_warp_env 且参数齐全）
warp_endpoint_json() {
local _addr="\"$WARP_V4/32\""
[[ -n "$WARP_V6" ]] && _addr="$_addr, \"$WARP_V6/128\""
# endpoint 永不输出 reserved 字段（与 load_warp_env 的存量清洗双保险）。
# peer 带 persistent_keepalive_interval 25（秒）：会话一直有保活包往来，
# 不让对端把长时间静默的会话当死会话扔掉（2026-12-01/02 srv29844 两次
# WARP 会话死亡、出站全超时，重启服务重握手才恢复——保活是对症预防，
# 配合 warp_route_extra 的地址族分流把会话死亡的影响面压到最小）
printf '%s' "{\"type\": \"wireguard\", \"tag\": \"warp\", \"address\": [$_addr], \"private_key\": \"$WARP_PRIVATE_KEY\", \"mtu\": $(warp_effective_mtu), \"peers\": [{\"address\": \"$WARP_ENDPOINT_HOST\", \"port\": $WARP_ENDPOINT_PORT, \"public_key\": \"$WARP_PEER_KEY\", \"allowed_ips\": [\"0.0.0.0/0\", \"::/0\"], \"persistent_keepalive_interval\": 25}]}"
}

# 下载 wgcf 到 $1：锁定版本（不跟 latest），按 GitHub API 公布的资产
# sha256 摘要校验后才许执行——它随即以 root 运行并生成 WARP 私钥材
# 料，供应链口径与核心下载一致（摘要取不到与校验不通过分开报、都
# 放弃）。先走 ensure_github 的可达性引导（纯 IPv6 机经 DNS64 绕行）
warp_fetch_wgcf() {
local _dst="$1" _arch _asset _url _want _got
case "$(uname -m)" in
x86_64) _arch="amd64";;
aarch64) _arch="arm64";;
armv7l) _arch="armv7";;
armv6l) _arch="armv6";;
i386|i686) _arch="386";;
*) echo "[错误] 当前架构 $(uname -m) 没有 wgcf 官方构建" >&2; return 1;;
esac
ensure_github || true
_asset="wgcf_${WGCF_VERSION}_linux_${_arch}"
_url="https://github.com/ViRb3/wgcf/releases/download/v${WGCF_VERSION}/${_asset}"
curl -fSL --proto '=https' --proto-redir '=https' --retry 2 --max-time 120 -o "$_dst" "$_url" 2>/dev/null || { echo "[错误] wgcf 下载失败" >&2; return 1;}
_want=$(gh_asset_digest "ViRb3/wgcf" "v${WGCF_VERSION}" "$_asset")
[[ -n "$_want" ]] || { echo "[错误] 无法取得 wgcf 的官方 sha256 摘要（api.github.com 不可达），已放弃" >&2; rm -f "$_dst"; return 1;}
_got=$(sha256sum "$_dst" 2>/dev/null | awk '{print $1}')
[[ "$_want" == "$_got" ]] || { echo "[错误] wgcf sha256 校验不通过，已放弃" >&2; rm -f "$_dst"; return 1;}
chmod +x "$_dst"
}

# 用 wgcf 一次性注册并把参数解析进全局变量（不落盘，由调用方决定何时保存）。
# wgcf 只在临时目录里存在，结束即删；注册有界重试 3 次、单次 60 秒超时。
warp_register() {
echo "[信息] 正在用 wgcf 一次性注册 WARP 设备（用完即删，不常驻；下载加注册约 1 分钟，期间没有输出是正常的，请别关终端）…"
local _dir _try _ok=0
_dir=$(mktemp -d); reg_tmp "$_dir"
if ! warp_fetch_wgcf "$_dir/wgcf"; then
rm -rf "$_dir"
return 1
fi
for _try in 1 2 3; do
if ( cd "$_dir" && timeout 60 ./wgcf register --accept-tos >/dev/null 2>&1 \
&& timeout 60 ./wgcf generate >/dev/null 2>&1) \
&& [[ -f "$_dir/wgcf-profile.conf" ]]; then
_ok=1; break
fi
echo "[警告] WARP 注册第 ${_try} 次尝试失败（共 3 次）"
[[ "$_try" -lt 3 ]] && sleep $((_try * 3))
done
if [[ "$_ok" != "1" ]]; then
echo "[错误] WARP 注册失败：wgcf 三次尝试均未完成（多为 Cloudflare 注册接口不可达）"
rm -rf "$_dir"
return 1
fi
# 解析 wgcf-profile.conf：[Interface] PrivateKey/Address/MTU、[Peer] PublicKey/Endpoint
local _conf="$_dir/wgcf-profile.conf" _addr _ep
WARP_PRIVATE_KEY=$(grep -E '^PrivateKey[[:space:]]*=' "$_conf" | head -n 1 | cut -d= -f2- | tr -d ' \r' || true)
_addr=$(grep -E '^Address[[:space:]]*=' "$_conf" | head -n 1 | cut -d= -f2- | tr -d ' \r' || true)
WARP_V4=$(printf '%s' "$_addr" | tr ',' '\n' | grep -E '^[0-9.]+/' | head -n 1 | cut -d/ -f1 || true)
WARP_V6=$(printf '%s' "$_addr" | tr ',' '\n' | grep ':' | head -n 1 | cut -d/ -f1 || true)
WARP_PEER_KEY=$(grep -E '^PublicKey[[:space:]]*=' "$_conf" | head -n 1 | cut -d= -f2- | tr -d ' \r' || true)
WARP_MTU=$(grep -E '^MTU[[:space:]]*=' "$_conf" | head -n 1 | cut -d= -f2- | tr -d ' \r' || true)
_ep=$(grep -E '^Endpoint[[:space:]]*=' "$_conf" | head -n 1 | cut -d= -f2- | tr -d ' \r' || true)
# Endpoint 三种形态分开解析：[v6]:port / host:port / 裸 v6（无端口，
# 按 WARP 默认端点端口 2408）——一律按 %:* / ##*: 切会在 v6 形态下
# 把地址切碎、端口切错（当前默认主机名不触发，手改/导入 profile 是坑）
if [[ "$_ep" == \[*\]:* ]]; then
WARP_ENDPOINT_HOST="${_ep#\[}"; WARP_ENDPOINT_HOST="${WARP_ENDPOINT_HOST%%\]*}"
WARP_ENDPOINT_PORT="${_ep##*:}"
elif [[ "$_ep" == *:* && "${_ep#*:}" == *:* ]]; then
WARP_ENDPOINT_HOST="$_ep"
WARP_ENDPOINT_PORT="2408"
else
WARP_ENDPOINT_HOST="${_ep%:*}"
WARP_ENDPOINT_PORT="${_ep##*:}"
fi
# reserved：永远留空、endpoint 不写 reserved 字段。曾按 wgcf 的 client_id
# 推导三字节写入，2026-11-27 在纯 IPv6 机（HE 地址段）上 A/B 实证：带推导
# reserved 时 Cloudflare 不回握手，去掉后同账号同端点、内核 wg 与 sing-box
# 两种实现都一次握手成功，故不再推导。
WARP_RESERVED=""
rm -rf "$_dir"
WARP_ACCOUNT="free"; WARP_LICENSE=""
[[ -n "$WARP_MTU" ]] || WARP_MTU="1280"
# 注册时即按上联留余量存下（生成配置时 warp_endpoint_json 还会再算一遍，
# 老 warp.env 与导入的配置也能受益，不必重注册）
WARP_MTU=$(warp_effective_mtu)
if ! warp_profile_complete; then
echo "[错误] WARP 注册结果不完整（wgcf 输出缺少必要参数）"
return 1
fi
echo "[信息] WARP 注册完成"
return 0
}

# WARP 的 route 内字段（正式配置与探针共用同一份，保证形状一致）：
# 有 IPv6 出口时（ipv4、all 两种模式都一样）显式生成一条「IPv6 目标
# 直连」规则、其余落 final: warp——分流写在 route 本身。ipv4 模式自
# v1.2.2 起即如此；all 模式自 v1.2.3 起跟上：2026-12-01/02 srv29844
# 两次 WARP 的 WireGuard 会话死亡、出站全超时，机器自己的 IPv6 出口
# 其实完好——v6 目标不陪 WARP 一起死，会话再坏也只影响 IPv4 目标。
# 无 IPv6 出口时不生成该规则：v6 目标没有直连路可走，照旧落 final:
# warp 经 WARP 出去（WARP 本可载 v6），restricted_net_tail 的 reject
# 叠加判定也维持原样（其按 $_extra 是否含 rules 决定是否叠加，本函数
# 在无 v6 出口时仍不输出 rules，两边严丝合缝）。分流不再借道
# restricted_net_tail 的 ipv4_only 解析策略（无 v6 出口时域名只解析
# 出 v4、没有 v6 目标可分，尾段的 ipv4_only 照常启用即可）。不用
# ip_cidr 圈 0.0.0.0/0 的旧写法：那会把 endpoint 自己的握手包圈进未建好
# 的隧道、握手永远发不出去（真机实测定位）。
warp_route_extra() {
if ! no_v6_egress; then
printf '%s' '"rules": [{"ip_version": 6, "action": "route", "outbound": "direct"}], "final": "warp"'
else
printf '%s' '"final": "warp"'
fi
}

# 生成探针配置到 $1/probe.json（本地入口端口 $2）：仅本地 mixed 入口 + WARP
# 出口、route 与正式配置同形。探针必须验「服务真正跑的那份」route/dns
# 形状，不许用极简配置自欺：无条件走与 write_config 相同的
# restricted_net_tail 合并（extra 同为 warp_route_extra 的输出），尾段为
# 空（普通机器，服务配置也只有这份 route）时才回落简单字面量——两种
# 情形下形状都与服务配置一致。
warp_write_probe_config() {
local _dir="$1" _port="$2" _probe_tail _extra
_extra=$(warp_route_extra)
# DNS 探活预热（主 shell 缓存、tail 子 shell 继承）；探针恒带 WARP
# final，纯 v6 也不走 DNS64 分支，故无条件预热与正式配置同口径
dns_external_pick
_probe_tail=$(restricted_net_tail "$_extra")
if [[ -z "$_probe_tail" ]]; then
_probe_tail=',
"route": {'"$_extra"'}'
fi
cat > "$_dir/probe.json" <<EOF
{
"log": {"level": "warn"},
"inbounds": [{"type": "mixed", "tag": "probe-in", "listen": "127.0.0.1", "listen_port": $_port}],
"endpoints": [$(warp_endpoint_json)],
"outbounds": [{"type": "direct", "tag": "direct"}]${_probe_tail}
}
EOF
}

# 出口自检：用与正式配置相同的 WARP 参数起一个临时 sing-box（仅本地 mixed
# 入口 + WARP 出口），经它取 Cloudflare trace，确认 warp=on/plus 才算通。
# 临时进程与文件用完即删，不碰正在运行的服务。成功返回 0
warp_probe() {
local _dir _port _pid _out _try
_dir=$(mktemp -d); reg_tmp "$_dir"
_port=$(rand_port)
warp_write_probe_config "$_dir" "$_port"
if ! "$SB_DIR/sing-box" check -c "$_dir/probe.json" >/dev/null 2>&1; then
echo "[错误] WARP 自检配置未通过 sing-box 校验"
rm -rf "$_dir"
return 1
fi
"$SB_DIR/sing-box" run -c "$_dir/probe.json" > "$_dir/probe.log" 2>&1 9>&- &
_pid=$!
_out=""
for _try in 1 2 3 4 5; do
sleep 3
_out=$(curl -s --max-time 10 -x "socks5h://127.0.0.1:$_port" \
"https://www.cloudflare.com/cdn-cgi/trace" 2>/dev/null \
| grep -E '^warp=' | cut -d= -f2 || true)
[[ "$_out" == "on" || "$_out" == "plus" ]] && break
_out=""
done
kill "$_pid" >/dev/null 2>&1 || true
wait "$_pid" 2>/dev/null || true
if [[ -n "$_out" ]]; then
echo "[信息] WARP 出口自检通过（Cloudflare trace 显示 warp=$_out）"
rm -rf "$_dir"
return 0
fi
echo "[错误] WARP 出口自检未通过：经 WARP 访问 Cloudflare trace 未得到 warp=on，自检日志最后几行："
tail -n 5 "$_dir/probe.log" 2>/dev/null || true
rm -rf "$_dir"
return 1
}

# 经真实服务验证 WARP 出口：临时起一个客户端 sing-box，出站指向正在运行
# 的服务本机的 VMess 入站（回环），经它取 Cloudflare trace，确认 warp=on/
# plus 且数据真能流动。为什么不能只信 warp_probe：探针是独立进程、用自己
# 的端点，服务进程的端点在模式切换后可能楔住（握手成、无数据）——
# 2026-11-24 USARM 实测切「全走」后服务黑洞 30+ 分钟、探针却报正常，手动
# 重启服务才恢复；只有经服务本体的流量验得出来。两种取 trace 的方式任一
# 成功即算过：①域名经 socks5h（远端解析）；②IPv4 字面地址（运行时经 DoH
# 查 www.cloudflare.com 的 A 记录再直连取 trace）——ipv4 模式下域名可能
# 被服务解析成 v6 走直连，必须有一条钉死走 IPv4 的路径才验得到 WARP。
# 返回 0=通过；1=不通过；2=无法验（VMess 参数缺失等），调用方按跳过处理
warp_service_check() {
[[ -n "${PORT_VMESS:-}" && -n "${UUID:-}" ]] || return 2
local _dir _port _pid _out _try _v4
_dir=$(mktemp -d); reg_tmp "$_dir"
_port=$(rand_port)
cat > "$_dir/client.json" <<EOF
{
  "log": {"level": "warn"},
  "inbounds": [{"type": "mixed", "tag": "in", "listen": "127.0.0.1", "listen_port": $_port}],
  "outbounds": [{"type": "vmess", "tag": "via-service", "server": "127.0.0.1", "server_port": $PORT_VMESS, "uuid": "$UUID", "security": "auto", "alter_id": 0, "transport": {"type": "ws", "path": "${UUID}-vm"}}]
}
EOF
if ! "$SB_DIR/sing-box" check -c "$_dir/client.json" >/dev/null 2>&1; then
rm -rf "$_dir"
return 2
fi
"$SB_DIR/sing-box" run -c "$_dir/client.json" > "$_dir/client.log" 2>&1 9>&- &
_pid=$!
_out=""
for _try in 1 2 3; do
sleep 3
_out=$(curl -s --max-time 10 -x "socks5h://127.0.0.1:$_port" \
"https://www.cloudflare.com/cdn-cgi/trace" 2>/dev/null \
| grep -E '^warp=' | cut -d= -f2 || true)
[[ "$_out" == "on" || "$_out" == "plus" ]] && break
_out=""
# 方式②：IPv4 字面地址钉死走 v4 路径（ipv4 模式下 WARP 就管这一段）
_v4=$(curl -fsSL --proto '=https' --proto-redir '=https' --max-time 8 "https://cloudflare-dns.com/dns-query?name=www.cloudflare.com&type=A" \
-H 'accept: application/dns-json' 2>/dev/null \
| jq -r '.Answer[]? | select(.type==1) | .data' 2>/dev/null | head -n 1 || true)
if [[ -n "$_v4" ]]; then
_out=$(curl -s --max-time 10 -x "socks5://127.0.0.1:$_port" \
-H "Host: www.cloudflare.com" "http://$_v4/cdn-cgi/trace" 2>/dev/null \
| grep -E '^warp=' | cut -d= -f2 || true)
[[ "$_out" == "on" || "$_out" == "plus" ]] && break
_out=""
fi
done
kill "$_pid" >/dev/null 2>&1 || true
wait "$_pid" 2>/dev/null || true
if [[ -n "$_out" ]]; then
echo "[信息] 经真实服务验证通过：流量经服务入站走 WARP 出口（warp=$_out）"
rm -rf "$_dir"
return 0
fi
echo "[错误] 经真实服务验证未通过：经服务入站的流量没能走通 WARP 出口（探针进程正常不算数）"
rm -rf "$_dir"
return 1
}

# 解析 Cloudflare trace 全文（$1）：仅 warp=on/plus 时提取 ip= 与 loc=，
# 成功输出一行「WARP 出口：<ip>（<loc>）」（缺 loc 时只输出 IP），否则返回 1。
# trace 里的出口 IP 是 Cloudflare 的共享出口地址，只许展示给人看，
# 绝不写入任何节点链接、env 或配置当服务器地址用——链接与地址校验只认
# 机器真实地址（get_ip / local_ip_set），与经 WARP 探测到的一切地址无关。
warp_trace_parse() {
local _txt="$1" _w _ip _loc
_w=$(printf '%s\n' "$_txt" | grep -E '^warp=' | head -n 1 | cut -d= -f2 || true)
[[ "$_w" == "on" || "$_w" == "plus" ]] || return 1
_ip=$(printf '%s\n' "$_txt" | grep -E '^ip=' | head -n 1 | cut -d= -f2 || true)
[[ -n "$_ip" ]] || return 1
_loc=$(printf '%s\n' "$_txt" | grep -E '^loc=' | head -n 1 | cut -d= -f2 || true)
if [[ -n "$_loc" ]]; then
printf 'WARP 出口：%s（%s）\n' "$_ip" "$_loc"
else
printf 'WARP 出口：%s\n' "$_ip"
fi
}

# 展示当前 WARP 出口 IP 与落地国家，并顺带一行流媒体/AI 解锁参考：未启用
# 时直接返回 1、不输出、也不起探针；启用时起临时 sing-box 经 WARP 拉
# trace 再解析（探针配置与 warp_probe 共用，临时进程与目录用完即清理）。
# 取不到返回 1 不输出，调用方一律以 || true 承接，绝不阻塞菜单与安装流程
warp_trace_info() {
load_warp_env
[[ "$WARP_MODE" != "off" ]] || return 1
warp_profile_complete || return 1
local _dir _port _pid _txt="" _try
_dir=$(mktemp -d); reg_tmp "$_dir"
_port=$(rand_port)
warp_write_probe_config "$_dir" "$_port"
if ! "$SB_DIR/sing-box" check -c "$_dir/probe.json" >/dev/null 2>&1; then
rm -rf "$_dir"
return 1
fi
"$SB_DIR/sing-box" run -c "$_dir/probe.json" > "$_dir/probe.log" 2>&1 9>&- &
_pid=$!
for _try in 1 2 3 4 5; do
sleep 3
_txt=$(curl -s --max-time 10 -x "socks5h://127.0.0.1:$_port" \
"https://www.cloudflare.com/cdn-cgi/trace" 2>/dev/null || true)
if printf '%s' "$_txt" | grep -qE '^warp='; then break; fi
_txt=""
done
local _line=""
[[ -n "$_txt" ]] && _line=$(warp_trace_parse "$_txt" || true)
if [[ -n "$_line" ]]; then
# 同一探针会话内顺带做流媒体/AI 解锁判断（各一次短超时请求；仅展示用，
# 判断结果只依赖状态码，与出口 IP 一样绝不落盘、不写任何 env/配置/链接）
local _nf _dp _cg _nf_t _dp_t _cg_t
_nf=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 -x "socks5h://127.0.0.1:$_port" "https://www.netflix.com/title/81280792" 2>/dev/null || true)
_dp=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 -x "socks5h://127.0.0.1:$_port" "https://www.disneyplus.com/" 2>/dev/null || true)
_cg=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 -x "socks5h://127.0.0.1:$_port" "https://api.openai.com/v1/models" 2>/dev/null || true)
case "$_nf" in 200) _nf_t="Netflix 可看" ;; 404) _nf_t="Netflix 仅自制剧" ;; 301|302) _nf_t="Netflix 跳转（不确定）" ;; 403) _nf_t="Netflix 未解锁" ;; *) _nf_t="Netflix 不通" ;; esac
case "$_dp" in 200) _dp_t="Disney+ 可达" ;; 301|302) _dp_t="Disney+ 跳转（不确定）" ;; 403) _dp_t="Disney+ 未解锁" ;; *) _dp_t="Disney+ 不通" ;; esac
case "$_cg" in 401) _cg_t="ChatGPT 可达" ;; 403) _cg_t="ChatGPT 未解锁" ;; *) _cg_t="ChatGPT 不通" ;; esac
kill "$_pid" >/dev/null 2>&1 || true
wait "$_pid" 2>/dev/null || true
rm -rf "$_dir"
printf '%s\n' "$_line"
printf '解锁参考：%s · %s · %s（经 WARP 出口实测）\n' "$_nf_t" "$_dp_t" "$_cg_t"
return 0
fi
kill "$_pid" >/dev/null 2>&1 || true
wait "$_pid" 2>/dev/null || true
rm -rf "$_dir"
return 1
}

# 回滚 WARP 变更：与菜单写操作共用同一套事务回滚（恢复备份并重启旧
# 配置，备份在重启验活成功后才清——见 6.9 节 state_rollback）
warp_rollback() {
state_rollback
}

# 把当前全局变量里的 WARP 参数原子生效：先备份三件套、落盘新状态、生成
# 配置（子进程跑 write_config，挡住它校验失败时的 exit）、重启、出口自检；
# 任一步失败自动回滚。菜单切换走这一处，不留半成品
_warp_commit() {
local _mode="$1"
state_backup || return 1
WARP_MODE="$_mode"
save_warp_env || { echo "[错误] WARP 状态落盘失败，已自动回滚" >&2; warp_rollback; return 1; }
if ! ( write_config ); then
echo "[错误] 新配置生成/校验失败，已自动回滚，WARP 模式未改变"
warp_rollback
return 1
fi
# setup_service 启动失败时会 exit：必须放子进程里跑，否则进程直接死、
# 回滚没机会执行（warp.env 已落新模式、配置已是新版，只剩半成品）
if ! ( setup_service ); then
echo "[错误] 新配置下服务启动失败，已自动回滚到之前的状态"
warp_rollback
return 1
fi
if [[ "$_mode" != "off" ]] && ! warp_probe; then
# 新注册的 WARP 账号常有几分钟未激活期（实测最长约 10 分钟，静置后自愈）：
# 立刻判死会把能用的参数回滚掉。先静置 90 秒、用同一套参数复试一次探针，
# 复试仍不过才按原口径回滚（七合一的静置复试经验）
echo "[信息] 出口自检未通过：新注册的 WARP 账号可能还没激活，静置 90 秒后复试一次…"
sleep 90
if ! warp_probe; then
echo "[错误] WARP 已写入配置但出口自检未通过，已自动回滚到之前的状态"
warp_rollback
return 1
fi
echo "[信息] 复试通过（新账号激活较慢，属正常现象）"
fi
if [[ "$_mode" != "off" ]]; then
# 探针自检过的是独立进程，服务进程的 WARP 端点在切换后可能楔住（握手成、
# 无数据）：额外重启一次服务，再经真实服务入站验一次出口，两步都做完才
# 算生效；真实服务验不过同样回滚（口径与探针失败一致）
restart_service
local _sc=0
warp_service_check || _sc=$?
if [[ "$_sc" == "1" ]]; then
echo "[错误] WARP 探针自检通过，但经真实服务的出口验证未通过，已自动回滚到之前的状态"
warp_rollback
return 1
fi
[[ "$_sc" == "2" ]] && echo "[信息] 缺少 VMess 入站参数，跳过经真实服务的出口验证（探针自检与额外重启已完成）"
fi
state_clear_backup
echo "[完成] WARP 出站模式已更新：$(warp_mode_desc)"
# 启用成功顺手展示一次出口 IP 与落地国家（仅展示，取不到不算失败）
if [[ "$_mode" != "off" ]]; then
warp_trace_info || true
fi
return 0
}

# 切换 WARP 模式：需要时才注册（已有参数直接复用，幂等），参数就绪后交给
# _warp_commit 原子生效。调用前须已加载 auto.env（菜单分支负责）。
# $1=目标模式 off|ipv4|all  $2=1 时强制重新注册（先清参数再注册，供换 IP 用；
# 注册失败时只是内存里的参数被清，warp.env 原样未动，等于未做任何修改）
warp_apply() {
local _mode="$1" _force="${2:-0}"
load_warp_env
if [[ "$_mode" != "off" || "$_force" == "1" ]]; then
if [[ "$_force" == "1" ]]; then
WARP_PRIVATE_KEY=""; WARP_V4=""; WARP_V6=""; WARP_RESERVED=""
WARP_PEER_KEY=""; WARP_ENDPOINT_HOST=""; WARP_ENDPOINT_PORT=""; WARP_MTU=""
fi
if ! warp_profile_complete; then
if ! warp_register; then
echo "[错误] WARP 注册未完成，未做任何修改"
return 1
fi
fi
fi
_warp_commit "$_mode"
}

# 更换 WARP IP：强制重新注册一套设备参数（出口 IP 随新账号变更），保持当前
# 模式不变。一次调用只换一次——频繁注册会招 Cloudflare 注册限流（429），
# 想再换请隔段时间。底层走 warp_apply 的强制注册路径：先备份、生成新配置、
# 重启、出口自检，任一步失败自动回滚到旧参数与旧配置（原出口 IP 保住）；
# 普通模式切换的「参数齐全直接复用」幂等路径不经过这里、不受影响
warp_reroll() {
load_warp_env
if [[ "$WARP_MODE" == "off" ]]; then
echo "[提示] WARP 当前为关闭状态，没有可更换的出口 IP；请先在本菜单选 1 或 2 启用 WARP"
return 0
fi
echo "[信息] 正在更换 WARP IP（重新注册一套设备参数，模式保持：$(warp_mode_desc)）…"
if warp_apply "$WARP_MODE" 1; then
return 0
fi
echo "[提示] 更换 WARP IP 未成功，已恢复原有参数与配置（原出口 IP 保持不变）"
return 0
}

# 本机是否有可用的 IPv4 出口（与 ensure_github 的 IPv6 检测同一探法）
has_ipv4_egress() {
curl -4 -fsS --connect-timeout 5 --max-time 8 https://www.cloudflare.com/cdn-cgi/trace >/dev/null 2>&1
}

# 安装时的 WARP 决策（全程零交互，与七合一的差异点：不提问、不收许可证）：
# 已有状态直接保留、不重复决策；否则按环境定默认——无 IPv4 出口默认开启
# IPv4 经 WARP、有 IPv4 出口默认关闭。注册/自检失败一律降级为关闭并留一句
# 总结（WARP_NOTE），绝不中断安装、不留半成品（失败时不保存注册参数，
# 日后可从菜单重新开启）。
warp_install_setup() {
load_warp_env
if [[ "$WARP_MODE" != "off" ]] || warp_profile_complete; then
# 已有完整参数但模式关着：结尾汇总要有一行，别静默缺行
if [[ "$WARP_MODE" == "off" ]] && warp_profile_complete; then
WARP_NOTE="WARP 出站：未开启（已有注册参数，菜单开启时直接复用、不重新注册）"
fi
return 0
fi
if has_ipv4_egress; then
WARP_NOTE="WARP 出站：未开启（本机有 IPv4 出口；可在菜单「WARP 出站」里开启）"
echo "[信息] $WARP_NOTE"
return 0
fi
echo "[信息] 检测到本机无 IPv4 出口，默认开启 WARP 出站（IPv4 经 WARP）…"
if warp_register && warp_probe; then
WARP_MODE="ipv4"
save_warp_env || { echo "[警告] WARP 状态落盘失败，本次按未开启处理" >&2; WARP_MODE="off"; }
WARP_NOTE="WARP 出站：已开启（$(warp_mode_desc)）"
local _ti=""
_ti=$(warp_trace_info || true)
[[ -n "$_ti" ]] && WARP_NOTE="$WARP_NOTE；$_ti"
echo "[信息] $WARP_NOTE"
else
WARP_PRIVATE_KEY=""; WARP_V4=""; WARP_V6=""; WARP_RESERVED=""
WARP_PEER_KEY=""; WARP_ENDPOINT_HOST=""; WARP_ENDPOINT_PORT=""; WARP_MTU=""
WARP_MODE="off"
rm -f "$WARP_ENV_FILE"
WARP_NOTE="WARP 出站：未开启（注册或出口自检未通过，已自动跳过；可在菜单「WARP 出站」里重试）"
# 纯 IPv6 机降级到关 WARP 时把后果说清：域名经 DNS64 还能走，IPv4
# 字面地址没有路（配置里已让其快速失败），别让用户对着「假连接」猜
if no_v4_egress; then
WARP_NOTE="$WARP_NOTE 注意：本机无 IPv4 出口且 WARP 未开启，IPv4 字面地址将不可达（域名不受影响）"
fi
echo "[警告] $WARP_NOTE"
fi
return 0
}

# WARP 出站子菜单（主菜单进入，调用前已加载 auto.env）
do_warp_menu() {
while true; do
load_warp_env
echo
echo "---------- WARP 出站管理 ----------"
echo "当前模式：$(warp_mode_desc)"
if warp_profile_complete; then
echo "注册状态：已注册（参数在 $WARP_ENV_FILE，重复开启直接复用、不重新注册）"
echo "生效 MTU：$(warp_effective_mtu)（上联 MTU：$(uplink_mtu || true)，生成配置时按上联自动留封装余量）"
else
echo "注册状态：未注册（首次开启时用 wgcf 一次性注册，用完即删）"
fi
if [[ "$WARP_MODE" != "off" ]] && warp_profile_complete; then
warp_trace_info || true
fi
echo " 1) IPv4 经 WARP（推荐：给纯 IPv6 机器补 IPv4 出口）"
echo " 2) 全部流量经 WARP（有 IPv6 出口时 IPv6 目标直连）"
echo " 3) 关闭 WARP 出站（配置里不留任何 WARP 内容，零成本）"
echo " 4) 更换 WARP IP（重新注册换一套参数，出口随之变更；频繁更换可能触发 Cloudflare 注册限流）"
echo " 0) 返回（回车/20 秒无输入默认返回）"
local c
c=$(read_choice "请选择 [0-4]：")
case "$c" in
1) warp_apply ipv4 || true;;
2) warp_apply all || true;;
3) warp_apply off || true;;
4) warp_reroll || true;;
0|"") return 0;;
*) echo "无效选择：$c";;
esac
done
}

#----------------------------- 9.7 Argo 隧道（可选，默认关） -------------------
# VMess 入站再经 Cloudflare 隧道出一条链：不暴露源站 IP、无需公网入站，
# 与 VTLS 域名链共存互备（域名链直连/套 CF、Argo 走隧道，互不影响）。
# 本节对 sb.json 零侵入：隧道是独立进程（cloudflared），转发目标是
# http://localhost:${PORT_VMESS}——开与关生成的 sing-box 配置逐字节相同，
# Argo 所需的入站就是常开的 VMess WS 入站本身。
#
# 状态文件 $ARGO_ENV_FILE（600 权限）：只用 grep 解析、从不 source——
# Token 来自用户输入，source 等于把输入当代码执行；解析后逐字段做
# 字符集校验，不合格整份状态按关闭处理。
#   文件不存在            → 关闭（合并版默认）。旧版七合一没有此文件时
#                           默认开临时隧道，合并版按新默认关；但读到旧
#                           版留下的 fixed 配置时尊重其选择、继续开
#   ARGO_ENABLED="0"      → 关闭（菜单/参数里明确关过，优先于一切）
#   ARGO_MODE="temp"      → 临时隧道（trycloudflare 域名，重启会变）
#   ARGO_MODE="fixed"     → 固定隧道（ARGO_TOKEN + ARGO_DOMAIN；转发目标
#                           在 Cloudflare 侧管理，ingress 须指向
#                           http://localhost:${PORT_VMESS}，不一致时
#                           Argo 链返回 502）
ARGO_ENABLED=0
ARGO_MODE="off"
ARGO_TOKEN=""
ARGO_DOMAIN=""
# 固定隧道 Token 的运行态落点：单独文件（600），三条启动路统一用
# --token-file 指它——Token 不进 unit 正文、不进 crontab 行、不进
# 进程命令行（ps 全员可见）
ARGO_TOKEN_FILE="$SB_DIR/argo-token.txt"
ARGO_TOKEN_ENV_FILE="$SB_DIR/argo-token.env"

argo_write_token_files() {
  ( umask 077; printf '%s' "${ARGO_TOKEN:-}" > "$ARGO_TOKEN_FILE" ) || return 1
  chmod 600 "$ARGO_TOKEN_FILE" || return 1
  ( umask 077; printf 'ARGO_TOKEN="%s"\n' "${ARGO_TOKEN:-}" > "$ARGO_TOKEN_ENV_FILE" ) || return 1
  chmod 600 "$ARGO_TOKEN_ENV_FILE"
}

argo_remove_token_files() {
  rm -f "$ARGO_TOKEN_FILE" "$ARGO_TOKEN_ENV_FILE"
}

argo_load_state() {
  ARGO_ENABLED=0; ARGO_MODE="off"; ARGO_TOKEN=""; ARGO_DOMAIN=""
  [[ -f "$ARGO_ENV_FILE" ]] || return 0
  local _en _mode _tok _dom
  _en=$(grep '^ARGO_ENABLED=' "$ARGO_ENV_FILE" 2>/dev/null | cut -d'"' -f2 || true)
  _mode=$(grep '^ARGO_MODE=' "$ARGO_ENV_FILE" 2>/dev/null | cut -d'"' -f2 || true)
  _tok=$(grep '^ARGO_TOKEN=' "$ARGO_ENV_FILE" 2>/dev/null | cut -d'"' -f2 || true)
  _dom=$(grep '^ARGO_DOMAIN=' "$ARGO_ENV_FILE" 2>/dev/null | cut -d'"' -f2 || true)
  [[ "$_en" == "0" ]] && return 0   # 明确关过，优先于模式字段
  case "$_mode" in
    temp)
      ARGO_ENABLED=1; ARGO_MODE="temp" ;;
    fixed)
      if [[ "$_tok" =~ ^[A-Za-z0-9+/=_-]+$ && "$_dom" =~ ^[A-Za-z0-9.-]+$ \
         && "$_dom" == *.* && "$_dom" != .* && "$_dom" != *. ]]; then
        ARGO_ENABLED=1; ARGO_MODE="fixed"; ARGO_TOKEN="$_tok"; ARGO_DOMAIN="$_dom"
      else
        echo "[警告] argo.env 里的固定隧道 Token/域名不完整或格式不对，Argo 按关闭处理（可在菜单「Argo 隧道」里重设）" >&2
      fi ;;
  esac
  return 0
}

# 原子落盘：先写临时文件再改名，避免中途中断留下半份状态
argo_save_state() {
  local _tmp="$ARGO_ENV_FILE.tmp.$$"; reg_tmp "$_tmp"
  {
    printf 'ARGO_ENABLED="%s"\n' "${ARGO_ENABLED:-0}"
    printf 'ARGO_MODE="%s"\n' "${ARGO_MODE:-off}"
    printf 'ARGO_TOKEN="%s"\n' "${ARGO_TOKEN:-}"
    printf 'ARGO_DOMAIN="%s"\n' "${ARGO_DOMAIN:-}"
  } > "$_tmp" || { rm -f "$_tmp"; return 1; }
  chmod 600 "$_tmp" || { rm -f "$_tmp"; return 1; }
  mv -f "$_tmp" "$ARGO_ENV_FILE" || { rm -f "$_tmp"; return 1; }
  chmod 600 "$ARGO_ENV_FILE"
}

argo_mode_desc() {
  case "${ARGO_MODE:-off}" in
    temp)  echo "临时隧道${ARGO_DOMAIN:+（$ARGO_DOMAIN）}" ;;
    fixed) echo "固定隧道${ARGO_DOMAIN:+（$ARGO_DOMAIN）}" ;;
    *)     echo "关闭" ;;
  esac
}

# 从 cloudflared 日志里提取当前临时隧道域名：优先认「创建成功」提示
# 行里的域名，并显式排除 api.trycloudflare.com 提示链接；定位不到提
# 示行时退回「最后一个非 api 匹配」（启动时已清日志，正常只有一个）。
# 此前靠「第二个匹配」猜位置：日志里只剩一个匹配时取到的正是提示
# 链接本身，会拼出一条必坏的 Argo 链接且无报错。解析逻辑集中在一
# 处，cloudflared 改日志版式时只修这里
current_argo_domain() {
  local _d=""
  _d=$(grep -a 'Your quick Tunnel has been created' "$SB_DIR/argo.log" 2>/dev/null \
    | grep -a -o 'https://[A-Za-z0-9-]*\.trycloudflare\.com' \
    | grep -vx 'https://api.trycloudflare.com' | tail -n 1 | sed 's|https://||' || true)
  if [[ -z "$_d" ]]; then
    _d=$(grep -a -o 'https://[A-Za-z0-9-]*\.trycloudflare\.com' "$SB_DIR/argo.log" 2>/dev/null \
      | grep -vx 'https://api.trycloudflare.com' | tail -n 1 | sed 's|https://||' || true)
  fi
  printf '%s' "$_d"
}

# 有 systemd 时把 cloudflared 交给 systemd 托管（崩溃自动拉起 + 开机自启），
# 成功返回 0；无 systemd 时返回 1，调用方回退到 nohup + crontab 老路径。
# $2 可选：EnvironmentFile 路径（固定隧道传 Token 环境文件，unit 正文与
# 进程命令行里都不出现 Token 明文，ExecStart 里只写变量引用）
start_argo_systemd() {
  local exec_cmd="$1" env_file="${2:-}"
  if [[ -d /run/systemd/system ]] || pidof systemd >/dev/null 2>&1; then
    local _env_line=""
    [[ -n "$env_file" ]] && _env_line="EnvironmentFile=$env_file"
    # unit 原子落盘（临时文件＋改名），与主服务 unit 同口径；本 unit 不
    # 加 ProtectSystem=strict：cloudflared 可能要写家目录下的状态，
    # 主服务的收紧不照搬到它身上
    local _unit_tmp="/etc/systemd/system/${ARGO_UNIT}.service.tmp"; reg_tmp "$_unit_tmp"
    cat > "$_unit_tmp" <<EOF
[Unit]
Description=cloudflared Argo tunnel (sing-box-coexist)
After=network.target

[Service]
$_env_line
ExecStart=$exec_cmd
Restart=always
RestartSec=10
StandardOutput=append:$SB_DIR/argo.log
StandardError=append:$SB_DIR/argo.log

[Install]
WantedBy=multi-user.target
EOF
    mv -f "$_unit_tmp" "/etc/systemd/system/${ARGO_UNIT}.service"
    chmod 600 "/etc/systemd/system/${ARGO_UNIT}.service" 2>/dev/null || true
    # 清掉老的 crontab @reboot 自启，避免与 systemd 托管双开
    if command -v crontab >/dev/null 2>&1; then
      (crontab -l 2>/dev/null | grep -v "$SB_DIR/cloudflared") | crontab - >/dev/null 2>&1 || true
    fi
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl enable "$ARGO_UNIT" >/dev/null 2>&1 || true
    systemctl restart "$ARGO_UNIT" >/dev/null 2>&1 || true
    return 0
  fi
  return 1
}

# 确保 cloudflared 已就位且是锁定版本：缺失时按架构拉取锁定版本的
# 官方二进制，按 GitHub API 公布的资产 sha256 摘要校验后才落地（它要
# 常驻 systemd 以 root 运行，供应链口径与核心一致：不跟 latest、摘要
# 取不到与校验不通过分开报、都放弃不用）。已存在的存量二进制同样要
# 过这一关：版本与锁定一致才沿用，不一致或查不到版本一律重拉校验
# 替换——否则旧装机当年裸下载、从没验过的二进制会被一直沿用，锁定
# 对升级用户等于不存在。替换只换文件、不在这里停服务，正在跑的
# Argo 由既有重启流程换上新二进制。成功输出路径，失败返回 1
ensure_cloudflared() {
  local cf="$SB_DIR/cloudflared"
  local _fetch=1
  local cf_arch
  case "$(uname -m)" in
    x86_64) cf_arch="amd64" ;;
    aarch64) cf_arch="arm64" ;;
    armv7l) cf_arch="arm" ;;
    *) cf_arch="${ARCH:-amd64}" ;;
  esac
  if [[ -x "$cf" ]]; then
    local _cur
    _cur=$("$cf" --version </dev/null 2>/dev/null | grep -oE '[0-9]{4}\.[0-9]+\.[0-9]+' | head -n 1 || true)
    if [[ "$_cur" == "$CLOUDFLARED_VERSION" ]]; then
      # 版本对上不等于可信（会打印正确版本号的木马可留存）：再验
      # sha256——优先比下载时落盘的记录，无记录时取官方 API 摘要
      # 比对并补记；摘要取不到时明示未验后沿用（可用性取舍：
      # 离线重启不该把在跑的隧道打掉，风险在输出里说清）
      local _now _rec=""
      _now=$(sha256sum "$cf" 2>/dev/null | awk '{print $1}')
      [[ -f "$SB_DIR/cloudflared.sha256" ]] && _rec=$(cat "$SB_DIR/cloudflared.sha256" 2>/dev/null || true)
      if [[ -z "$_rec" ]]; then
        _rec=$(gh_asset_digest "cloudflare/cloudflared" "$CLOUDFLARED_VERSION" "cloudflared-linux-${cf_arch}")
        if [[ -n "$_rec" && "$_rec" == "$_now" ]]; then
          printf '%s' "$_rec" > "$SB_DIR/cloudflared.sha256" && chmod 600 "$SB_DIR/cloudflared.sha256" || true
        fi
      fi
      if [[ -n "$_rec" && "$_rec" != "$_now" ]]; then
        echo "[警告] 已存在的 cloudflared sha256 与官方摘要/记录不符，重新下载校验版…" >&2
      elif [[ -z "$_rec" ]]; then
        echo "[警告] 已存在的 cloudflared 版本一致但无 sha256 记录、官方摘要也取不到，本次未经完整性校验沿用" >&2
        _fetch=0
      else
        _fetch=0
      fi
    else
      echo "[信息] 已存在的 cloudflared 版本（${_cur:-查不到}）与锁定版本 v${CLOUDFLARED_VERSION} 不一致，重新下载并校验…" >&2
    fi
  fi
  if (( _fetch )); then
    echo "[信息] 下载 cloudflared v${CLOUDFLARED_VERSION}…" >&2
    # cloudflared 的资产命名与 sing-box 不同：官方没有 armv7 资产，arm 版即给 armv7 用
    local _asset="cloudflared-linux-${cf_arch}" _tmp _want _got
    _tmp=$(mktemp); reg_tmp "$_tmp"
    if ! curl -fSL --proto '=https' --proto-redir '=https' --retry 2 --max-time 120 -o "$_tmp" \
      "https://github.com/cloudflare/cloudflared/releases/download/${CLOUDFLARED_VERSION}/${_asset}"; then
      echo "[警告] cloudflared 下载失败" >&2
      rm -f "$_tmp"
      return 1
    fi
    _want=$(gh_asset_digest "cloudflare/cloudflared" "$CLOUDFLARED_VERSION" "$_asset")
    if [[ -z "$_want" ]]; then
      echo "[警告] 无法取得 cloudflared 的官方 sha256 摘要（api.github.com 不可达），已放弃使用本次下载" >&2
      rm -f "$_tmp"
      return 1
    fi
    _got=$(sha256sum "$_tmp" 2>/dev/null | awk '{print $1}')
    if [[ "$_want" != "$_got" ]]; then
      echo "[警告] cloudflared sha256 校验不通过，已放弃使用本次下载" >&2
      rm -f "$_tmp"
      return 1
    fi
    install -m 755 "$_tmp" "$cf" || { rm -f "$_tmp"; return 1; }
    printf '%s' "$_got" > "$SB_DIR/cloudflared.sha256" && chmod 600 "$SB_DIR/cloudflared.sha256" || true
    rm -f "$_tmp"
  fi
  printf '%s' "$cf"
}

# 启动 Argo 固定隧道（Token 方式；ingress 在 Cloudflare 侧管理）。
# Token 只落 600 的专用文件，systemd/nohup/crontab 三条路统一经
# --token-file 读取：明文不进 unit 正文、crontab 行与进程命令行
# （旧 systemd 路径用 --token ${ARGO_TOKEN}，展开后 Token 进 argv、
# ps 全员可见，2026-12-15 深测修复）
start_argo_fixed() {
  local cf
  cf=$(ensure_cloudflared) || { echo "[警告] cloudflared 不可用，固定隧道未启动（不影响其他协议；网络恢复后运行 sbc restart 可重试）"; return 0; }
  if [[ -z "${ARGO_TOKEN:-}" ]]; then
    echo "[错误] 未配置 Argo Token"
    return 1
  fi
  argo_write_token_files
  systemctl stop "$ARGO_UNIT" >/dev/null 2>&1 || true   # 先停掉可能在跑的旧托管实例，避免双开
  pkill -f "$SB_DIR/cloudflared.*tunnel" >/dev/null 2>&1 || true
  sleep 1
  echo "[信息] 固定隧道启动中…"
  local _managed=0
  if start_argo_systemd "$cf tunnel --no-autoupdate run --token-file $ARGO_TOKEN_FILE"; then
    _managed=1
    echo "[信息] 固定隧道已由 systemd 托管（崩溃自动拉起）"
  else
    nohup "$cf" tunnel --no-autoupdate run --token-file "$ARGO_TOKEN_FILE" > "$SB_DIR/argo.log" 2>&1 9>&- &
    if command -v crontab >/dev/null 2>&1; then
      (crontab -l 2>/dev/null | grep -v "$SB_DIR/cloudflared"
       echo "@reboot sleep 15 && $cf tunnel --no-autoupdate run --token-file $ARGO_TOKEN_FILE > $SB_DIR/argo.log 2>&1 &") | crontab - >/dev/null 2>&1 || true
    fi
  fi
  sleep 5
  # 启动后验活（与临时隧道等域名对等）：托管说已启动不等于进程真在跑
  if (( _managed == 1 )); then
    if systemctl is-active --quiet "$ARGO_UNIT" 2>/dev/null; then
      echo "[信息] 固定隧道运行中，域名：${ARGO_DOMAIN:-（未知）}"
    else
      echo "[警告] 固定隧道单元未在运行，日志最后几行："
      tail -n 5 "$SB_DIR/argo.log" 2>/dev/null || true
    fi
  elif pgrep -f "$SB_DIR/cloudflared.*tunnel" >/dev/null 2>&1; then
    echo "[信息] 固定隧道运行中，域名：${ARGO_DOMAIN:-（未知）}"
  else
    echo "[警告] 固定隧道进程未在运行，日志最后几行："
    tail -n 5 "$SB_DIR/argo.log" 2>/dev/null || true
  fi
}

# 启动 Argo（按状态分发）：关闭时直接返回、什么都不做——不下
# cloudflared、不写单元、不动 crontab；隧道失败不阻塞主流程
start_argo() {
  argo_load_state
  if [[ "$ARGO_ENABLED" != "1" ]]; then
    return 0
  fi
  if [[ "$ARGO_MODE" == "fixed" ]]; then
    start_argo_fixed
    return 0
  fi
  echo "[信息] 启动 Argo 临时隧道…"
  local cf
  cf=$(ensure_cloudflared) || { echo "[警告] cloudflared 下载失败，跳过 Argo（不影响其他协议）"; ARGO_DOMAIN=""; return 0; }
  systemctl stop "$ARGO_UNIT" >/dev/null 2>&1 || true   # 若之前由 systemd 托管，先停掉避免双开
  # 通配匹配：固定隧道进程命令行是「tunnel … run …」不含 --url，窄模式
  # 杀不掉它，从固定切临时会双隧道齐跑（与 stop_argo 同一口径）
  pkill -f "$SB_DIR/cloudflared.*tunnel" >/dev/null 2>&1 || true
  sleep 1
  : > "$SB_DIR/argo.log"   # 清空旧日志，避免抓到上一次隧道的域名
  local argo_managed=0
  if start_argo_systemd "$cf tunnel --url http://localhost:${PORT_VMESS} --edge-ip-version auto --no-autoupdate --protocol http2"; then
    argo_managed=1
    echo "[信息] Argo 临时隧道已由 systemd 托管（崩溃自动拉起）"
  else
    nohup "$cf" tunnel --url "http://localhost:${PORT_VMESS}" \
      --edge-ip-version auto --no-autoupdate --protocol http2 \
      > "$SB_DIR/argo.log" 2>&1 9>&- &
    # @reboot 自启无条件先写（与固定分支对称）：等抓到域名才写的话，
    # 60 秒没抓到域名时进程在跑、重启后却不自启，状态与运行不一致。
    # 宽匹配先清旧行：固定隧道的自启也一并清掉，避免重启后双隧道齐跑
    if command -v crontab >/dev/null 2>&1; then
      (crontab -l 2>/dev/null | grep -v "$SB_DIR/cloudflared"
       echo "@reboot sleep 15 && $cf tunnel --url http://localhost:${PORT_VMESS} --edge-ip-version auto --no-autoupdate --protocol http2 > $SB_DIR/argo.log 2>&1 &") | crontab - >/dev/null 2>&1 || true
    fi
  fi
  echo "[信息] 等待 Cloudflare 分配临时域名（最多约 60 秒）…"
  ARGO_DOMAIN=""
  local _i
  for _i in $(seq 1 20); do
    sleep 3
    ARGO_DOMAIN="$(current_argo_domain)"
    [[ -n "$ARGO_DOMAIN" ]] && break
  done
  if [[ -n "${ARGO_DOMAIN:-}" ]]; then
    echo "[信息] Argo 临时域名：$ARGO_DOMAIN（重启后会变化）"
  else
    echo "[警告] 未能获取 Argo 域名，跳过 VMess+Argo（不影响其他协议）"
    echo "[提示] 隧道日志最后几行："
    tail -n 5 "$SB_DIR/argo.log" 2>/dev/null || true
    ARGO_DOMAIN=""
  fi
}

# 关闭 Argo 的运行时残留：停单元、删单元文件、杀进程、清 crontab 自启行。
# 状态文件由调用方先落盘（argo_save_state），本函数只管运行时
stop_argo() {
  systemctl stop "$ARGO_UNIT" >/dev/null 2>&1 || true
  systemctl disable "$ARGO_UNIT" >/dev/null 2>&1 || true
  rm -f "/etc/systemd/system/${ARGO_UNIT}.service"
  systemctl daemon-reload >/dev/null 2>&1 || true
  pkill -f "$SB_DIR/cloudflared.*tunnel" >/dev/null 2>&1 || true
  if command -v crontab >/dev/null 2>&1; then
    (crontab -l 2>/dev/null | grep -v "$SB_DIR/cloudflared") | crontab - >/dev/null 2>&1 || true
  fi
  argo_remove_token_files
  ARGO_DOMAIN=""
}

# Argo 期望状态对齐检查：状态文件声明的开关/模式/令牌（或临时隧道的
# VMess 端口）与现行 Argo 单元 ExecStart（无 systemd 时为 crontab
# @reboot 行）不一致、或单元/自启行缺失时返回 0（需要重建），一致
# 返回 1。关闭状态下单元文件或自启行还在，同样算分歧（需要清理）。
argo_unit_diverged() {
  local _want _cur=""
  argo_load_state
  if [[ "$ARGO_ENABLED" != "1" ]]; then
    [[ -f "/etc/systemd/system/${ARGO_UNIT}.service" ]] && return 0
    if command -v crontab >/dev/null 2>&1 \
       && crontab -l 2>/dev/null | grep -q "$SB_DIR/cloudflared"; then
      return 0
    fi
    return 1
  fi
  if [[ "$ARGO_MODE" == "fixed" ]]; then
    # Token 不再进命令行/unit 正文，分歧判定只看命令形状，Token 本身
    # 另比专用文件的内容（文件缺失或内容对不上同样算分歧）
    _want="tunnel --no-autoupdate run --token-file"
    if [[ -f "$ARGO_TOKEN_FILE" ]]; then
      [[ "$(cat "$ARGO_TOKEN_FILE" 2>/dev/null || true)" == "$ARGO_TOKEN" ]] || return 0
    elif [[ -f "$ARGO_TOKEN_ENV_FILE" ]]; then
      grep -qx "ARGO_TOKEN=$ARGO_TOKEN" "$ARGO_TOKEN_ENV_FILE" 2>/dev/null || return 0
    else
      return 0
    fi
  else
    _want="tunnel --url http://localhost:${PORT_VMESS}"
  fi
  if [[ -f "/etc/systemd/system/${ARGO_UNIT}.service" ]]; then
    _cur=$(grep '^ExecStart=' "/etc/systemd/system/${ARGO_UNIT}.service" 2>/dev/null | sed 's/^ExecStart=//' || true)
  elif command -v crontab >/dev/null 2>&1; then
    _cur=$(crontab -l 2>/dev/null | grep '@reboot' | grep "$SB_DIR/cloudflared" || true)
  fi
  [[ -n "$_cur" && "$_cur" == *"$_want"* ]] && return 1
  return 0
}

# 安装时的 Argo 决策（默认关）：优先级——环境变量参数 SBOX_ARGO
# （off|temp|fixed，fixed 还需 SBOX_ARGO_TOKEN + SBOX_ARGO_DOMAIN）>
# 已有状态文件（尊重现状、不重复问）> 交互时一问（20 秒，回车/超时
# = 不开）> 关。结论落 ARGO_NOTE，安装结尾统一播报；本函数只写状态
# 文件，真正启动在 setup_service 之后由 start_argo 按状态执行。
argo_install_setup() {
  ARGO_NOTE=""
  if [[ -n "${SBOX_ARGO:-}" ]]; then
    case "$SBOX_ARGO" in
      temp)
        ARGO_ENABLED=1; ARGO_MODE="temp"; ARGO_TOKEN=""; ARGO_DOMAIN=""
        argo_save_state
        ARGO_NOTE="Argo 隧道：已开启（临时隧道，重启后域名会变；固定隧道可在菜单「Argo 隧道」里设置）"
        ;;
      fixed)
        if [[ "${SBOX_ARGO_TOKEN:-}" =~ ^[A-Za-z0-9+/=_-]+$ && "${SBOX_ARGO_DOMAIN:-}" =~ ^[A-Za-z0-9.-]+$ \
           && "${SBOX_ARGO_DOMAIN:-}" == *.* && "${SBOX_ARGO_DOMAIN:-}" != .* && "${SBOX_ARGO_DOMAIN:-}" != *. ]]; then
          ARGO_ENABLED=1; ARGO_MODE="fixed"; ARGO_TOKEN="$SBOX_ARGO_TOKEN"; ARGO_DOMAIN="$SBOX_ARGO_DOMAIN"
          argo_save_state
          ARGO_NOTE="Argo 隧道：已开启（固定隧道 $ARGO_DOMAIN；请确认 Cloudflare 侧 ingress 指向 http://localhost:${PORT_VMESS}，不一致时 Argo 链返回 502）"
        else
          echo "[警告] SBOX_ARGO=fixed 但 Token/域名参数不完整或格式不对，Argo 不开启"
          # 明确落盘关闭状态：不落盘的话，旧 argo.env 若恰是 fixed 开启，
          # start_argo 会按旧状态把隧道拉起来，与播报的「未开启」相悖
          ARGO_ENABLED=0; ARGO_MODE="off"; ARGO_TOKEN=""; ARGO_DOMAIN=""
          argo_save_state
          ARGO_NOTE="Argo 隧道：未开启（参数不完整；可在菜单「Argo 隧道」里设置）"
        fi
        ;;
      *)
        ARGO_ENABLED=0; ARGO_MODE="off"; ARGO_TOKEN=""; ARGO_DOMAIN=""
        argo_save_state
        ARGO_NOTE="Argo 隧道：未开启（可在菜单「Argo 隧道」里开启）"
        ;;
    esac
    echo "[信息] $ARGO_NOTE"
    return 0
  fi
  if [[ -f "$ARGO_ENV_FILE" ]]; then
    argo_load_state
    if [[ "$ARGO_ENABLED" == "1" ]]; then
      ARGO_NOTE="Argo 隧道：保持已有设置（$(argo_mode_desc)）"
    else
      ARGO_NOTE="Argo 隧道：未开启（可在菜单「Argo 隧道」里开启）"
    fi
    echo "[信息] $ARGO_NOTE"
    return 0
  fi
  if [[ "${ACTION:-}" == "install" && -t 0 && -z "${SBOX_YES:-}" ]]; then
    local _ans=""
    read -t "$CHOICE_TIMEOUT" -rp "Argo 隧道（VMess 经 Cloudflare 隧道的备用链）：回车/${CHOICE_TIMEOUT} 秒不输入 = 不开启；输入 t = 临时隧道；输入 f = 固定隧道（需 Token+域名）： " _ans || true
    case "${_ans,,}" in
      t|temp)
        ARGO_ENABLED=1; ARGO_MODE="temp"; ARGO_TOKEN=""; ARGO_DOMAIN=""
        argo_save_state
        ARGO_NOTE="Argo 隧道：已开启（临时隧道，重启后域名会变；固定隧道可在菜单「Argo 隧道」里设置）"
        echo "[信息] $ARGO_NOTE"
        return 0
        ;;
      f|fixed)
        local _tok="" _dom=""
        read -s -t "$INPUT_TIMEOUT" -rp "固定隧道 Token（Cloudflare 后台创建隧道时给出，输入不回显）： " _tok || _tok=""
        echo
        read -t "$INPUT_TIMEOUT" -rp "固定隧道域名（如 tun.example.com）： " _dom || _dom=""
        _dom=$(printf '%s' "$_dom" | tr -d '[:space:]' | tr 'A-Z' 'a-z')
        if [[ "$_tok" =~ ^[A-Za-z0-9+/=_-]+$ && "$_dom" =~ ^[a-z0-9.-]+$ \
           && "$_dom" == *.* && "$_dom" != .* && "$_dom" != *. ]]; then
          ARGO_ENABLED=1; ARGO_MODE="fixed"; ARGO_TOKEN="$_tok"; ARGO_DOMAIN="$_dom"
          argo_save_state
          ARGO_NOTE="Argo 隧道：已开启（固定隧道 $_dom；请确认 Cloudflare 侧 ingress 指向 http://localhost:${PORT_VMESS}，不一致时 Argo 链返回 502）"
          echo "[信息] $ARGO_NOTE"
          return 0
        fi
        echo "[警告] Token/域名不完整或格式不对，Argo 不开启（装完可在菜单「Argo 隧道」里设置）"
        ;;
    esac
  fi
  ARGO_NOTE="Argo 隧道：未开启（可在菜单「Argo 隧道」里开启）"
  echo "[信息] $ARGO_NOTE"
  return 0
}

# 装机判定为关时的遗留对齐：旧装机（如旧版临时隧道）没有状态文件、
# 判定按默认关，但遗留的 Argo 单元/自启可能还在——播报与运行不一致
# 时在此顺手停干净（与 do_restart 的对齐同款），再继续安装；判定为
# 开时什么都不做。触发只认脚本自己的单元文件/crontab 痕迹（旧装机
# 遗留必居其一，argo_unit_diverged 已覆盖）：不许按进程命令行 pgrep
# 触发——同目录下用户自建的 cloudflared 隧道（如另起 systemd 单元的
# 命名隧道）命令行同形，会被误杀（实测踩过）
argo_align_off_after_install() {
  [[ "${ARGO_ENABLED:-0}" == "1" ]] && return 0
  if argo_unit_diverged; then
    echo "[信息] 检测到旧装机遗留的 Argo 隧道仍在运行，按关闭状态清理对齐"
    stop_argo
  fi
}

# 加载已保存的配置，不存在则报错退出（菜单/动作路径共用）
load_env_or_exit() {
  if [[ ! -f "$ENV_FILE" ]]; then
    echo "[错误] 未找到配置文件 $ENV_FILE，请先运行安装"
    exit 1
  fi
  load_env_file
  argo_load_state
  if [[ "$ARGO_MODE" == "temp" && -z "$ARGO_DOMAIN" ]]; then
    ARGO_DOMAIN="$(current_argo_domain)"
  fi
}

# 重启（菜单项 3 与 restart 动作共用）：本体重启后对齐 Argo 期望状态。
# 配置无分歧时不扰动在跑的隧道——临时隧道一旦重连就会换域名、已分享
# 的链接随之作废；仅当隧道没在运行时才按现行配置把它拉起来。Argo
# 关闭时顺手清掉可能残留的单元/自启（外部手改状态文件后靠它对齐）。
do_restart() {
  # 与其他子命令共用同一道存在性守卫：未安装时给统一提示，而不是
  # 让 systemctl 对着不存在的单元报一串看不懂的错
  [[ -f "$ENV_FILE" ]] || { echo "[错误] 尚未安装，请先运行安装"; return 1; }
  load_env_file
  restart_service || true
  argo_load_state
  if [[ "$ARGO_ENABLED" != "1" ]]; then
    if argo_unit_diverged; then stop_argo; fi
    return 0
  fi
  if argo_unit_diverged; then
    echo "[信息] 检测到 Argo 配置与运行状态不一致，按 argo.env 重新生成"
    start_argo
  elif [[ -d /run/systemd/system ]] || pidof systemd >/dev/null 2>&1; then
    systemctl is-active --quiet "$ARGO_UNIT" 2>/dev/null || start_argo
  else
    pgrep -f "$SB_DIR/cloudflared.*tunnel" >/dev/null 2>&1 || start_argo
  fi
}

# Argo 隧道管理子菜单（主菜单进入）：开（临时/固定）、关、抓域名都在这里
do_argo_menu() {
  # 管道进菜单时 read 会吃脚本流（2026-12-15 深测修复）：无终端直接
  # 报错返回；有 /dev/tty 时从终端读并带超时，与 read_choice 同口径
  if [[ ! -t 0 && ! -r /dev/tty ]]; then
    echo "[错误] Argo 隧道管理需要在终端里操作"
    return 1
  fi
  load_env_or_exit
  while true; do
    argo_load_state
    if [[ "$ARGO_MODE" == "temp" && -z "$ARGO_DOMAIN" ]]; then
      ARGO_DOMAIN="$(current_argo_domain)"
    fi
    echo
    echo "---------- Argo 隧道管理 ----------"
    echo "当前状态：$(argo_mode_desc)"
    echo "转发目标：http://localhost:${PORT_VMESS:-（未知）}（本机 VMess 入站；固定隧道的 ingress 在 Cloudflare 侧管理，须与此一致）"
    echo " 1) 开启/重启临时隧道（trycloudflare 域名，重启会变）"
    echo " 2) 设置固定隧道（输入 Token + 域名后开启）"
    echo " 3) 关闭 Argo（停隧道、删自启，不留残留）"
    echo " 4) 重新抓取临时隧道域名并显示链接"
    echo " 0) 返回（回车/20 秒无输入默认返回）"
    local c
    c=$(read_choice "请选择 [0-4]：")
    case "$c" in
      1)
        ARGO_ENABLED=1; ARGO_MODE="temp"; ARGO_TOKEN=""; ARGO_DOMAIN=""
        argo_save_state || { echo "[错误] Argo 状态落盘失败，未切换"; continue; }
        start_argo
        print_links
        ;;
      2)
        local _tok="" _dom=""
        if [[ -r /dev/tty ]]; then
          read -s -t "$INPUT_TIMEOUT" -rp "输入 Argo Tunnel Token（输入不回显）: " _tok </dev/tty || _tok=""
          echo
          read -t "$INPUT_TIMEOUT" -rp "输入固定隧道域名（如 tun.example.com）: " _dom </dev/tty || _dom=""
        else
          read -s -t "$INPUT_TIMEOUT" -rp "输入 Argo Tunnel Token（输入不回显）: " _tok || _tok=""
          echo
          read -t "$INPUT_TIMEOUT" -rp "输入固定隧道域名（如 tun.example.com）: " _dom || _dom=""
        fi
        _dom=$(printf '%s' "$_dom" | tr -d '[:space:]' | tr 'A-Z' 'a-z')
        if [[ ! "$_tok" =~ ^[A-Za-z0-9+/=_-]+$ ]]; then
          echo "[错误] Token 格式不对（应为 Cloudflare 签发的长字符串，只含字母、数字与 +/=_- 等符号）"
          continue
        fi
        if [[ ! "$_dom" =~ ^[a-z0-9.-]+$ || "$_dom" != *.* || "$_dom" == .* || "$_dom" == *. ]]; then
          echo "[错误] 域名格式不对（示例：tun.example.com）"
          continue
        fi
        ARGO_ENABLED=1; ARGO_MODE="fixed"; ARGO_TOKEN="$_tok"; ARGO_DOMAIN="$_dom"
        argo_save_state || { echo "[错误] Argo 状态落盘失败，未切换"; continue; }
        echo "[提示] 请确认 Cloudflare 侧隧道 ingress 指向 http://localhost:${PORT_VMESS}，不一致时 Argo 链会返回 502"
        start_argo
        print_links
        echo "[完成] 已切换到固定隧道：$_dom"
        ;;
      3)
        ARGO_ENABLED=0; ARGO_MODE="off"; ARGO_TOKEN=""; ARGO_DOMAIN=""
        argo_save_state || { echo "[错误] Argo 状态落盘失败，未关闭"; continue; }
        stop_argo
        print_links >/dev/null || true   # 顺手重写链接文件，去掉已关掉的 Argo 条目，不留死链接
        echo "[完成] Argo 已关闭（菜单里随时可重新开启）"
        ;;
      4)
        ARGO_DOMAIN="$(current_argo_domain)"
        if [[ -n "$ARGO_DOMAIN" ]]; then
          echo "[信息] 抓到域名：$ARGO_DOMAIN"
          print_links
        else
          echo "[警告] 日志里还没有域名，隧道可能没在跑或仍在启动中"
          tail -n 5 "$SB_DIR/argo.log" 2>/dev/null || true
        fi
        ;;
      0|"") return 0 ;;
      *) echo "无效选择：$c" ;;
    esac
  done
}

# 端口变更后的 Argo 一致性提醒（换端口/重置身份共用）：VMess 端口一变，
# 固定隧道在 Cloudflare 侧的 ingress 还指着旧端口、不改必 502；临时
# 隧道重启后域名会变、旧 Argo 链接作废。装机流程与 Argo 子菜单里都有
# 这句，唯独端口变更路径此前漏了
argo_port_change_note() {
  argo_load_state
  [[ "${ARGO_ENABLED:-0}" == "1" ]] || return 0
  if [[ "$ARGO_MODE" == "fixed" ]]; then
    echo "[提醒] VMess 端口已变为 ${PORT_VMESS}：固定隧道在 Cloudflare 侧的 ingress 仍指向旧端口，请去 CF 后台把目标改成 http://localhost:${PORT_VMESS}，否则 Argo 链会返回 502"
  elif [[ "$ARGO_MODE" == "temp" ]]; then
    echo "[提醒] 临时隧道重启后域名会变，旧的 Argo 链接随之作废，请以本次新链接为准"
  fi
}

#----------------------------- 10. 链接 ---------------------------------------
# 只探 IPv4 的公网地址（裸地址输出，探不到输出空）。候选必须过
# ip_format_ok 严验：探测源返回垃圾串（999.999.999.999 之类）不许
# 直进链接与证书 SAN
_get_ip4() {
  local src ip=""
  for src in "https://icanhazip.com" "https://ip.sb" "https://ifconfig.me/ip" "https://api.ipify.org"; do
    ip=$(curl --noproxy '*' -fsSL --max-time 8 -4 "$src" 2>/dev/null | tr -d '[:space:]' || true)
    if [[ "$ip" != *:* ]] && ip_format_ok "$ip"; then echo "$ip"; return 0; fi
  done
  echo ""
}

# 只探 IPv6 的公网地址（裸地址输出，探不到输出空；探测源与 v4 对齐，
# 同为四个——此前少了 api.ipify.org，纯 v6 机少一层回退）
_get_ip6() {
  local src ip=""
  for src in "https://icanhazip.com" "https://ip.sb" "https://ifconfig.me/ip" "https://api.ipify.org"; do
    ip=$(curl --noproxy '*' -fsSL --max-time 8 -6 "$src" 2>/dev/null | tr -d '[:space:]' || true)
    if [[ "$ip" == *:* ]] && ip_format_ok "$ip"; then echo "$ip"; return 0; fi
  done
  echo ""
}

# $1（裸地址）是不是长在本机网卡上：IPv6 两边先展开归一再比，防写法
# 不同误判。get_ip 拿它与探测结果交叉验证用
_ip_is_local() {
  local _want="$1" _a
  if [[ "$_want" == *:* ]]; then
    local _wn
    _wn=$(ipv6_expand "$_want")
    for _a in $(nic_ip_set); do
      [[ "$_a" == *:* ]] || continue
      [[ "$(ipv6_expand "$_a")" == "$_wn" ]] && return 0
    done
    return 1
  fi
  [[ " $(nic_ip_set) " == *" $_want "* ]]
}

get_ip() {
  # 配置里存过手填的公网 IP（auto.env 的 PUBLIC_IP）时优先用它：验解析、
  # 证书 SAN、链接生成都认这一个，不再重复探测/询问（格式与探测结果
  # 一致：IPv4 裸写、IPv6 带方括号）
  if [[ -n "${PUBLIC_IP:-}" ]]; then
    if [[ "$PUBLIC_IP" == *:* ]]; then echo "[$PUBLIC_IP]"; else echo "$PUBLIC_IP"; fi
    return 0
  fi
  # --noproxy '*' 是铁律的一部分：继承 shell 的 http_proxy 时取回的是
  # 代理出口 IP，它会被写进全部链接、sslip 域名、证书 SAN 与解析校验，
  # 全脚本只许机器真实地址进这些地方，探测必须直连（在 _get_ip4/6 里）
  # 选址口径：探测到的 v4 若长在本机网卡上，直接采用；不在网卡上时
  # 它可能是 1:1 NAT 的公网 IP（入站照样通，如 Oracle 的公网 IP 本就
  # 不在网卡上），也可能是共享 NAT 的出口（入站不通）——此时若同时
  # 探到「长在本机网卡上」的公网 v6，优先用 v6（NAT v4＋独立公网
  # v6 的双栈机此前会生成九条全指向死 v4 的链接）；没有这种 v6 才
  # 沿用 v4（1:1 NAT 假设，与此前行为一致）
  local _v4 _v6
  _v4=$(_get_ip4)
  if [[ -n "$_v4" ]]; then
    if _ip_is_local "$_v4"; then echo "$_v4"; return 0; fi
    _v6=$(_get_ip6)
    if [[ -n "$_v6" ]] && _ip_is_local "$_v6"; then echo "[$_v6]"; return 0; fi
    echo "$_v4"; return 0
  fi
  _v6=$(_get_ip6)
  [[ -n "$_v6" ]] && { echo "[$_v6]"; return 0; }
  echo ""
}

# URL 百分号编码（链接里 userinfo 的密码部分用）：只放行 RFC 3986
# 非保留字符，其余按字节编码。出厂密码都是 hex/base64url、编码后
# 不变；防的是手改 env 把带 @ # ? / 的密码塞进来时链接静默损坏。
# 必须按字节迭代：UTF-8 locale 下 bash 的 ${#s}/下标/\'c 都按字符走，
# 中文等多字节字符会被编成单个 %<码点> 而不是逐字节 %XX，编出来的
# 链接是错的——LC_ALL=C 局部锁定后三者都按字节，ASCII 输出不变
url_encode() {
  local _s="$1" _out="" _c _i
  local LC_ALL=C
  for (( _i=0; _i<${#_s}; _i++ )); do
    _c="${_s:_i:1}"
    case "$_c" in
      [A-Za-z0-9._~-]) _out+="$_c" ;;
      *) printf -v _c '%%%02X' "'$_c"; _out+="$_c" ;;
    esac
  done
  printf '%s' "$_out"
}

print_links() {
  [[ -f "$ENV_FILE" ]] || { echo "[错误] 尚未安装"; return 1; }
  load_env_file
  argo_load_state
  if [[ "$ARGO_MODE" == "temp" && -z "$ARGO_DOMAIN" ]]; then
    ARGO_DOMAIN="$(current_argo_domain)"
  fi
  # 旧版（三协议）env 直接看链接会缺新协议字段：提示先重跑安装补齐，不硬拼坏链接
  if [[ -z "${PORT_VMESS:-}" || -z "${PORT_TUIC:-}" || -z "${PORT_ANYTLS:-}" \
     || -z "${PORT_TROJAN:-}" || -z "${PORT_NAIVE:-}" || -z "${PORT_VTLS:-}" \
     || -z "${TROJAN_PASS:-}" || -z "${TUIC_PASS:-}" || -z "${ANYTLS_PASS:-}" \
     || -z "${NAIVE_USER:-}" || -z "${NAIVE_PASS:-}" ]]; then
    echo "[提示] 当前配置还是旧版格式，请先重跑一次安装（身份与原端口不变，自动补齐新协议）再看链接"
    return 1
  fi
  local ip host ip_bare
  ip="$(get_ip)"
  ip_bare="${ip#[}"; ip_bare="${ip_bare%]}"   # 裸地址：仅 VMess 的 add 字段用（base64-JSON 不是 URI，不带方括号）
  host="$(hostname)"
  local vl_link vm_link hy_link tuic_link an_link ss_user ss_link tj_link nv_link vt_link ag_link
  vl_link="vless://${UUID}@${ip}:${PORT_REALITY}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${SNI_REALITY}&fp=chrome&pbk=${PUBKEY}&sid=${SHORTID}&type=tcp&headerType=none#full-reality-${host}"
  vm_link="vmess://$(printf '{"add":"%s","aid":"0","host":"%s","id":"%s","net":"ws","path":"%s-vm","port":"%s","ps":"vm-ws-%s","tls":"","type":"none","v":"2"}' \
    "$ip_bare" "$SNI_SELF" "$UUID" "$UUID" "$PORT_VMESS" "$host" | b64)"
  hy_link="hysteria2://$(url_encode "$HY2_PASS")@${ip}:${PORT_HY2}/?insecure=1&sni=${SNI_HY2}#full-hy2-${host}"
  tuic_link="tuic://${UUID}:$(url_encode "$TUIC_PASS")@${ip}:${PORT_TUIC}?congestion_control=bbr&udp_relay_mode=native&alpn=h3&sni=${SNI_SELF}&insecure=1&allowInsecure=1&allow_insecure=1#full-tuic-${host}"
  an_link="anytls://$(url_encode "$ANYTLS_PASS")@${ip}:${PORT_ANYTLS}?sni=${SNI_SELF}&allowInsecure=1&insecure=1#full-anytls-${host}"
  ss_user=$(printf '%s' "${SS_METHOD}:${SS_KEY}" | base64 -w0 2>/dev/null | tr '+/' '-_' | tr -d '=')
  ss_link="ss://${ss_user}@${ip}:${PORT_SS}#full-ss-${host}"
  tj_link="trojan://$(url_encode "$TROJAN_PASS")@${ip}:${PORT_TROJAN}?security=tls&sni=${SNI_SELF}&allowInsecure=1&insecure=1#full-trojan-${host}"
  nv_link="naive+https://$(url_encode "$NAIVE_USER"):$(url_encode "$NAIVE_PASS")@${ip}:${PORT_NAIVE}?sni=${SNI_SELF}&insecure=1&allowInsecure=1#full-naive-${host}"
  # 域名链：地址就用域名本身（用户自己的域名或临时域名都直连源站；
  # 用户装完去面板开了黄云后，同一条链接经 CF 回源照样能用，不用换）
  local _vt_host="${TLS_DOMAIN:-$SNI_SELF}" _vt_addr="${TLS_DOMAIN:-$ip}" _vt_ins="&allowInsecure=1"
  # 真证书生效时链接不用再允许不安全证书
  if [[ "${TLS_CERT_MODE:-self}" == "acme" ]] && is_user_domain; then _vt_ins=""; fi
  vt_link="vless://${UUID}@${_vt_addr}:${PORT_VTLS:-443}?encryption=none&security=tls&sni=${_vt_host}&fp=chrome&type=ws&host=${_vt_host}&path=${UUID}-vt${_vt_ins}#full-vtls-${host}"
  reg_tmp "$LINKS_FILE.tmp"
  {
    echo "================ sing-box-coexist（全功能版）节点链接 ================"
    echo "生成时间：$(date '+%Y-%m-%d %H:%M:%S')"
    echo "DNS 解析模式：$(dns_mode_desc)"
    echo
    if [[ -z "$ip" ]]; then
      echo "[警告] 未能获取公网 IP：下方直连链接的服务器地址为空，使用前请把 @: 替换为 @服务器IP:"
      echo "       （VMess 的 add 字段同理），或稍后重跑 sbc links"
      echo
    fi
    echo "VLESS + Reality (TCP/${PORT_REALITY})"
    echo "$vl_link"
    echo
    echo "VMess + WS (TCP/${PORT_VMESS})"
    echo "$vm_link"
    echo
    if [[ "${ARGO_ENABLED:-0}" == "1" ]]; then
      if [[ -n "${ARGO_DOMAIN:-}" ]]; then
        local _argo_note="临时隧道，重启后会变"
        [[ "$ARGO_MODE" == "fixed" ]] && _argo_note="固定隧道"
        ag_link="vmess://$(printf '{"add":"cloudflare-ech.com","aid":"0","host":"%s","id":"%s","net":"ws","path":"%s-vm","port":"443","ps":"vm-argo-%s","tls":"tls","sni":"%s","fp":"chrome","type":"none","v":"2"}' \
          "$ARGO_DOMAIN" "$UUID" "$UUID" "$host" "$ARGO_DOMAIN" | b64)"
        echo "VMess + Argo 隧道（${ARGO_DOMAIN}，${_argo_note}）"
        echo "$ag_link"
        echo
      else
        echo "VMess + Argo 隧道：已开启但域名未取得（隧道未启动或仍在建立，sbc 菜单「Argo 隧道」里可重新抓取）"
        echo
      fi
    fi
    echo "Hysteria2 (UDP/${PORT_HY2})"
    echo "$hy_link"
    echo
    echo "TUIC v5 (UDP/${PORT_TUIC})"
    echo "$tuic_link"
    echo
    echo "AnyTLS (TCP/${PORT_ANYTLS})"
    echo "$an_link"
    echo
    echo "Shadowsocks 2022 (TCP+UDP/${PORT_SS})"
    echo "$ss_link"
    echo
    echo "Trojan (TCP/${PORT_TROJAN})"
    echo "$tj_link"
    echo
    echo "Naive (TCP/${PORT_NAIVE})"
    echo "$nv_link"
    echo
    echo "VLESS + WS + TLS（域名：${TLS_DOMAIN:-未设置}，TCP/${PORT_VTLS:-443}）"
    if is_user_domain; then
      if [[ "${TLS_CERT_MODE:-self}" == "acme" ]]; then
        echo "（自己的域名 + Let's Encrypt 真证书）"
      else
        echo "（自己的域名 + 自签证书）"
      fi
    elif [[ "${TLS_DOMAIN_AUTO:-1}" == "1" ]]; then
      echo "（临时域名 + 自签证书，自签直连）"
    else
      echo "（自签证书）"
    fi
    echo "$vt_link"
    echo
    echo "======================================================="
    echo "提示：链接已保存到 $LINKS_FILE；管理菜单：sbc"
  } | tee "$LINKS_FILE.tmp"
  # 看链接不是只读操作的风险点：公网 IP 探测恰好全失败时生成的是地址
  # 为空的坏链接，绝不能拿它覆盖掉之前保存的好链接文件——只打屏
  if [[ -n "$ip" ]]; then
    mv -f "$LINKS_FILE.tmp" "$LINKS_FILE"
    chmod 600 "$LINKS_FILE"
  else
    rm -f "$LINKS_FILE.tmp"
    echo "[提示] 本次未探测到公网 IP，链接只显示在屏幕上、没有写入 $LINKS_FILE（文件里仍是上次的好链接）"
  fi
}

#----------------------------- 11. 卸载 ---------------------------------------
do_uninstall() {
  echo "[信息] 卸载 sing-box-coexist…"
  # 解析记录是装机人自己在面板加的，脚本不碰；只提醒一句去向
  if [[ -f "$ENV_FILE" ]]; then
    TLS_DOMAIN=$(grep '^TLS_DOMAIN=' "$ENV_FILE" 2>/dev/null | cut -d'"' -f2 || true)
    if is_user_domain; then
      echo "[信息] 提醒：你在面板里给 ${TLS_DOMAIN} 加的那条解析记录是自己的，脚本没有动它；不用了请去面板自行删除。"
    fi
  fi
  systemctl stop "$UNIT" >/dev/null 2>&1 || true
  systemctl disable "$UNIT" >/dev/null 2>&1 || true
  rm -f "/etc/systemd/system/${UNIT}.service"
  systemctl stop "$ARGO_UNIT" >/dev/null 2>&1 || true
  systemctl disable "$ARGO_UNIT" >/dev/null 2>&1 || true
  rm -f "/etc/systemd/system/${ARGO_UNIT}.service"
  systemctl daemon-reload >/dev/null 2>&1 || true
  pkill -f "$SB_DIR/sing-box run -c $SB_DIR/sb.json" >/dev/null 2>&1 || true
  pkill -f "$SB_DIR/cloudflared.*tunnel" >/dev/null 2>&1 || true
  if command -v crontab >/dev/null 2>&1; then
    (crontab -l 2>/dev/null | grep -v "sing-box-coexist" | grep -v "$SB_DIR/cloudflared") | crontab - >/dev/null 2>&1 || true
  fi
  rm -f /usr/local/bin/sbc
  # sbox 兼容包装是本脚本写的才删（来历不明的同名文件不碰）
  if grep -q "sing-box-coexist" /usr/local/bin/sbox 2>/dev/null; then
    rm -f /usr/local/bin/sbox
  fi
  # 装机时为绕行 GitHub 换过的 DNS（DNS64）在卸载时还原，别让机器在
  # 脚本卸掉后还指着脚本选的解析器
  if [[ -f "${RESOLV_CONF:-/etc/resolv.conf}.sbox-bak" ]]; then
    cp -f "${RESOLV_CONF:-/etc/resolv.conf}.sbox-bak" "${RESOLV_CONF:-/etc/resolv.conf}" 2>/dev/null || true
    rm -f "${RESOLV_CONF:-/etc/resolv.conf}.sbox-bak"
    echo "[信息] 已还原装机时备份的原始 DNS 配置（resolv.conf）"
  fi
  # 防火墙按装机记录逐条回收（记录文件在 SB_DIR 里，必须赶在删目录
  # 之前做）：只删记录里有的，别人加的规则一概不碰
  local _fw_cleaned=0
  if [[ -f "$FW_RULES_FILE" ]]; then
    local _pair
    while IFS= read -r _pair; do
      [[ -n "$_pair" ]] || continue
      fw_apply_one delete "${_pair%/*}" "${_pair#*/}"
    done < "$FW_RULES_FILE"
    fw_reload_persist
    _fw_cleaned=1
    echo "[信息] 已按装机记录回收本脚本放行过的防火墙规则"
  fi
  # 删除前守卫：SB_DIR 为空或指到根目录时绝不执行 rm -rf（环境变量被
  # 污染/误改时防误删），宁可中止卸载、留待人工处理
  if ! sb_dir_ok "${SB_DIR:-}"; then
    echo "[错误] 安装目录取值异常（SB_DIR=「${SB_DIR:-}」），已中止卸载删除，请检查后重试" >&2
    return 1
  fi
  # SELinux semanage 端口标签回收（装机时打的 http_port_t）：只删
  # 记录里端口的标签，删不掉不阻塞卸载
  if command -v semanage >/dev/null 2>&1 && [[ -f "$FW_RULES_FILE" ]]; then
    local _sp
    while IFS= read -r _sp; do
      [[ -n "$_sp" ]] || continue
      semanage port -d -t http_port_t -p "${_sp#*/}" "${_sp%/*}" >/dev/null 2>&1 || true
    done < "$FW_RULES_FILE"
  fi
  rm -rf "$SB_DIR" "$LINKS_FILE"
  rm -f /var/log/sing-box-coexist.log
  echo "[信息] 卸载完成。以下装机改动未自动还原，请按需手动处理："
  if (( _fw_cleaned == 0 )); then
    echo " - 防火墙放行规则（没有装机记录可依：九个节点端口，以及签真证书时可能开过的 80/tcp，请自行清理）"
  fi
  if [[ -f /etc/selinux/config ]] && grep -q '^SELINUX=permissive' /etc/selinux/config 2>/dev/null; then
    echo " - SELinux 当前为 permissive（装机时可能由本脚本从 enforcing 切换）"
  fi
}

#----------------------------- 12. 菜单 ---------------------------------------
# 选择类读取：20 秒超时/回车=默认；超时保留已输入（|| true，不覆盖变量）
read_choice() {
  local _v=""
  if [[ -r /dev/tty ]]; then
    read -t 20 -rp "$1" _v </dev/tty || true
  else
    read -t 20 -rp "$1" _v || true
  fi
  printf '%s' "$_v"
}

# 菜单动作失败承接：动作函数 return 1 时 set -e 会把整个菜单带走
# （更新证书失败旧证已恢复、人却被踢出菜单）。交互层承接失败回菜单
# 继续；动作内部的回滚/状态正确性不变，严重错误仍在动作内中止
menu_action_failed() { echo "[警告] 上面的操作未完成，已返回菜单（状态如有回滚见上方提示）"; return 0; }

do_menu() {
  [[ -f "$ENV_FILE" ]] || { echo "[错误] 尚未安装，请先运行安装"; exit 1; }
  while true; do
    local st="未运行"
    systemctl is-active --quiet "$UNIT" 2>/dev/null && st="运行中"
    echo
    load_warp_env
    argo_load_state
    echo "======== sing-box-coexist v${SCRIPT_VERSION}（全功能版）========"
    echo " 状态：$st ｜ 核心：v$(cat "$SB_DIR/core.version" 2>/dev/null || echo 未知) ｜ WARP：$(warp_mode_desc) ｜ Argo：$(argo_mode_desc)"
    echo " DNS：$(dns_mode_desc)"
    echo " 1) 查看链接"
    echo " 2) 改域名（自己的域名，手动加记录）"
    echo " 3) 重启服务"
    echo " 4) WARP 出站（开关/模式）"
    echo " 5) Argo 隧道（开关/临时/固定）"
    echo " 6) 更换端口（全部端口重新随机）"
    echo " 7) 重置身份（UUID/密钥/密码/端口全换，旧链接失效）"
    echo " 8) 更新证书（自有域名先试真证书）"
    echo " 9) 更新核心"
    echo " 10) 更新脚本"
    echo " 11) 卸载"
    echo " 0) 退出（回车/20 秒无输入默认退出）"
    local c
    c=$(read_choice "请选择 [0-11]：")
    case "$c" in
      1) print_links || menu_action_failed ;;
      2)
        load_env_file
        do_change_domain || menu_action_failed
        ;;
      3) do_restart || menu_action_failed ;;
      4)
        load_env_file
        do_warp_menu || menu_action_failed
        ;;
      5) do_argo_menu || menu_action_failed ;;
      6)
        load_env_file
        state_backup || continue
        local used=" "
        PORT_REALITY=$(rand_port "$used"); used+=" $PORT_REALITY "
        PORT_VMESS=$(rand_port "$used"); used+=" $PORT_VMESS "
        PORT_HY2=$(rand_port "$used"); used+=" $PORT_HY2 "
        PORT_TUIC=$(rand_port "$used"); used+=" $PORT_TUIC "
        PORT_ANYTLS=$(rand_port "$used"); used+=" $PORT_ANYTLS "
        PORT_SS=$(rand_port "$used"); used+=" $PORT_SS "
        PORT_TROJAN=$(rand_port "$used"); used+=" $PORT_TROJAN "
        PORT_NAIVE=$(rand_port "$used"); used+=" $PORT_NAIVE "
        PORT_VTLS=$(pick_vtls_port "$used")
        save_env || { state_rollback; continue; }
        if apply_write_config; then
          open_firewall || true; restart_service || true; start_argo || true
          state_clear_backup
          argo_port_change_note
          print_links || menu_action_failed
        else
          menu_action_failed
        fi
        ;;
      7)
        local y
        y=$(read_choice "确认重置身份？UUID/密钥/密码与全部端口都会换新，旧链接将全部失效 [y/N]：")
        if [[ "$y" == "y" || "$y" == "Y" ]]; then
          load_env_file   # 先载入 TLS 域名等状态，save_env 时不把它们冲掉
          state_backup || continue
          gen_identity
          # gen_* 失败是 exit 1：放子 shell 里跑，失败回滚回菜单，
          # 不把整个菜单带走（证书文件落盘不受子 shell 影响）
          reg_tmp "$SB_DIR/hy2-key.pem.tmp.$$"; reg_tmp "$SB_DIR/hy2-cert.pem.tmp.$$"
          reg_tmp "$SB_DIR/private.key.tmp.$$"; reg_tmp "$SB_DIR/cert.pem.tmp.$$"
          if ! ( gen_hy2_cert && gen_certs ); then
            echo "[错误] 证书生成失败，已自动回滚到重置前的状态"
            state_rollback
            menu_action_failed
          elif apply_write_config; then
            # gen_identity 连端口一起重随机：新端口必须补防火墙放行，
            # 漏了就是服务在跑、外部连不进（云安全组仍需手动同步）
            open_firewall || true; restart_service || true; start_argo || true
            state_clear_backup
            argo_port_change_note
            print_links || menu_action_failed
          else
            menu_action_failed
          fi
        else
          echo "已取消"
        fi
        ;;
      8)
        load_env_file
        do_update_cert || menu_action_failed
        ;;
      9) if ( detect_arch ); then do_update_core || menu_action_failed; else menu_action_failed; fi ;;
      10) if do_update_script; then exec 9>&-; exec "$SB_DIR/sing-box-coexist.sh" menu; fi ;;
      11)
        local y2
        y2=$(read_choice "确认卸载 sing-box-coexist？[y/N]：")
        if [[ "$y2" == "y" || "$y2" == "Y" ]]; then if do_uninstall; then exit 0; else menu_action_failed; fi; else echo "已取消"; fi
        ;;
      0|"") echo "退出"; exit 0 ;;
      *) echo "无效选择：$c" ;;
    esac
  done
}

#----------------------------- 主流程 ------------------------------------------
main() {
  acquire_lock
  trap cleanup_tmp EXIT
  trap 'on_interrupt 130' INT
  trap 'on_interrupt 143' TERM
  if [[ "$ACTION" == "install" ]]; then
    prepare_sb_dir 1 || exit 1
  else
    prepare_sb_dir 0 || exit 1
  fi
  case "$ACTION" in
    install)
      detect_os
      detect_arch
      check_memory
      check_container
      install_deps
      ensure_github || true
      ensure_cron_running
      ensure_time_sync
      install_core
      load_or_gen_identity
      warp_install_setup
      argo_install_setup
      argo_align_off_after_install
      gen_hy2_cert
      gen_certs
      ensure_vtls_cert "${PROMPT_DOMAIN_SET:-0}"
      write_config
      open_firewall
      fix_selinux
      setup_service
      acme_verify_or_fallback || true
      start_argo
      vtls_local_check
      setup_shortcut
      print_links
      echo
      echo "[完成] sing-box-coexist 已就绪：链接见上"
      echo "管理菜单命令：sbc"
      [[ -n "${WARP_NOTE:-}" ]] && echo "$WARP_NOTE"
      [[ -n "${ARGO_NOTE:-}" ]] && echo "$ARGO_NOTE"
      [[ -n "${DOMAIN_ORANGE_NOTE:-}" ]] && echo "$DOMAIN_ORANGE_NOTE"
      if ! is_user_domain; then
        echo "备注：想用自己的域名，运行 sbc 选「改域名」即可，不用重装。"
      fi
      echo "备注：若链接连不上，先去云厂商控制台确认安全组已放行这九个端口——脚本只能开本机防火墙，管不了云厂商的安全组。"
      ;;
    uninstall) do_uninstall ;;
    update-core) detect_arch; do_update_core ;;
    update-script) do_update_script ;;
    links) print_links ;;
    change-argo) load_env_or_exit; do_argo_menu ;;
    restart) do_restart ;;
    warp-reroll)
      [[ -f "$ENV_FILE" ]] || { echo "[错误] 尚未安装，请先运行安装"; exit 1; }
      load_env_file
      warp_reroll
      ;;
    menu) do_menu ;;
    *) echo "用法：$0 [install|uninstall|update-core|update-script|links|restart|change-argo|warp-reroll|menu|version]"; exit 1 ;;
  esac
}

# 直接执行或经 curl 管道执行时跑主流程；被 source 加载时不跑（便于测试）
if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "$0" ]]; then
  main
fi
