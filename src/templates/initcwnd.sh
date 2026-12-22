#!/bin/sh
# 由 vkit 生成：给默认路由设置初始拥塞窗口 / 初始接收窗口（initcwnd / initrwnd）
# 用法：server-harden-initcwnd [窗口]；窗口为 0 时去掉设置（恢复内核默认 10）。开机或 networkd 重启由服务调用。
W=${1:-@@WIN@@}
# 开机或 systemd-networkd 重启时等接口路由落盘，避免刚设完就被异步覆盖（手动传参调用时不等）
if [ -z "${1:-}" ] && [ "$W" -gt 0 ]; then
  for _wo in /usr/lib/systemd/systemd-networkd-wait-online /lib/systemd/systemd-networkd-wait-online; do
    if [ -x "$_wo" ] && command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet systemd-networkd 2>/dev/null; then
      "$_wo" --any --quiet --timeout=10 2>/dev/null || true
      break
    fi
  done
fi
# 开机时网络可能还没拿到默认路由：最多等 30 秒
i=0
while [ -z "$(ip route show default 2>/dev/null)$(ip -6 route show default 2>/dev/null)" ] && [ $i -lt 30 ]; do
  sleep 1; i=$((i + 1))
done
for f in 4 6; do
  routes=$(ip -$f route show default 2>/dev/null)
  [ -n "$routes" ] || continue
  # 商家 DynamicV6 程序管理 IPv6 路由：默认路由带了 initcwnd 会被它当成冲突，地址同步全部失败；只设置时跳过，撤销照常
  if [ "$f" = 6 ] && [ "$W" -gt 0 ] && [ -e /etc/dynamicv6-next/guest.json ]; then
    echo "IPv6 路由由 DynamicV6 管理，跳过" >&2; continue
  fi
  # 多路径默认路由（nexthop 分多行）照原样改会丢掉路径，跳过
  case $routes in *nexthop*) echo "IPv$f 默认路由是多路径，跳过" >&2; continue ;; esac
  printf '%s\n' "$routes" | while read -r r; do
    # 路由通告（RA）学到的、用下一跳对象（nhid）的路由由内核管理：改不了原路由，只会多建一条不过期的，跳过
    case " $r " in *" proto ra "*|*" nhid "*) continue ;; esac
    # 去掉不能原样传回 ip route change 的字段
    r=$(printf '%s\n' "$r" | sed -E 's/ (initcwnd|initrwnd|expires) [^ ]+//g; :a; s/ (linkdown|dead|offload|trap|rt_offload|rt_trap)( |$)/\2/; ta')
    if [ "$W" -gt 0 ]; then
      # shellcheck disable=SC2086
      ip -$f route change $r initcwnd "$W" initrwnd "$W" || echo "IPv$f 默认路由设置失败：$r" >&2
    else
      # shellcheck disable=SC2086
      ip -$f route change $r || echo "IPv$f 默认路由还原失败：$r" >&2
    fi
  done
done
# 整形只接管普通队列。1616: 是 vkit 的 HTB 根，服务重复启动时保留现有队列。
rate=@@RATE@@
shape() {
  tree=$(tc qdisc show dev "$1") || return 1
  root=$(printf '%s\n' "$tree" | awk '$4=="root"{print $2, $3}')
  case "$root" in
    "htb 1616:") echo "$1 保留已有 HTB"; return 0 ;;
    "mq "*) if printf '%s\n' "$tree" | awk '$4=="parent" && $2 !~ /^(fq|fq_codel|pfifo_fast|ingress|clsact)$/ {bad=1} END{exit !bad}'; then
      echo "$1 保留自定义多队列，跳过整形"; return 0
    fi ;;
    "fq "*|"fq_codel "*|"pfifo_fast "*) ;;
    *) echo "$1 保留原队列，跳过整形"; return 0 ;;
  esac
  burst=$((rate * 250))
  [ "$burst" -ge 65536 ] || burst=65536
  tc qdisc replace dev "$1" root handle 1616: htb default 1 || return 1
  if tc class add dev "$1" parent 1616: classid 1616:1 htb rate "${rate}mbit" burst "$burst" cburst "$burst" quantum 1514 &&
     tc qdisc add dev "$1" parent 1616:1 fq; then
    echo "$1 出站 HTB + fq ${rate} Mbps"
  else
    tc qdisc del dev "$1" root
    return 1
  fi
}
rc=0
if [ "$W" -gt 0 ] && [ "$rate" -gt 0 ]; then
  devs=$({ ip -4 route show default; ip -6 route show default; } | awk '{for(i=1;i<NF;i++) if($i=="dev" && !seen[$(i+1)]++) print $(i+1)}')
  for dev in $devs; do
    shape "$dev" || rc=1
  done
fi
exit "$rc"
