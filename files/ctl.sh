#!/system/bin/sh
# Cloudflare Tunnel 控制脚本（root 执行，WebUI 调用）
MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd)
DATA_DIR=/data/adb/cloudflared
RUN_DIR="$DATA_DIR/.run"
RESOLV="$DATA_DIR/resolv.conf"
TUNNEL_DIR="$DATA_DIR/tunnels"
BIN="$MODDIR/bin/cloudflared-android"
ENV_FILE="$DATA_DIR/cloudflared.env"
LOG_FILE="$DATA_DIR/cloudflared.log"
CERT="$DATA_DIR/cert.pem"
CTL="$MODDIR/files/ctl.sh"
DNS_PROBE_NAME=region1.v2.argotunnel.com

mkdir -p "$DATA_DIR" "$RUN_DIR" "$TUNNEL_DIR" "$RUN_DIR/home"
chmod 700 "$DATA_DIR" "$RUN_DIR" 2>/dev/null

# 从 WebUI(ksu.exec) 启动会继承 KSU 管理器的应用 cgroup，
# 管理器切后台被系统冻结时会把隧道进程一起冻住（进程还活着但完全停摆，表现为 502/1033）。
# 把自己移回根 cgroup，后续 fork 的守护脚本/cloudflared 全部继承。
echo $$ > /sys/fs/cgroup/cgroup.procs 2>/dev/null

# 非 arm64 架构用 linux 目标编译（Go 的 android/arm 等强制 cgo），
# 证书目录用 SSL_CERT_DIR 指过去，与 android 目标的默认路径一致。
if [ -d /system/etc/security/cacerts ]; then
  export SSL_CERT_DIR="/system/etc/security/cacerts:/data/misc/keychain/certs-added"
fi

if [ ! -f "$ENV_FILE" ]; then
  printf 'MODE=token\nCURRENT=\nPROTOCOL=http2\nDNS_MODE=auto\nDNS1=\nDNS2=\n' > "$ENV_FILE"
fi
. "$ENV_FILE" 2>/dev/null
PROTO=http2   # 固定 HTTP/2（QUIC 在部分网络下会被 NAT 掐断导致 1033）
DNS_MODE=${DNS_MODE:-auto}

json_ok() { printf '{"ok":true%s}\n' "$*"; }
json_err() { printf '{"ok":false,"msg":"%s"}\n' "$1"; }

# ---------- 工具：优先用 root 管理器自带的 busybox nc（比 toybox 快 2~3 倍，且支持 -z） ----------
pick_nc() {
  for b in /data/adb/ksu/bin/busybox /data/adb/magisk/busybox /data/adb/ap/bin/busybox; do
    [ -x "$b" ] || continue
    if "$b" --list 2>/dev/null | grep -qx nc; then echo "$b nc"; return 0; fi
  done
  echo nc
}

# ---------- 互斥锁：防止 WebUI 连点导致多个 restart 并发打架 ----------
LOCK="$RUN_DIR/.ctl.lock"

# 取某 pid 的启动时刻（/proc/<pid>/stat 第 22 字段）。取不到输出空。
# 用途：PID 会被系统复用，只靠 kill -0 判断会把「别人家的进程」当成锁持有者，
# 导致锁永远不释放、start/stop 一直返回「操作进行中」。
pid_start() {
  [ -r "/proc/$1/stat" ] || return 0
  sed 's/.*) //' "/proc/$1/stat" 2>/dev/null | awk '{print $20}'
}

acquire_lock() {
  i=0
  while [ $i -lt 60 ]; do
    if mkdir "$LOCK" 2>/dev/null; then
      echo $$ > "$LOCK/pid"
      pid_start $$ > "$LOCK/start" 2>/dev/null
      trap 'release_lock' EXIT INT TERM
      return 0
    fi
    # 判断锁是否已失效：持有者死了 / PID 被复用 / 旧锁超过 10 分钟
    LP=$(sed -n '1p' "$LOCK/pid" 2>/dev/null)
    LS=$(sed -n '1p' "$LOCK/start" 2>/dev/null)
    stale=0
    if [ -z "$LP" ] || ! kill -0 "$LP" 2>/dev/null; then
      stale=1
    elif [ -n "$LS" ]; then
      # 有启动时刻就比对：PID 被复用后 starttime 必然不同
      [ "$LS" = "$(pid_start "$LP")" ] || stale=1
    else
      # 旧版本留下的锁没有 start 文件，超过 10 分钟按残留处理
      lt=$(stat -c %Y "$LOCK" 2>/dev/null)
      [ -n "$lt" ] && [ $(( $(date +%s) - lt )) -gt 600 ] && stale=1
    fi
    if [ "$stale" = 1 ]; then
      rm -rf "$LOCK" 2>/dev/null
      continue
    fi
    i=$((i + 1))
    sleep 0.5
  done
  return 1
}
release_lock() {
  [ -f "$LOCK/pid" ] && [ "$(cat "$LOCK/pid" 2>/dev/null)" = "$$" ] && rm -rf "$LOCK" 2>/dev/null
}


save_env() {
  {
    echo "MODE=$MODE"
    echo "CURRENT=${CURRENT:-}"
    echo "PROTOCOL=http2"
    echo "DNS_MODE=$DNS_MODE"
    echo "DNS1=${DNS1:-}"
    echo "DNS2=${DNS2:-}"
  } > "$ENV_FILE"
}

# ---------- DNS ----------
# 候选：名字|明文nameserver|测速URL
dns_candidates() {
  cat <<CAND
ali|223.5.5.5|http://223.5.5.5/resolve?name=$DNS_PROBE_NAME\&type=A
ali2|223.6.6.6|http://223.6.6.6/resolve?name=$DNS_PROBE_NAME\&type=A
tencent|119.29.29.29|https://doh.pub/dns-query?name=$DNS_PROBE_NAME\&type=A
tencent2|182.254.116.116|https://dns.tencent.com/dns-query?name=$DNS_PROBE_NAME\&type=A
google|8.8.8.8|https://dns.google/resolve?name=$DNS_PROBE_NAME\&type=A
google2|8.8.4.4|https://dns.google/resolve?name=$DNS_PROBE_NAME\&type=A
cf|1.1.1.1|https://cloudflare-dns.com/dns-query?name=$DNS_PROBE_NAME\&type=A
cf2|1.0.0.1|https://cloudflare-dns.com/dns-query?name=$DNS_PROBE_NAME\&type=A
CAND
}

dns_measure() {
  url=$1
  r=$(curl -skS -m 2 -H 'accept: application/dns-json' -o /dev/null -w '%{http_code} %{time_total}' "$url" 2>/dev/null)
  code=$(echo "$r" | awk '{print $1}')
  t=$(echo "$r" | awk '{print $2}')
  if [ "$code" = "200" ] && [ -n "$t" ]; then
    awk -v t="$t" 'BEGIN{printf "%d", t*1000}'
  else
    echo 99999
  fi
}

