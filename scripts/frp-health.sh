#!/usr/bin/env bash
# frp 隧道自愈：探测后端，若客户端在线但后端不通，则重启 frps
# 由 cron 每分钟执行
LOG=/var/log/frp-health.log
PORT=15666

probe() { curl -s -o /dev/null -w "%{http_code}" --max-time 6 "http://127.0.0.1:${PORT}/" 2>/dev/null; }

code=$(probe)
[ "$code" = "200" ] && exit 0

sleep 3
code=$(probe)
[ "$code" = "200" ] && exit 0

# 客户端不在线时不要重启（NAS 可能真的关机了）
clients=$(curl -s -u 'admin:HK#frp2026$Panel9' http://127.0.0.1:7500/api/serverinfo 2>/dev/null \
  | python3 -c "import sys,json;print(json.load(sys.stdin).get('clientCounts',0))" 2>/dev/null || echo 0)
if [ "${clients:-0}" -lt 1 ]; then
  echo "$(date '+%F %T') 客户端离线，跳过重启" >> "$LOG"
  exit 0
fi

echo "$(date '+%F %T') 后端不通(code=$code)，客户端在线，重启 frps" >> "$LOG"
systemctl restart frps
sleep 8
code=$(probe)
echo "$(date '+%F %T') 重启后 code=$code" >> "$LOG"
