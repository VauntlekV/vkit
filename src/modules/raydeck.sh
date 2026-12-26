# ---------- 30. Raydeck 主控与本机 Agent ----------
readonly RD_APP=/opt/raydeck
readonly RD_DATA=/var/lib/raydeck
readonly RD_ENV=/etc/raydeck/env
readonly RD_MARKER=$RD_APP/installed
readonly RD_BIN=$RD_APP/raydeck-controller
readonly RD_INSTALLER=$RD_APP/install-controller.sh
readonly RD_UNIT=raydeck.service
readonly RD_UPDATE_SOCKET=raydeck-update.socket
readonly RD_AGENT_UNIT=raydeck-agent.service
readonly RD_XRAY_UNIT=raydeck-xray.service
readonly RD_LOCK=/run/raydeck-update.lock
readonly RD_RELEASES=https://github.com/VauntlekV/raydeck/releases

rd_supported() {
  if ((IS_ALPINE)) || [[ $(uname -s) != Linux || ! $(uname -m) =~ ^(x86_64|aarch64)$ ]] || ! has_systemd; then
    err "Raydeck 仅支持使用 systemd 的 Linux amd64 / arm64"
    return 1
  fi
}
rd_installed() { [[ -f $RD_MARKER && -f $RD_BIN ]]; }
rd_retained() { [[ -d $RD_DATA/local || -f $RD_ENV ]]; }
rd_unit_exists() { has_systemd && systemctl cat "$1" &>/dev/null; }
rd_agent_installed() { rd_unit_exists "$RD_AGENT_UNIT"; }
rd_tag() { [[ $1 =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; }
rd_version() {
  local tag
  [[ -f $RD_MARKER && ! -L $RD_MARKER ]] || return 1
  read -r _ tag _ <"$RD_MARKER" || [[ -n $tag ]] || return 1
  rd_tag "$tag" && echo "$tag"
}

rd_agent_status() {
  info "Raydeck Agent $(svc_state "$RD_AGENT_UNIT")"
  if rd_unit_exists "$RD_XRAY_UNIT"; then info "Raydeck Xray $(svc_state "$RD_XRAY_UNIT")"; fi
}
rd_local_status() {
  has_systemd || return 0
  if rd_installed; then
    info "Raydeck 主控 $(rd_version || echo 版本未知) $(svc_state "$RD_UNIT")"
    svc_active "$RD_UPDATE_SOCKET" || warn "Raydeck 更新 socket 未运行"
  fi
  if rd_agent_installed; then rd_agent_status; fi
}

rd_locked() (
  exec 9>>"$RD_LOCK" || exit 1
  flock -n 9 || { err "Raydeck 正在安装或更新，请稍后重试"; exit 1; }
  "$@"
)

# 目录也必须可信，否则文件可被替换。测试副本与运行测试的用户同属一个 UID。
rd_safe() {
  local uid mode
  [[ ! -L $1 ]] && read -r uid mode < <(stat -c '%u %a' "$1") &&
    [[ $uid == "$EUID" ]] && (( (8#$mode & 022) == 0 ))
}
rd_header() {
  [[ $(head -n 10 "$1" | grep '^# RAYDECK_INSTALLER_VERSION=') == "# RAYDECK_INSTALLER_VERSION=$2" ]]
}
rd_cached() {
  rd_tag "$1" && [[ -f $RD_INSTALLER ]] && rd_safe "$RD_APP" && rd_safe "$RD_INSTALLER" &&
    rd_header "$RD_INSTALLER" "$1"
}
rd_refresh() (
  local tmp
  rd_installed && [[ $(rd_version) == "$1" ]] && rd_safe "$RD_APP" ||
    { err "安装目录不安全或主控版本已变更"; exit 1; }
  tmp=$(mktemp "$RD_APP/.installer.XXXXXXXX") || exit 1
  trap 'rm -f "$tmp"' EXIT
  install -m 0755 "$2" "$tmp" && mv -fT "$tmp" "$RD_INSTALLER"
)
rd_download() {
  command -v curl >/dev/null || pkg_install curl ca-certificates >&2 || return 1
  curl -qfsSL --proto '=https' --proto-redir '=https' --max-time 90 --max-filesize 1048576 "$RD_RELEASES/$1"
}
rd_fetch_installer() {
  local tag=$1 dest=$2 digest actual
  rd_tag "$tag" || return 1
  rd_download "download/$tag/install-controller.sh" >"$dest" &&
    digest=$(rd_download "download/$tag/SHA256SUMS" | awk '
      $2 == "install-controller.sh" { n++; if (NF != 2) exit 1; print $1 }
      END { if (n != 1) exit 1 }') &&
    [[ $digest =~ ^[[:xdigit:]]{64}$ ]] && actual=$(sha256sum <"$dest") &&
    [[ ${actual%% *} == "${digest,,}" ]] || { err "Raydeck 安装器下载或 SHA-256 校验失败"; return 1; }
}

# 仅在明确选择操作后取脚本。回调复用同一份已校验脚本，锁只覆盖缓存写入。
rd_installer() (
  local tag=$1 tmp installer=$RD_INSTALLER current=''
  shift
  if rd_installed; then current=$(rd_version) || { err "主控版本无效"; exit 1; }; fi
  tag=${tag:-${current:-latest}}
  if [[ $tag == latest ]]; then
    command -v python3 >/dev/null || pkg_install python3 || exit 1
    tag=$(rd_download latest/download/release.json | python3 -I -c '
import json,re,sys
print(re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", json.load(sys.stdin)["version"]).group())' 2>/dev/null) ||
      { err "无法获取 Raydeck 最新版本"; exit 1; }
  fi
  rd_tag "$tag" || { err "版本格式应为 vX.Y.Z"; exit 1; }
  if [[ -n $current && $(printf '%s\n' "$current" "$tag" | sort -V | head -1) != "$current" ]]; then
    err "不支持降级主控"; exit 1
  fi
  if [[ $tag != "$current" ]] || ! rd_cached "$tag"; then
    umask 077
    tmp=$(mktemp -d) || exit 1
    installer=$tmp/install-controller.sh
    trap 'rm -f "$installer"; rmdir "$tmp"' EXIT
    rd_fetch_installer "$tag" "$installer" || exit 1
    # 旧版脚本没有固定版本标识，只在本次操作中使用。
    if grep -q '^# RAYDECK_INSTALLER_VERSION=' "$installer" && ! rd_header "$installer" "$tag"; then
      err "安装器版本不匹配"; exit 1
    fi
    if [[ $tag == "$current" ]] && rd_header "$installer" "$tag"; then
      rd_locked rd_refresh "$tag" "$installer" || exit 1
    fi
  fi
  "$@"
)
rd_run_installer() (
  local name
  for name in "${!RAYDECK_@}"; do unset "$name" || exit 1; done
  sh "$installer" "$@"
)
rd_unsupported() { err "当前版本不支持，请先升级 Raydeck 主控"; return 1; }
rd_write() {
  local -a args=("$1" --non-interactive)
  shift
  # 旧版只有 systemctl 的 --quiet，不能仅在全文查找。
  if grep -Eq '(^|[|[:space:]])--quiet([|)[:space:]]|$)|add_argument\("--quiet"|"json", "quiet"' "$installer"; then args+=(--quiet); fi
  rd_run_installer "${args[@]}" "$@" >/dev/null
}

# 状态只接收白名单字段，不把安装器的原始输出存入 shell。旧版只提供监听和模式。
rd_status() {
  local fields
  if grep -q -- '--json' "$installer"; then
    fields=$(rd_run_installer status --json | python3 -I -c '
import json, sys
s = json.load(sys.stdin)
for k in "adminListen publicListen agentMode agentListen publicOrigin publicOriginLocked agentOrigin monitorOrigin setupState".split():
    v = str(s.get(k, ""))
    if not v.isprintable() or "|" in v or any(x in v.lower() for x in ("/sub/", "/mihomo/", "/lookup/")): sys.exit(1)
    print(v, end="|")' 2>/dev/null) || { err "无法读取主控状态"; return 1; }
  else
    fields=$(rd_run_installer status | awk '/^(ADMIN_LISTEN|PUBLIC_LISTEN|AGENT_MODE|AGENT_LISTEN) / && $2 !~ /\// {s[$1]=$2}
      END {print s["ADMIN_LISTEN"] "|" s["PUBLIC_LISTEN"] "|" s["AGENT_MODE"] "|" s["AGENT_LISTEN"] "|"}') || return 1
  fi
  IFS='|' read -r rd_admin rd_public rd_mode rd_listen rd_sub rd_lock rd_agent rd_monitor rd_state <<<"$fields"
}
rd_listens() { info "管理监听 ${rd_admin:-未知}"; info "订阅监听 ${rd_public:-未知}"; }
rd_addresses() {
  local label=锁定状态未知
  case $rd_lock in True) label=已锁定 ;; False) label=未锁定 ;; esac
  info "订阅地址 ${rd_sub:-未设置或未知}  $label"
  info "Agent 地址 ${rd_agent:-未设置或未知}  ${rd_mode:-未知} ${rd_listen:-}"
  info "探针地址 ${rd_monitor:-未设置或未知}"
}
rd_tunnel() {
  local host port target=VPS p=${rd_admin##*:}
  [[ $rd_admin =~ ^127\.0\.0\.1:[0-9]{1,5}$ ]] || return 0
  read -r _ _ host port <<<"${SSH_CONNECTION:-}"
  if [[ $host =~ ^[0-9a-fA-F:.]+$ ]]; then
    target=$(python3 -I -c 'import ipaddress,sys; a=ipaddress.ip_address(sys.argv[1]); print(a if a.is_global and not a.is_multicast else "VPS")' "$host" 2>/dev/null) || target=VPS
  fi
  [[ $port =~ ^[0-9]{1,5}$ ]] || port=$(ssh_ports | head -1)
  [[ $port =~ ^[0-9]{1,5}$ ]] || port=22
  info "ssh -N -L 127.0.0.1:$p:$rd_admin -p $port root@$target"
  info "管理地址 http://127.0.0.1:$p"
}
rd_info() {
  rd_status || return 1
  rd_local_status
  info "更新 socket $(svc_state "$RD_UPDATE_SOCKET")"
  rd_listens
  rd_addresses
  case $rd_state in
    pending) info "首次绑定 待绑定，可从菜单 5 查看令牌" ;;
    expired) warn "首次绑定 令牌已过期" ;;
    initialized) info "已完成首次绑定" ;;
    missing) warn "首次绑定 令牌缺失" ;;
    *) warn "首次绑定状态未知" ;;
  esac
  rd_tunnel
}

rd_port() {
  ui_prompt REPLY "$1 [${2:-随机}]" || return 1
  if [[ -z $REPLY ]]; then
    case ${2:-随机} in 随机) REPLY=random ;; 沿用原值) ;; *) REPLY=$2 ;; esac
    return 0
  fi
  [[ $REPLY =~ ^[0-9]{1,5}$ ]] && ((10#$REPLY >= 1 && 10#$REPLY <= 65535)) ||
    { err "端口应为 1–65535"; return 1; }
}
rd_do_install() {
  rd_write install --version "$tag" "$@" || { err "主控安装失败"; return 1; }
  rd_info
}
rd_install() {
  local version current=latest value REPLY default=随机 sub=暂不设置 agent=暂不启用
  local -a args=()
  if rd_installed; then
    current=$(rd_version) || { err "主控版本无效"; return 1; }
    info "当前版本 $current，重装保留账号、配置和数据"
  elif rd_retained; then
    info "将沿用现有数据和配置"
    default=沿用原值 sub=沿用原值 agent=沿用原值
  fi
  ui_prompt version "版本 [$current]" || return 1
  version=${version:-$current}
  [[ $version == latest ]] || rd_tag "$version" || { err "版本格式应为 vX.Y.Z"; return 1; }
  if [[ $current == latest ]]; then
    rd_port 管理端口 "$default" || return 1
    [[ -z $REPLY ]] || args+=(--admin-port "$REPLY")
    rd_port 订阅端口 "$default" || return 1
    [[ -z $REPLY ]] || args+=(--public-port "$REPLY")
    ui_prompt value "订阅地址 [$sub]" || return 1
    [[ -z $value ]] || args+=(--public-origin "$value")
    ui_prompt value "Agent 地址 [$agent]" || return 1
    if [[ -n $value ]]; then
      rd_port 'Agent 端口' 18444 || return 1
      args+=(--agent-origin "$value" --agent-port "$REPLY")
    fi
    ui_prompt value "探针地址 [$sub]" || return 1
    [[ -z $value ]] || args+=(--monitor-origin "$value")
  fi
  confirm "确认安装 Raydeck $version？" || return 0
  rd_installer "$version" rd_do_install "${args[@]}"
}
rd_configure() {
  svc_active "$RD_UNIT" || warn "保存后将启动主控"
  rd_write configure "$@" || { err "主控配置失败"; return 1; }
  rd_status
}
rd_ports() {
  local choice opt REPLY
  rd_status || return 1
  rd_listens
  ui_item 1 管理端口
  ui_item 2 订阅端口
  [[ ${rd_mode:-disabled} == disabled ]] || ui_item 3 "Agent 端口 $rd_listen"
  ui_item 4 随机更换管理和订阅端口
  ui_prompt choice || return 1
  case $choice in
    1) opt=--admin-port ;;
    2) opt=--public-port ;;
    3) [[ ${rd_mode:-disabled} != disabled ]] || return 1
       [[ $rd_mode != direct ]] || warn "修改直连端口可能导致现有节点断连"
       opt=--agent-port ;;
    4) confirm "随机更换两个端口？" || return 0 ;;
    *) return 0 ;;
  esac
  if [[ $choice == 4 ]]; then rd_configure --admin-port random --public-port random || return 1
  else rd_port 新端口 && rd_configure "$opt" "$REPLY" || return 1; fi
  if [[ $choice == 1 || $choice == 4 ]]; then info "管理监听 $rd_admin"; rd_tunnel; fi
  if [[ $choice == 2 || $choice == 4 ]]; then warn "订阅监听 $rd_public，请更新反代上游"; fi
  if [[ $choice == 3 ]]; then
    info "Agent 监听 $rd_listen"
    case $rd_mode in direct) warn "请同步节点连接地址和防火墙规则" ;; websocket) info "公网入口保持不变" ;; esac
  fi
}
rd_origins() {
  local choice opt value action=锁定
  rd_status || return 1
  rd_addresses
  [[ $rd_lock != True ]] || action=解锁
  ui_item 1 修改订阅地址
  ui_item 2 "${action}订阅地址"
  ui_item 3 '修改 Agent 地址'
  ui_item 4 修改探针地址
  ui_prompt choice || return 1
  case $choice in
    1) opt=--public-origin ;;
    2) grep -q -- '--unlock-public-origin' "$installer" || { rd_unsupported; return 1; }
       if [[ $rd_lock == True ]]; then opt=--unlock-public-origin; else opt=--lock-public-origin; fi
       rd_configure "$opt" && rd_addresses; return ;;
    3) opt=--agent-origin; info "HTTPS 地址直连，末尾加 /agent 使用 WebSocket，输入 - 禁用" ;;
    4) opt=--monitor-origin ;;
    *) return 0 ;;
  esac
  ui_prompt value '新地址，输入 - 清空 [保持不变]' || return 1
  [[ -n $value ]] || return 0
  if [[ $value == - ]]; then
    [[ $choice != 1 || $rd_lock != True ]] || { err "请先解锁订阅地址"; return 1; }
    value=''
  fi
  rd_configure "$opt" "$value" && rd_addresses
}
rd_setup() {
  local choice
  [[ -t 0 && -t 1 ]] || { err "请在交互终端操作"; return 1; }
  grep -q 'show-setup-token' "$installer" || { rd_unsupported; return 1; }
  rd_status || return 1
  case $rd_state in
    initialized) info "已完成首次绑定"; return 0 ;;
    pending|expired|missing) ;;
    *) err "首次绑定状态未知"; return 1 ;;
  esac
  ui_item 1 查看令牌
  ui_item 2 重新签发
  ui_prompt choice || return 1
  case $choice in
    1) rd_run_installer show-setup-token ;;
    2) grep -q 'reset-setup-token' "$installer" || { rd_unsupported; return 1; }
       confirm "旧令牌立即失效，确认重新签发？" || return 0
       rd_run_installer reset-setup-token ;;
  esac
}
rd_proxy() {
  local choice
  ui_item 1 Caddy
  ui_item 2 Nginx
  ui_prompt choice || return 1
  case $choice in 1) rd_run_installer --print-caddy ;; 2) rd_run_installer --print-nginx ;; esac
}
rd_logs() {
  svc_logs "$1" 50 | awk 'tolower($0) ~ /\/(sub|mihomo|lookup)\/|token|authorization|invite/ {print "[敏感日志已隐藏]"; next} {print}'
}
rd_control() {
  rd_locked systemctl "$1" "$2" || { err "服务操作失败"; return 1; }
  ok "$2 $(svc_state "$2")"
}
rd_service() {
  local choice
  ui_item 1 启动
  ui_item 2 停止
  ui_item 3 重启
  ui_item 4 最近日志
  ui_prompt choice || return 1
  case $choice in
    1) rd_control start "$RD_UNIT" ;;
    2) rd_control stop "$RD_UNIT" ;;
    3) rd_control restart "$RD_UNIT" ;;
    4) rd_logs "$RD_UNIT" ;;
  esac
}
rd_agent_menu() {
  local choice
  rd_agent_installed || { info "请在面板生成一次性安装命令，在目标机执行"; return 0; }
  rd_agent_status
  ui_item 1 查看状态
  ui_item 2 '重启 Agent'
  ui_item 3 'Agent 日志'
  ui_item 4 'Xray 日志'
  ui_prompt choice || return 1
  case $choice in
    1) rd_agent_status ;;
    2) systemctl restart "$RD_AGENT_UNIT" || { err "服务操作失败"; return 1; }
       ok "$RD_AGENT_UNIT $(svc_state "$RD_AGENT_UNIT")" ;;
    3) rd_logs "$RD_AGENT_UNIT" ;;
    4) rd_logs "$RD_XRAY_UNIT" ;;
  esac
}
rd_uninstall() {
  local choice answer
  rd_installed && ui_item 1 卸载程序，保留数据
  ui_item 2 彻底清理
  ui_prompt choice || return 1
  case $choice in
    1) rd_installed && confirm "确认卸载主控并保留数据？" || return 0
       rd_installer '' rd_run_installer uninstall ;;
    2) warn "永久删除账号、数据库、配置和 Agent CA"
       IFS= read -rp '输入 PURGE 确认: ' answer || return 1
       [[ $answer == PURGE ]] || return 0
       rd_installer '' rd_run_installer uninstall --purge ;;
  esac
}
raydeck_menu() {
  rd_supported || return 1
  local choice installer=$RD_INSTALLER
  MENU_SUBLOOP=1
  while true; do
    title Raydeck
    rd_local_status
    if rd_installed; then
      if rd_cached "$(rd_version)" && grep -q -- '--json' "$installer" && rd_status; then rd_listens; fi
      ui_item 1 '安装 / 重装主控'
      ui_item 2 修改监听端口
      ui_item 3 地址与接入配置
      ui_item 4 查看接入信息
      ui_item 5 首次绑定令牌
      ui_item 6 反代配置
      ui_item 7 主控服务
    else
      rd_retained && info "已卸载，数据保留"
      ui_item 1 安装主控
    fi
    ui_item 8 '本机 Agent'
    if rd_installed || rd_retained; then ui_item 9 卸载主控; fi
    ui_item 0 返回
    ui_prompt choice || return 0
    case $choice in
      0|'') return 0 ;;
      1) rd_install ;;
      8) rd_agent_menu ;;
      9) if rd_installed || rd_retained; then rd_uninstall; fi ;;
      [2-7])
        rd_installed || { warn "请先安装主控"; continue; }
        case $choice in
          2) rd_installer '' rd_ports ;;
          3) rd_installer '' rd_origins ;;
          4) rd_installer '' rd_info ;;
          5) rd_installer '' rd_setup ;;
          6) rd_installer '' rd_proxy ;;
          7) rd_service ;;
        esac ;;
      *) continue ;;
    esac
    pause
  done
}