# 自动挑最快的两个可用 nameserver，写全局 DNS_BEST
dns_pick() {
  tmp="$RUN_DIR/dns-probe.txt"
  : > "$tmp"
  dns_candidates | while IFS='|' read -r nm ip url; do
    (
      ms=$(dns_measure "$url")
      printf '%s %s %s\n' "$ms" "$ip" "$nm" >> "$tmp"
    ) &
  done
  wait
  sort -n "$tmp" | head -2 | awk '{print $2}' > "$RUN_DIR/dns-best.txt"
}

gen_resolv() {
  ns1=""; ns2=""
  case "$DNS_MODE" in
    auto)
      dns_pick
      ns1=$(sed -n '1p' "$RUN_DIR/dns-best.txt" 2>/dev/null)
      ns2=$(sed -n '2p' "$RUN_DIR/dns-best.txt" 2>/dev/null)
      [ -z "$ns1" ] && ns1=223.5.5.5
      [ -z "$ns2" ] && ns2=119.29.29.29
      ;;
    ali)    ns1=223.5.5.5;       ns2=223.6.6.6 ;;
    tencent) ns1=119.29.29.29;   ns2=182.254.116.116 ;;
    google) ns1=8.8.8.8;         ns2=8.8.4.4 ;;
    cf)     ns1=1.1.1.1;         ns2=1.0.0.1 ;;
    custom) ns1=${DNS1:-223.5.5.5}; ns2=${DNS2:-119.29.29.29} ;;
    *)      ns1=223.5.5.5;       ns2=119.29.29.29 ;;
  esac
  {
    echo "nameserver $ns1"
    [ -n "$ns2" ] && echo "nameserver $ns2"
  } > "$RESOLV"
}

do_dns_probe() {
  d="$RUN_DIR/dns-probe-$$"
  mkdir -p "$d"
  dns_candidates | while IFS='|' read -r nm ip url; do
    (
      ms=$(dns_measure "$url")
      printf '{"name":"%s","ip":"%s","ms":%s,"ok":%s,"mode":"%s"}\n' \
        "$nm" "$ip" "$ms" "$([ "$ms" -lt 99999 ] && echo true || echo false)" "$DNS_MODE" > "$d/$nm"
    ) &
  done
  wait
  printf '['
  first=1
  for f in "$d"/*; do
    [ -f "$f" ] || continue
    [ $first -eq 0 ] && printf ','
    first=0
    cat "$f"
  done
  printf ']\n'
  rm -rf "$d"
}

do_set_dns() {
  m=$1
  case "$m" in auto|ali|tencent|google|cf|custom) ;; *) json_err "未知 DNS 模式"; return 1;; esac
  DNS_MODE=$m
  [ -n "$2" ] && DNS1=$2
  [ -n "$3" ] && DNS2=$3
  save_env
  gen_resolv
  json_ok ",\"dnsMode\":\"$DNS_MODE\""
}

rotate_log() {
  if [ -f "$LOG_FILE" ]; then
    sz=$(wc -c < "$LOG_FILE" 2>/dev/null || echo 0)
    [ "$sz" -gt 1048576 ] && mv -f "$LOG_FILE" "$LOG_FILE.1"
  fi
}

# 读某 pid 的命令行（空格分隔）。PID 会被系统复用，kill -0 成功不代表
# 它还是我们的进程，必须再比对命令行。
pid_cmdline() {
  [ -r "/proc/$1/cmdline" ] || return 1
  tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null
}

pid_of() {
  f="$RUN_DIR/$1.pid"
  if [ -f "$f" ]; then
    p=$(cat "$f" 2>/dev/null)
    if [ -n "$p" ] && kill -0 "$p" 2>/dev/null \
       && pid_cmdline "$p" | grep -q "run-$1.sh"; then
      echo "$p"
      return 0
    fi
    rm -f "$f"
  fi
  return 1
}

hosts_of() {
  yml="$TUNNEL_DIR/$1.yml"
  [ -f "$yml" ] || return 1
  grep -E '^[[:space:]]*-[[:space:]]*hostname:' "$yml" 2>/dev/null | sed 's/.*hostname:[[:space:]]*//' | tr '\n' ' '
}

uuid_of() {
  yml="$TUNNEL_DIR/$1.yml"
  [ -f "$yml" ] || return 1
  grep -E '^tunnel:' "$yml" | head -1 | sed 's/^tunnel:[[:space:]]*//'
}

# 解析目标：支持 "192.168.1.5:5000" / "5000" / "localhost:8080"
# 输出 host port 到 stdout（两行）
parse_target() {
  t=$1
  case "$t" in
    *:*)
      th=${t%:*}; tp=${t##*:}
      ;;
    *)
      th=127.0.0.1; tp=$t
      ;;
  esac
  [ -z "$th" ] && th=127.0.0.1
  [ -z "$tp" ] && tp=5244
  printf '%s\n%s\n' "$th" "$tp"
}

# 从 yml 读 host 与 port
target_of() {
  yml="$TUNNEL_DIR/$1.yml"
  [ -f "$yml" ] || return 1
  # 带 hostname 时 service 是缩进行，catch-all 时是 "- service:"，两种都要匹配
  svc=$(grep -E '^[[:space:]]*(-[[:space:]]*)?service:[[:space:]]*http://' "$yml" 2>/dev/null | head -1 | sed 's|.*service:[[:space:]]*http://||' | tr -d ' \r')
  [ -z "$svc" ] && return 1
  printf '%s\n' "$svc"
}

port_of() {
  target_of "$1" 2>/dev/null | sed 's/.*://'
}

host_of() {
  target_of "$1" 2>/dev/null | sed 's/:.*//'
}

# 源站 Host 头（可选）：存在 tunnels/<name>.hosthdr 时，write_yml 会写进 originRequest
hdr_of() {
  f="$TUNNEL_DIR/$1.hosthdr"
  [ -f "$f" ] && head -1 "$f"
  return 0
}

