# ---------- 30. Raydeck 主控与本机 Agent ----------
readonly RD_APP=/opt/raydeck
readonly RD_MARKER=$RD_APP/installed
readonly RD_BIN=$RD_APP/raydeck-controller
readonly RD_INSTALLER=$RD_APP/install-controller.sh
readonly RD_UNIT=raydeck.service
readonly RD_UPDATE_SOCKET=raydeck-update.socket
readonly RD_AGENT_UNIT=raydeck-agent.service
readonly RD_XRAY_UNIT=raydeck-xray.service
readonly RD_RELEASES=https://github.com/VauntlekV/raydeck/releases

rd_supported() {
  if ((IS_ALPINE)) || [[ $(uname -s) != Linux || ! $(uname -m) =~ ^(x86_64|aarch64)$ ]] || ! has_systemd; then
    err "Raydeck 仅支持使用 systemd 的 Linux amd64 / arm64"
    return 1
  fi
}
rd_installed() { [[ -f $RD_MARKER && -f $RD_BIN ]]; }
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

# 目录也必须可信，否则文件可被替换。测试副本与运行测试的用户同属一个 UID。
rd_safe() {
  local uid mode
  [[ ! -L $1 ]] && read -r uid mode < <(stat -c '%u %a' "$1") &&
    [[ $uid == "$EUID" ]] && (( (8#$mode & 022) == 0 ))
}
rd_header() {
  [[ $(head -n 10 "$1" | grep '^# RAYDECK_INSTALLER_VERSION=') == "# RAYDECK_INSTALLER_VERSION=$2" ]]
}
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
    [[ ${actual%% *} == "${digest,,}" ]] &&
    rd_header "$dest" "$tag" || { err "Raydeck 安装器下载或校验失败"; return 1; }
}

rd_menu() (
  local name tag tmp installer=$RD_INSTALLER
  for name in "${!RAYDECK_@}"; do unset "$name" || exit 1; done
  command -v python3 >/dev/null || pkg_install python3 || exit 1
  if ! { rd_installed && rd_safe "$RD_APP" && tag=$(rd_version) &&
         [[ -f $installer ]] && rd_safe "$installer" && rd_header "$installer" "$tag" &&
         grep -q '"menu"' "$installer"; }; then
    tag=$(rd_download latest/download/release.json | python3 -I -c '
import json,sys
print(json.load(sys.stdin)["version"])' 2>/dev/null) && rd_tag "$tag" ||
      { err "无法获取 Raydeck 最新版本"; exit 1; }
    umask 077
    tmp=$(mktemp -d) || exit 1
    installer=$tmp/install-controller.sh
    trap 'rm -f "$installer"; rmdir "$tmp"' EXIT
    rd_fetch_installer "$tag" "$installer" || exit 1
  fi
  sh "$installer" menu
)

raydeck_menu() {
  MENU_SUBLOOP=1
  rd_supported && rd_menu
}