write_yml() {
  name=$1; uuid=$2; target=$3
  shift 3
  tp=$(parse_target "$target" | sed -n '1p')
  tport=$(parse_target "$target" | sed -n '2p')
  yml="$TUNNEL_DIR/$name.yml"
  {
    echo "tunnel: $uuid"
    echo "credentials-file: $TUNNEL_DIR/$name.json"
    echo "ingress:"
    if [ $# -eq 0 ]; then
      # 没有域名：直接转发到目标（catch-all）
      echo "  - service: http://$tp:$tport"
    else
      yh=$(hdr_of "$name")
      for h in "$@"; do
        echo "  - hostname: $h"
        echo "    service: http://$tp:$tport"
        if [ -n "$yh" ]; then
          echo "    originRequest:"
          echo "      httpHostHeader: $yh"
        fi
      done
      echo "  - service: http_status:404"
    fi
  } > "$yml"
  chmod 600 "$yml"
}

# ---------- 局域网扫描 ----------
# 探测本机所在的局域网网段，输出前三段（如 192.168.31），失败输出空。
# 规则：
#   1. 只要掩码 <= /24 的地址（VPN 常见 /32、/30 会被自然排除）
#   2. 排除回环 127.x 和链路本地 169.254.x
#   3. 虚拟网卡(tun/ppp/wg/vgate/rmnet/ccmni 等) 直接跳过；
#      WiFi 类接口(wlan/ap/swlan/wifi/wlp) 优先于普通接口(eth0/br0)
# 这样装了代理/VPN 的手机也不会误扫到 172.30.x 或 198.18.x。
lan_prefix() {
  ip -4 -o addr show 2>/dev/null | awk '
    $3 == "inet" {
      ifc = $2
      split($4, a, "/")
      ipa = a[1]; plen = a[2] + 0
      if (plen > 24) next
      n = split(ipa, o, ".")
      if (n != 4) next
      if (o[1] == "127") next
      if (o[1] == "169" && o[2] == "254") next
      # 虚拟网卡（VPN / 蜂窝）直接跳过，扫了也没意义
      if (ifc ~ /^(tun|ppp|wg|vgate|rmnet|ccmni|dummy|sit|ip6tnl)/) next
      score = 2
      if (ifc ~ /^(wlan|ap|swlan|wifi|wlp)/) score = 3
      if (score > best) { best = score; out = o[1]"."o[2]"."o[3] }
    }
    END { if (out != "") print out }
  '
}

do_scan_lan() {
  pfx=$(lan_prefix)
  if [ -z "$pfx" ]; then json_err "未识别到局域网网段：请确认已连接 WiFi，或直接手填 IP:端口"; return 1; fi
  tmp="$RUN_DIR/scan-$$.txt"
  : > "$tmp"
  i=1
  while [ $i -le 254 ]; do
    end=$((i + 31)); [ $end -gt 254 ] && end=254
    j=$i
    while [ $j -le $end ]; do
      ( ping -c1 -W1 "$pfx.$j" >/dev/null 2>&1 && echo "$pfx.$j" >> "$tmp" ) &
      j=$((j + 1))
    done
    wait
    i=$((end + 1))
  done
  printf '{"ok":true,"subnet":"%s.0/24","hosts":[' "$pfx"
  first=1
  sort -t. -k4 -n "$tmp" 2>/dev/null | while IFS= read -r ip; do
    [ -z "$ip" ] && continue
    [ $first -eq 0 ] && printf ','
    first=0
    printf '"%s"' "$ip"
  done
  printf ']}\n'
  rm -f "$tmp"
}

# 常用端口表：端口|服务名
port_table() {
  cat <<PT
21|FTP
22|SSH
23|Telnet
53|DNS
80|HTTP
81|HTTP
88|Kerberos
110|POP3
135|RPC
139|NetBIOS
143|IMAP
389|LDAP
443|HTTPS
445|SMB
465|SMTPS
587|SMTP
631|IPP打印
873|Rsync
993|IMAPS
995|POP3S
1080|SOCKS
1433|SQLServer
1521|Oracle
1883|MQTT
2049|NFS
2181|ZooKeeper
2375|Docker
2376|Docker TLS
3000|Grafana/Node
3128|Squid
3306|MySQL
3389|RDP
5000|HTTP/DSM
5001|HTTPS/DSM
5060|SIP
5432|PostgreSQL
5555|ADB
5601|Kibana
5672|RabbitMQ
5900|VNC
5985|WinRM
6379|Redis
6443|K8s API
7000|HTTP
7687|Neo4j
8000|HTTP
8006|Proxmox
8080|HTTP
8081|HTTP
8086|InfluxDB
8096|Jellyfin
8123|HomeAssistant
8443|HTTPS
8888|HTTP
8929|GitLab
9000|HTTP/MinIO
9090|Prometheus
9091|Transmission
9200|Elasticsearch
9876|HTTP
10000|Webmin
11211|Memcached
15672|RabbitMQ UI
25565|Minecraft
27017|MongoDB
32400|Plex
51820|WireGuard
PT
}

do_scan_port() {
  ip=$1
  case "$ip" in *[!0-9.]*|"") json_err "IP 不合法"; return 1;; esac
  tmp="$RUN_DIR/port-$$.txt"
  : > "$tmp"
  NCBIN=$(pick_nc)
  # 只扫常用端口（约 60 个），并发 60，单次 1 秒超时。
  # 端口列表先落文件再用 while 读：后台任务挂在主 shell 下，wait 才能等全。
  plist="$RUN_DIR/plist-$$.txt"
  port_table | cut -d'|' -f1 > "$plist"
  while IFS= read -r p; do
    ( $NCBIN -z -w1 "$ip" "$p" >/dev/null 2>&1 && echo "$p" >> "$tmp" ) &
  done < "$plist"
  wait
  rm -f "$plist"
  printf '{"ok":true,"ip":"%s","ports":[' "$ip"
  first=1
  for p in $(sort -n "$tmp" 2>/dev/null); do
    [ -z "$p" ] && continue
    svc=$(port_table | awk -F'|' -v p="$p" '$1==p{print $2; exit}')
    [ $first -eq 0 ] && printf ','
    first=0
    printf '{"port":%s,"service":"%s"}' "$p" "${svc:-未知}"
  done
  printf ']}\n'
  rm -f "$tmp"
}

kill_group() {
  p=$1
  [ -z "$p" ] && return 0
  kill -TERM -"$p" 2>/dev/null || kill -TERM "$p" 2>/dev/null
  # 等进程组真正消失：cloudflared graceful shutdown 期间还会重连，必须等它彻底退出
  i=0
  while [ $i -lt 25 ]; do
    kill -0 "$p" 2>/dev/null || break
    i=$((i + 1))
    sleep 0.2
  done
  kill -KILL -"$p" 2>/dev/null || kill -KILL "$p" 2>/dev/null
  sleep 1
}

# 守护循环：前台跑 cloudflared，退出即重启，不用 wait/kill -0 轮询（避免假死）
make_runner() {
  target=$1     # yml 路径或 token 模式标记
  name=$2
  # 每隧道独立 metrics 端口（按名字 hash 固定，避免冲突）
  MPORT=$((39000 + $(echo -n "$name" | cksum | awk '{print $1}') % 1000))
  if [ "$target" = "__TOKEN__" ]; then
    CMD="'$BIN' tunnel --protocol http2 --metrics 127.0.0.1:$MPORT --no-autoupdate run"
  else
    CMD="'$BIN' tunnel --origincert '$CERT' --config '$target' --protocol http2 --metrics 127.0.0.1:$MPORT --no-autoupdate run"
  fi
  cat > "$RUN_DIR/run-$name.sh" <<RUNEOF
#!/system/bin/sh
# 守护脚本：cloudflared 后台跑 + 独立看门狗（解决卡死不退出的假死）
echo \$\$ > "$RUN_DIR/$name.pid"
# 防系统冻结：移出 KSU 管理器应用 cgroup（WebUI 启动会继承它）
echo \$\$ > /sys/fs/cgroup/cgroup.procs 2>/dev/null
MPORT=$MPORT
LOG=$LOG_FILE

start_cf() {
  # auto DNS：每次启动前重新探测
  . "$ENV_FILE" 2>/dev/null
  if [ "\${DNS_MODE:-auto}" = "auto" ]; then
    "$CTL" dns-refresh >/dev/null 2>&1
  fi
  setsid $CMD >>"\$LOG" 2>&1 &
  CF_PID=\$!
  echo "\$CF_PID" > "$RUN_DIR/$name.cf.pid"
  echo "[\$(date '+%F %T')] [$name] cloudflared 启动 pid=\$CF_PID" >>"\$LOG"
}

kill_cf() {
  [ -n "\$CF_PID" ] || return 0
  # setsid 后 cloudflared 是独立进程组组长，-$CF_PID 只杀它，不会波及守护脚本
  kill -KILL -"\$CF_PID" 2>/dev/null || kill -KILL "\$CF_PID" 2>/dev/null
  rm -f "$RUN_DIR/$name.cf.pid"
  CF_PID=""
}

STOP_FLAG="$RUN_DIR/stop-$name"
rm -f "\$STOP_FLAG"
start_cf
FAIL=0
while true; do
  sleep 20
  # 用户手动停止：守护脚本主动退出，不再拉起
  if [ -f "\$STOP_FLAG" ]; then
    echo "[\$(date '+%F %T')] [$name] 收到停止信号，守护退出" >>"\$LOG"
    kill_cf
    exit 0
  fi
  # 1) 进程死了 -> 重启
  if ! kill -0 "\$CF_PID" 2>/dev/null; then
    echo "[\$(date '+%F %T')] [$name] 进程已退出，重启" >>"\$LOG"
    FAIL=0
    sleep 2
    start_cf
    continue
  fi
  # 2) 活着但假死：只认 metrics 健康检查（空闲隧道不写日志是正常的，不能用日志判断）
  HEALTHY=1
  curl -sf --noproxy '*' -m 5 "http://127.0.0.1:\$MPORT/ready" >/dev/null 2>&1 || HEALTHY=0
  if [ "\$HEALTHY" = "0" ]; then
    FAIL=\$((FAIL + 1))
  else
    FAIL=0
  fi
  # 连续 4 次（约 80 秒）健康检查失败才重启，避免重启循环
  if [ "\$FAIL" -ge 4 ]; then
    echo "[\$(date '+%F %T')] [$name] 健康检查连续 \$FAIL 次失败，强制重启" >>"\$LOG"
    FAIL=0
    kill_cf
    sleep 2
    start_cf
  fi
done
RUNEOF
  chmod 700 "$RUN_DIR/run-$name.sh"
}

start_one() {
  name=$1
  yml="$TUNNEL_DIR/$name.yml"
  [ -f "$yml" ] || { json_err "隧道不存在: $name"; return 1; }
  rm -f "$RUN_DIR/stop-$name"
  pid_of "$name" >/dev/null && { json_ok ",\"pid\":$(pid_of $name)"; return 0; }
  # 守护脚本不在，但可能残留孤儿 cloudflared（守护被杀/开机前的旧进程），先清掉
  for q in $(pgrep -f "cloudflared.*tunnels/$name.yml" 2>/dev/null); do
    kill -KILL "$q" 2>/dev/null
  done
  rm -f "$RUN_DIR/$name.cf.pid"
  make_runner "$yml" "$name"
  setsid "$RUN_DIR/run-$name.sh" > /dev/null 2>&1 < /dev/null &
  sleep 1
  p=$(pid_of "$name" 2>/dev/null)
  if [ -n "$p" ]; then json_ok ",\"pid\":$p"; else json_err "启动失败"; fi
}

stop_one() {
  name=$1
  # 先杀守护脚本，防止它把 cloudflared 再拉起来
  p=$(pid_of "$name" 2>/dev/null)
  [ -n "$p" ] && kill -KILL "$p" 2>/dev/null
  # cloudflared 用 setsid 启动，是独立进程组，按记录的 pid 杀
  cf=""
  [ -f "$RUN_DIR/$name.cf.pid" ] && cf=$(cat "$RUN_DIR/$name.cf.pid" 2>/dev/null)
  if [ -n "$cf" ] && kill -0 "$cf" 2>/dev/null \
     && pid_cmdline "$cf" | grep -q "tunnels/$name.yml"; then
    kill -KILL -"$cf" 2>/dev/null || kill -KILL "$cf" 2>/dev/null
  fi
  # 兜底：按隧道配置文件精确匹配残留进程
  for q in $(pgrep -f "cloudflared.*tunnels/$name.yml" 2>/dev/null); do
    kill -KILL "$q" 2>/dev/null
  done
  rm -f "$RUN_DIR/$name.pid" "$RUN_DIR/$name.cf.pid"
  sleep 1
  json_ok ""
}

do_start() {
  gen_resolv
  rotate_log
  case "$MODE" in
    token)
      if [ ! -s "$DATA_DIR/token.txt" ]; then
        json_err "token 为空，请先在 WebUI 保存 token"
        return 1
      fi
      export TUNNEL_TOKEN=$(cat "$DATA_DIR/token.txt")
      make_runner "__TOKEN__" token
      setsid "$RUN_DIR/run-token.sh" > /dev/null 2>&1 < /dev/null &
      sleep 2
      p=$(pid_of token 2>/dev/null)
      if [ -n "$p" ]; then json_ok ",\"pid\":$p"; else json_err "启动失败，请查看日志"; fi
      ;;
    cert|config)
      started=0
      for f in "$TUNNEL_DIR"/*.yml; do
        [ -f "$f" ] || continue
        name=$(basename "$f" .yml)
        start_one "$name" >/dev/null 2>&1
        started=$((started + 1))
      done
      if [ "$started" -eq 0 ]; then json_err "没有隧道，请先创建"; else json_ok ",\"started\":$started"; fi
      ;;
    *) json_err "未知模式: $MODE" ;;
  esac
}

do_stop() {
  # 0) 先给每个隧道写停止标志，让守护脚本自己退出（否则它会立刻把刚杀掉的进程拉起来）
  #    *.pid 会同时匹配 <名>.pid 和 <名>.cf.pid，后者要跳过，
  #    否则会写出守护脚本不认识的 stop-<名>.cf 标记并一直残留
  for f in "$RUN_DIR"/*.pid; do
    [ -f "$f" ] || continue
    case "$f" in *.cf.pid) continue;; esac
    nm=$(basename "$f" .pid)
    : > "$RUN_DIR/stop-$nm"
  done
  # 顺手清掉旧版本遗留的 stop-<名>.cf 标记
  rm -f "$RUN_DIR"/stop-*.cf 2>/dev/null
  sleep 1
  # 1) 再杀掉所有本模块的 cloudflared（setsid 独立进程组，只杀守护脚本会留孤儿）
  pkill -KILL -f "$BIN tunnel" 2>/dev/null
  # 2) 再杀守护脚本（跳过 .cf.pid，那是 cloudflared 的 pid，不是守护脚本）
  for f in "$RUN_DIR"/*.pid; do
    [ -f "$f" ] || continue
    case "$f" in *.cf.pid) continue;; esac
    p=$(cat "$f" 2>/dev/null)
    [ -z "$p" ] && continue
    kill -KILL -"$p" 2>/dev/null || kill -KILL "$p" 2>/dev/null
    i=0
    while [ $i -lt 15 ]; do
      kill -0 "$p" 2>/dev/null || break
      i=$((i + 1))
      sleep 0.2
    done
  done
  rm -f "$RUN_DIR"/*.pid
  # 3) 兜底：确认没有任何残留
  i=0
  while [ $i -lt 10 ]; do
    pgrep -f "$BIN tunnel" >/dev/null 2>&1 || break
    pkill -KILL -f "$BIN tunnel" 2>/dev/null
    i=$((i + 1))
    sleep 0.2
  done
  sleep 1
  json_ok ""
}

do_status() {
  running=false; total=0
  for f in "$RUN_DIR"/*.pid; do
    [ -f "$f" ] || continue
    p=$(cat "$f" 2>/dev/null)
    if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then running=true; fi
    total=$((total + 1))
  done
  ver=$(cat "$RUN_DIR/version.txt" 2>/dev/null)
  if [ -z "$ver" ]; then
    ver=$("$BIN" --version 2>/dev/null | awk '{print $3}')
    [ -n "$ver" ] && echo "$ver" > "$RUN_DIR/version.txt"
  fi
  [ -z "$ver" ] && ver=unknown
  [ -s "$CERT" ] && has_cert=true || has_cert=false
  [ -s "$DATA_DIR/token.txt" ] && has_token=true || has_token=false
  zname=$(sed -n '2p' "$DATA_DIR/zone.txt" 2>/dev/null)
  tcount=0
  for f in "$TUNNEL_DIR"/*.yml; do [ -f "$f" ] && tcount=$((tcount + 1)); done
  # 真正连上的连接数（看日志最近的 Registered）
  conns=0
  [ -f "$LOG_FILE" ] && conns=$(tail -n 60 "$LOG_FILE" | grep -c 'Registered tunnel connection')
  printf '{"ok":true,"running":%s,"mode":"%s","version":"%s","processes":%d,"hasCert":%s,"hasToken":%s,"tunnels":%d,"protocol":"%s","dnsMode":"%s","conns":%d,"zone":"%s"}\n' \
    "$running" "$MODE" "$ver" "$total" "$has_cert" "$has_token" "$tcount" "$PROTO" "$DNS_MODE" "$conns" "$zname"
}

# 解析 cloudflared tunnel list --output json，输出 name<TAB>uuid<TAB>连接数<TAB>创建时间
parse_cloud_tunnels() {
  awk '
    function flush() {
      if (name != "") printf "%s\t%s\t%d\t%s\n", name, id, conns, created
      name=""; id=""; created=""; conns=0; inconn=0
    }
    /^    "id": / && !inconn {
      v=$0; sub(/^    "id": "/,"",v); sub(/",?$/,"",v); id=v
    }
    /^    "name": / && !inconn {
      v=$0; sub(/^    "name": "/,"",v); sub(/",?$/,"",v); name=v
    }
    /^    "created_at": / && !inconn {
      v=$0; sub(/^    "created_at": "/,"",v); sub(/",?$/,"",v); created=v
    }
    /^    "connections": \[/ { inconn=1; next }
    inconn == 1 && /"colo_name"/ { conns++ }
    inconn == 1 && /^    \]/ { inconn=0 }
    /^  \},?$/ { flush() }
    END { flush() }
  '
}

# 本地 + 云端对账：输出每条隧道的状态
#   ok       本地有、云端有，uuid 一致
#   mismatch 名字相同但 uuid 不同（本地配置指向了另一条隧道）
#   orphan   云端有、本地没有（占用隧道名，导致无法重建）
#   dead     本地有、云端没有（隧道起不来）
do_tunnel_recon() {
  [ -s "$CERT" ] || { json_err "缺少 cert.pem，请先完成账号授权"; return 1; }
  gen_resolv
  raw=$("$BIN" tunnel --origincert "$CERT" list --output json 2>&1)
  case "$raw" in
    \[*) ;;
    *) json_err "读取云端隧道失败：$(printf '%s' "$raw" | tr -d '\r' | head -1)"; return 1 ;;
  esac

  cf="$RUN_DIR/recon-cloud.$$"; lc="$RUN_DIR/recon-local.$$"
  printf '%s\n' "$raw" | parse_cloud_tunnels > "$cf"
  : > "$lc"
  for f in "$TUNNEL_DIR"/*.yml; do
    [ -f "$f" ] || continue
    n=$(basename "$f" .yml)
    printf '%s\t%s\n' "$n" "$(uuid_of "$n")" >> "$lc"
  done

  printf '{"ok":true,"items":['
  first=1
  while IFS='	' read -r cname cuid cconns ccreated; do
    [ -z "$cname" ] && continue
    lu=$(awk -F'\t' -v n="$cname" '$1==n{print $2; exit}' "$lc")
    if [ -z "$lu" ]; then
      st=orphan
    elif [ "$lu" = "$cuid" ]; then
      st=ok
    else
      st=mismatch
    fi
    [ $first -eq 0 ] && printf ','
    first=0
    printf '{"name":"%s","uuid":"%s","conns":%d,"created":"%s","status":"%s"}' \
      "$cname" "$cuid" "$cconns" "$ccreated" "$st"
  done < "$cf"

  while IFS='	' read -r lname luuid; do
    [ -z "$lname" ] && continue
    awk -F'\t' -v n="$lname" '$1==n{f=1} END{exit !f}' "$cf" && continue
    [ $first -eq 0 ] && printf ','
    first=0
    printf '{"name":"%s","uuid":"%s","conns":0,"created":"","status":"dead"}' "$lname" "$luuid"
  done < "$lc"

  printf ']}\n'
  rm -f "$cf" "$lc"
}

# 只清本地记录，不碰云端（用于 dead 条目）
do_tunnel_forget() {
  name=$1
  [ -z "$name" ] && { json_err "缺少隧道名"; return 1; }
  stop_one "$name" >/dev/null
  rm -f "$TUNNEL_DIR/$name.yml" "$TUNNEL_DIR/$name.json" "$TUNNEL_DIR/$name.hosthdr" \
        "$RUN_DIR/run-$name.sh" "$RUN_DIR/$name.pid" "$RUN_DIR/$name.cf.pid"
  json_ok ""
}

do_tunnel_status() {
  printf '['; first=1
  for f in "$TUNNEL_DIR"/*.yml; do
    [ -f "$f" ] || continue
    name=$(basename "$f" .yml)
    uuid=$(uuid_of "$name"); hosts=$(hosts_of "$name"); target=$(target_of "$name" 2>/dev/null)
    port=$(printf '%s' "$target" | sed 's/.*://')
    [ -z "$target" ] && target="127.0.0.1:$port"
    p=$(pid_of "$name" 2>/dev/null) || p=""
    if [ -n "$p" ]; then r=true; else r=false; fi
    [ $first -eq 0 ] && printf ','; first=0
    printf '{"name":"%s","uuid":"%s","running":%s,"pid":"%s","hosts":"%s","port":"%s","target":"%s","hostHeader":"%s"}' \
      "$name" "$uuid" "$r" "$p" "$hosts" "$port" "$target" "$(hdr_of "$name")"
  done
  printf ']\n'
}

do_tunnel_list() {
  [ -s "$CERT" ] || { json_err "缺少 cert.pem，请先完成账号授权"; return 1; }
  gen_resolv
  "$BIN" tunnel --origincert "$CERT" list --output json 2>&1
}

do_tunnel_create() {
  name=$1; target=${2:-127.0.0.1:5244}; host=${3:-}; hosthdr=${4:-}
  [ "$host" = "-" ] && host=""   # 占位符：只想传 Host 头、暂不建域名时用
  [ -z "$name" ] && { json_err "缺少隧道名"; return 1; }
  case "$name" in *[!A-Za-z0-9_-]*) json_err "隧道名不合法"; return 1;; esac
  # 目标校验：IP:端口 / 主机名:端口 / 纯端口
  case "$target" in
    *[!A-Za-z0-9.:_-]*) json_err "目标地址不合法"; return 1;;
  esac
  tport=$(parse_target "$target" | sed -n '2p')
  case "$tport" in
    ""|*[!0-9]*) json_err "端口不合法"; return 1;;
  esac
  [ "$tport" -lt 1 ] || [ "$tport" -gt 65535 ] && { json_err "端口超出范围"; return 1; }
  [ -f "$TUNNEL_DIR/$name.yml" ] && { json_err "隧道已存在: $name"; return 1; }
  [ -s "$CERT" ] || { json_err "缺少 cert.pem，请先完成账号授权"; return 1; }
  gen_resolv
  out=$("$BIN" tunnel --origincert "$CERT" create --credentials-file "$TUNNEL_DIR/$name.json" "$name" 2>&1)
  echo "$out" > "$RUN_DIR/create.log"
  uuid=$(echo "$out" | grep -oE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | head -1)
  [ -z "$uuid" ] && { json_err "创建失败，查看 .run/create.log"; return 1; }
  if [ -n "$hosthdr" ]; then
    case "$hosthdr" in *[!A-Za-z0-9.:_-]*) json_err "Host 头不合法"; return 1;; esac
    printf '%s\n' "$hosthdr" > "$TUNNEL_DIR/$name.hosthdr"
  fi
  if [ -n "$host" ]; then
    write_yml "$name" "$uuid" "$target" "$host"
    if ! "$BIN" tunnel --origincert "$CERT" route dns "$name" "$host" > "$RUN_DIR/route.log" 2>&1; then
      # 记录已存在（1003）通常是重建隧道后 DNS 还指着旧 UUID，用 API 改指
      if grep -qE '1003|already exists' "$RUN_DIR/route.log" && cf_dns_upsert "$host" "$uuid"; then
        echo "[$(date '+%F %T')] route dns 记录已存在，已通过 API 改指到 $uuid" >> "$RUN_DIR/route.log"
      else
        json_err "隧道已创建，但域名 $host 的 DNS 记录写入失败：$(tr -d '\n' < "$RUN_DIR/route.log" | head -c 200)"
        return 1
      fi
    fi
  else
    write_yml "$name" "$uuid" "$target"
  fi
  json_ok ",\"uuid\":\"$uuid\",\"name\":\"$name\",\"target\":\"$target\""
}

do_tunnel_delete() {
  name=$1
  [ -z "$name" ] && { json_err "缺少隧道名"; return 1; }
  # 删除前先记下域名和 UUID：删成功后要用它们清 DNS 记录
  del_hosts=$(hosts_of "$name")
  del_uuid=$(uuid_of "$name")
  stop_one "$name" >/dev/null
  if [ -s "$CERT" ]; then
    gen_resolv
    # CF 侧连接释放有延迟，刚杀掉本地进程时 delete 常返回 1022（还有活动连接）。
    # 光等待不够——先用 cleanup 主动清掉残留连接，再重试删除。
    ok=0
    i=1
    while [ $i -le 5 ]; do
      if "$BIN" tunnel --origincert "$CERT" delete "$name" > "$RUN_DIR/delete.log" 2>&1; then
        ok=1
        break
      fi
      # 已经没有这条隧道了，按删除成功处理（幂等）
      if grep -qiE 'not found|does not exist|code: 1003' "$RUN_DIR/delete.log"; then
        ok=1
        break
      fi
      # 只有「还有活动连接」值得重试，其他错误直接失败
      grep -q '1022' "$RUN_DIR/delete.log" || break
      "$BIN" tunnel --origincert "$CERT" cleanup "$name" >/dev/null 2>&1
      i=$((i + 1))
      [ $i -le 5 ] && sleep 5
    done
    if [ $ok -ne 1 ]; then
      msg=$(tr -d '\r' < "$RUN_DIR/delete.log" | tail -1 | sed 's/"/\\"/g')
      json_err "Cloudflare 删除失败：${msg:-未知错误}"
      return 1
    fi
  fi
  # 隧道删掉了，但 CF 不会连带删 DNS：把仍指向它的记录清掉，
  # 否则域名会一直指向一条不存在的隧道（访问报 1033）。
  if [ -n "$del_uuid" ]; then
    for h in $del_hosts; do cf_dns_delete_if "$h" "$del_uuid"; done
  fi
  rm -f "$TUNNEL_DIR/$name.yml" "$TUNNEL_DIR/$name.json" "$TUNNEL_DIR/$name.hosthdr" "$RUN_DIR/run-$name.sh" "$RUN_DIR/$name.pid" "$RUN_DIR/$name.cf.pid"
  json_ok ""
}

do_route_add() {
  name=$1; host=$2
  [ -z "$name" ] || [ -z "$host" ] && { json_err "缺少参数"; return 1; }
  case "$host" in *[!A-Za-z0-9.-]*) json_err "域名不合法"; return 1;; esac
  yml="$TUNNEL_DIR/$name.yml"
  [ -f "$yml" ] || { json_err "隧道不存在: $name"; return 1; }
  uuid=$(uuid_of "$name"); target=$(target_of "$name" 2>/dev/null)
  [ -z "$target" ] && target="127.0.0.1:$(port_of "$name")"
  old=$(hosts_of "$name")
  for h in $old; do [ "$h" = "$host" ] && { json_err "域名已存在"; return 1; }; done
  write_yml "$name" "$uuid" "$target" $old "$host"
  if [ -s "$CERT" ]; then
    gen_resolv
    if ! "$BIN" tunnel --origincert "$CERT" route dns "$name" "$host" > "$RUN_DIR/route.log" 2>&1; then
      if grep -qE '1003|already exists' "$RUN_DIR/route.log" && cf_dns_upsert "$host" "$uuid"; then
        echo "[$(date '+%F %T')] route dns 记录已存在，已通过 API 改指到 $uuid" >> "$RUN_DIR/route.log"
      else
        cat "$RUN_DIR/route.log"; json_err "DNS 路由失败，查看日志"; return 1
      fi
    fi
  fi
  was_running=false
  pid_of "$name" >/dev/null 2>&1 && was_running=true
  if [ "$was_running" = true ]; then
    stop_one "$name" >/dev/null 2>&1
    start_one "$name" >/dev/null 2>&1
  fi
  json_ok ",\"restarted\":$was_running"
}

# ---------- CF API（删 DNS 记录） ----------
cf_cred() {
  [ -s "$CERT" ] || return 1
  J=$(awk '/BEGIN ARGO TUNNEL TOKEN/,/END ARGO TUNNEL TOKEN/' "$CERT" | grep -v -- '-----' | tr -d '\n' | base64 -d 2>/dev/null)
  echo "$J" | grep -q 'apiToken' || return 1
  CF_ZONE=$(echo "$J" | sed -E 's/.*"zoneID":"([^"]+)".*/\1/')
  CF_TOKEN=$(echo "$J" | sed -E 's/.*"apiToken":"([^"]+)".*/\1/')
  CF_API_IP=$(curl -skS -m 4 -H 'accept: application/dns-json' \
    "https://223.5.5.5/resolve?name=api.cloudflare.com\&type=A" 2>/dev/null \
    | grep -o '"data":"[0-9.]*"' | head -1 | cut -d'"' -f4)
  [ -z "$CF_API_IP" ] && CF_API_IP=104.16.132.229
}

cf_dns_delete() {
  host=$1
  cf_cred || { json_err "证书不含 API Token，无法自动删除 DNS"; return 1; }
  rid=$(curl -skS -m 12 --resolve "api.cloudflare.com:443:$CF_API_IP" \
    -H "Authorization: Bearer $CF_TOKEN" \
    "https://api.cloudflare.com/client/v4/zones/$CF_ZONE/dns_records?name=$host" 2>/dev/null \
    | grep -o '"id":"[0-9a-f]\{32\}"' | head -1 | cut -d'"' -f4)
  [ -z "$rid" ] && { json_err "未找到 DNS 记录: $host"; return 1; }
  resp=$(curl -skS -m 12 -X DELETE --resolve "api.cloudflare.com:443:$CF_API_IP" \
    -H "Authorization: Bearer $CF_TOKEN" \
    "https://api.cloudflare.com/client/v4/zones/$CF_ZONE/dns_records/$rid" 2>/dev/null)
  echo "$resp" | grep -q '"success":true' || { json_err "CF API 删除失败"; return 1; }
}

# 把 host 的 DNS 记录指向指定隧道：存在则改，不存在则建。
# 用于「域名上还挂着旧隧道 UUID」的场景——cloudflared route dns 会因
# 记录已存在直接失败（code 1003），只能走 API 改。
cf_dns_upsert() {
  host=$1; uuid=$2
  [ -z "$host" ] || [ -z "$uuid" ] && return 1
  cf_cred || return 1
  tgt="${uuid}.cfargotunnel.com"
  api="https://api.cloudflare.com/client/v4/zones/$CF_ZONE/dns_records"
  resp=$(curl -skS -m 12 -H "Authorization: Bearer $CF_TOKEN" \
    "$api?name=$host&per_page=100" 2>/dev/null)
  rid=$(echo "$resp" | grep -o '"id":"[0-9a-f]\{32\}"' | head -1 | cut -d'"' -f4)
  body="{\"type\":\"CNAME\",\"name\":\"$host\",\"content\":\"$tgt\",\"proxied\":true,\"ttl\":1}"
  if [ -n "$rid" ]; then
    out=$(curl -skS -m 12 -X PATCH \
      -H "Authorization: Bearer $CF_TOKEN" -H 'Content-Type: application/json' \
      --data "$body" "$api/$rid" 2>/dev/null)
  else
    out=$(curl -skS -m 12 -X POST \
      -H "Authorization: Bearer $CF_TOKEN" -H 'Content-Type: application/json' \
      --data "$body" "$api" 2>/dev/null)
  fi
  echo "$out" | grep -q '"success":true'
}

# 删除指向指定隧道 UUID 的 DNS 记录；content 不匹配就跳过，避免误删别的隧道
cf_dns_delete_if() {
  host=$1; uuid=$2
  [ -z "$host" ] || [ -z "$uuid" ] && return 1
  cf_cred || return 1
  resp=$(curl -skS -m 12 -H "Authorization: Bearer $CF_TOKEN" \
    "https://api.cloudflare.com/client/v4/zones/$CF_ZONE/dns_records?name=$host&per_page=100" 2>/dev/null)
  echo "$resp" | tr '{' '\n' | while IFS= read -r obj; do
    echo "$obj" | grep -q "\"content\":\"${uuid}.cfargotunnel.com\"" || continue
    rid=$(echo "$obj" | grep -o '"id":"[0-9a-f]\{32\}"' | head -1 | cut -d'"' -f4)
    [ -z "$rid" ] && continue
    curl -skS -m 12 -X DELETE -H "Authorization: Bearer $CF_TOKEN" \
      "https://api.cloudflare.com/client/v4/zones/$CF_ZONE/dns_records/$rid" >/dev/null 2>&1
  done
  return 0
}

# 读取当前账号的根域名（zone 名）。cert.pem 里只有 zoneID，名字必须问 API；
# 结果按 zoneID 缓存到 zone.txt，换账号（zoneID 变了）会自动重新取。
do_zone_info() {
  [ -s "$CERT" ] || { json_err "缺少 cert.pem，请先完成账号授权"; return 1; }
  cf_cred || { json_err "证书不含 API Token，无法读取主域名"; return 1; }
  cache="$DATA_DIR/zone.txt"
  if [ -f "$cache" ]; then
    cid=$(sed -n '1p' "$cache" 2>/dev/null)
    cname=$(sed -n '2p' "$cache" 2>/dev/null)
    if [ "$cid" = "$CF_ZONE" ] && [ -n "$cname" ]; then
      printf '{"ok":true,"zone":"%s","zoneId":"%s","cached":true}\n' "$cname" "$CF_ZONE"
      return 0
    fi
  fi
  gen_resolv
  resp=$(curl -skS -m 12 -H "Authorization: Bearer $CF_TOKEN" \
    "https://api.cloudflare.com/client/v4/zones/$CF_ZONE" 2>/dev/null)
  name=$(printf '%s' "$resp" | grep -o '"name":"[^"]*"' | head -1 | cut -d'"' -f4)
  if [ -z "$name" ]; then
    printf '{"ok":true,"zone":"","zoneId":"%s"}\n' "$CF_ZONE"
    return 0
  fi
  printf '%s\n%s\n' "$CF_ZONE" "$name" > "$cache"
  printf '{"ok":true,"zone":"%s","zoneId":"%s"}\n' "$name" "$CF_ZONE"
}

do_route_del() {
  name=$1; host=$2
  yml="$TUNNEL_DIR/$name.yml"
  [ -f "$yml" ] || { json_err "隧道不存在: $name"; return 1; }
  uuid=$(uuid_of "$name"); target=$(target_of "$name" 2>/dev/null)
  [ -z "$target" ] && target="127.0.0.1:$(port_of "$name")"
  new=""
  for h in $(hosts_of "$name"); do
    [ "$h" = "$host" ] && continue
    new="$new $h"
  done
  write_yml "$name" "$uuid" "$target" $new
  was_running=false
  pid_of "$name" >/dev/null 2>&1 && was_running=true
  if [ "$was_running" = true ]; then
    stop_one "$name" >/dev/null 2>&1
    start_one "$name" >/dev/null 2>&1
  fi
  if cf_dns_delete "$host"; then
    json_ok ",\"dnsDeleted\":true,\"restarted\":$was_running"
  else
    json_ok ",\"dnsDeleted\":false,\"restarted\":$was_running,\"note\":\"本地已移除，云端 DNS 删除失败，请到 CF 后台手动删\""
  fi
}

# 设置/清除某条隧道的源站 Host 头。传 - 或空串表示清除（恢复透传原 Host）
do_set_host_header() {
  name=$1; hdr=$2
  [ -z "$name" ] && { json_err "缺少隧道名"; return 1; }
  [ -f "$TUNNEL_DIR/$name.yml" ] || { json_err "隧道不存在: $name"; return 1; }
  case "$hdr" in
    ""|-|-) rm -f "$TUNNEL_DIR/$name.hosthdr" ;;
    *[!A-Za-z0-9.:_-]*) json_err "Host 头不合法"; return 1 ;;
    *) printf '%s\n' "$hdr" > "$TUNNEL_DIR/$name.hosthdr" ;;
  esac
  uuid=$(uuid_of "$name"); target=$(target_of "$name" 2>/dev/null)
  [ -z "$target" ] && target="127.0.0.1:$(port_of "$name")"
  write_yml "$name" "$uuid" "$target" $(hosts_of "$name")
  was_running=false
  pid_of "$name" >/dev/null 2>&1 && was_running=true
  if [ "$was_running" = true ]; then
    stop_one "$name" >/dev/null 2>&1
    start_one "$name" >/dev/null 2>&1
  fi
  json_ok ",\"hostHeader\":\"${hdr}\",\"restarted\":$was_running"
}

# ---------- 设置 ----------
do_set_mode() {
  m=$1
  case "$m" in token|cert|config) ;; *) json_err "未知模式"; return 1;; esac
  MODE=$m
  save_env
  json_ok ""
}



do_set_token() { cat > "$DATA_DIR/token.txt"; chmod 600 "$DATA_DIR/token.txt"; json_ok ""; }
do_set_cert() { cat > "$CERT"; chmod 600 "$CERT"; json_ok ""; }
do_set_config() { cat > "$DATA_DIR/config.yml"; chmod 600 "$DATA_DIR/config.yml"; json_ok ""; }
do_set_credentials() {
  f="$DATA_DIR/$1"
  case "$1" in *[!A-Za-z0-9_.-]*|"") json_err "文件名不合法"; return 1;; esac
  cat > "$f"; chmod 600 "$f"; json_ok ""
}
do_get_file() {
  f="$DATA_DIR/$1"
  case "$1" in token.txt|cert.pem|cloudflared.env|config.yml|*.yml|*.json) ;; *) return 1;; esac
  [ -f "$f" ] && cat "$f"
}

do_login_start() {
  [ -x "$BIN" ] || { json_err "二进制不存在"; return 1; }
  gen_resolv
  : > "$RUN_DIR/login.log"
  cat > "$RUN_DIR/login-run.sh" <<LOGINEOF
#!/system/bin/sh
export HOME="$RUN_DIR/home"
echo \$\$ > "$RUN_DIR/login.pid"
echo \$\$ > /sys/fs/cgroup/cgroup.procs 2>/dev/null
exec '$BIN' tunnel --origincert '$CERT' login
LOGINEOF
  chmod 700 "$RUN_DIR/login-run.sh"
  setsid "$RUN_DIR/login-run.sh" > "$RUN_DIR/login.log" 2>&1 < /dev/null &
  sleep 1
  json_ok ""
}
# 换账号重新授权：清掉已有证书再走一遍登录
do_login_relogin() {
  rm -f "$CERT" "$RUN_DIR/home/.cloudflared/cert.pem" "$DATA_DIR/zone.txt"
  do_login_start
}
do_login_url() {
  url=$(grep -o 'https://[^ ]*' "$RUN_DIR/login.log" 2>/dev/null | head -1)
  json_ok ",\"url\":\"${url:-}\""
}
do_login_status() {
  if [ ! -s "$CERT" ] && [ -s "$RUN_DIR/home/.cloudflared/cert.pem" ]; then
    cp -f "$RUN_DIR/home/.cloudflared/cert.pem" "$CERT"
    chmod 600 "$CERT" 2>/dev/null
    rm -f "$DATA_DIR/zone.txt"
  fi
  if [ -s "$CERT" ]; then json_ok ',"done":true'; else json_ok ',"done":false'; fi
}
do_login_cancel() {
  if [ -f "$RUN_DIR/login.pid" ]; then
    p=$(cat "$RUN_DIR/login.pid" 2>/dev/null)
    kill_group "$p"
  fi
  rm -f "$RUN_DIR/login.pid"
  json_ok ""
}

do_logs() { n=${1:-200}; [ -f "$LOG_FILE" ] && tail -n "$n" "$LOG_FILE"; }

case "$1" in
  start) acquire_lock || { json_err "操作进行中，请稍候"; exit 0; }; do_start; release_lock ;;
  stop) acquire_lock || { json_err "操作进行中，请稍候"; exit 0; }; do_stop; release_lock ;;
  restart) acquire_lock || { json_err "操作进行中，请稍候"; exit 0; }; do_stop >/dev/null; sleep 3; do_start; release_lock ;;
  status) do_status ;;
  logs) shift; do_logs "$@" ;;
  set-mode) shift; do_set_mode "$@" ;;
  set-dns) shift; do_set_dns "$@" ;;
  dns-probe) do_dns_probe ;;
  dns-refresh) gen_resolv; json_ok "" ;;
  set-token) do_set_token ;;
  set-cert) do_set_cert ;;
  set-config) do_set_config ;;
  set-credentials) shift; do_set_credentials "$@" ;;
  get-file) shift; do_get_file "$@" ;;
  tunnel-list) do_tunnel_list ;;
  tunnel-create) shift; do_tunnel_create "$@" ;;
  set-host-header) shift; do_set_host_header "$@" ;;
  scan-lan) do_scan_lan ;;
  scan-port) shift; do_scan_port "$@" ;;
  tunnel-delete) shift; do_tunnel_delete "$@" ;;
  tunnel-recon) do_tunnel_recon ;;
  tunnel-forget) shift; do_tunnel_forget "$@" ;;
  tunnel-status) do_tunnel_status ;;
  tunnel-start) shift; start_one "$@" ;;
  tunnel-stop) shift; stop_one "$@" ;;
  route-add) shift; do_route_add "$@" ;;
  route-del) shift; do_route_del "$@" ;;
  dns-delete) shift; cf_dns_delete "$1" && json_ok ',"dnsDeleted":true' ;;
  login-start) do_login_start ;;
  login-relogin) do_login_relogin ;;
  login-url) do_login_url ;;
  login-status) do_login_status ;;
  zone-info) do_zone_info ;;
  login-cancel) do_login_cancel ;;
  version) "$BIN" --version 2>&1 ;;
  *) json_err "unknown command: $1" ;;
esac
