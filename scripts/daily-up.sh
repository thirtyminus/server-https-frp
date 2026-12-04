#!/usr/bin/env bash
# 按需开机：创建实例 → 申请 EIP → 绑定 → 改 DNS → 部署 nginx/frps → 下发证书
#
# 用法：
#   bash daily-up.sh
#
# 依赖：
#   - aliyun CLI 已配置带 ECS/VPC/DNS 权限的 profile
#   - 本地已有证书：$CERT_DIR/$DOMAIN.fullchain.pem 和 $DOMAIN.key
#     （证书只签一次，不要每天重签，Let's Encrypt 每域名 7 天限 5 张）
#   - 本机若开 Clash，设置 SSH_PROXY 走代理
set -euo pipefail

PROFILE=${PROFILE:-ecs}
DNS_PROFILE=${DNS_PROFILE:-default}
REGION=${REGION:-cn-hongkong}
ZONE=${ZONE:-cn-hongkong-d}
SPEC=${SPEC:-ecs.e-c2m1.large}
IMAGE=${IMAGE:-ubuntu_24_04_x64_20G_alibase_20261123.vhd}
SG=${SG:-sg-j6c54721iscokiiy6087}
VSW=${VSW:-vsw-j6ciogjav5ler2fwo75ai}
DOMAIN=${DOMAIN:-nas.shuaipeng.ren}
RECORD_ID=${RECORD_ID:-}          # A 记录 ID，必填
CERT_DIR=${CERT_DIR:-$HOME/.frp-certs}
ECS_PASSWORD=${ECS_PASSWORD:?需要设置 ECS_PASSWORD}
SSH_PROXY=${SSH_PROXY:-}          # 例：nc -X connect -x 127.0.0.1:7890 %h %p
FRP_PORT=${FRP_PORT:-47210}
FRP_TOKEN=${FRP_TOKEN:-33445566}
REMOTE_PORT=${REMOTE_PORT:-15666}
CBWP=${CBWP:-cbwp-j6c4tmr9adrxigx0l4kra}   # 共享带宽包 ID，留空则不加入
EIP_PREFIXES=${EIP_PREFIXES:-"47.238. 47.242."}  # 只接受这些网段，空格分隔；留空表示不挑
EIP_MAX_TRY=${EIP_MAX_TRY:-15}
NAME=${NAME:-nas-hk-$(date +%m%d%H%M)}

A=(aliyun --profile "$PROFILE")
# 必须加 UserKnownHostsFile=/dev/null：EIP 会被回收复用，昨天同一 IP 的旧指纹留在
# known_hosts 里会导致 ssh 拒绝密码登录（Password authentication is disabled ...），
# 而 StrictHostKeyChecking=no 对这种情况无效
SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=15)
if [ -n "$SSH_PROXY" ]; then
  SSH_OPTS+=(-o "ProxyCommand=$SSH_PROXY")
fi

log() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
jget() { python3 -c "import sys,json;d=json.load(sys.stdin);print($1)" 2>/dev/null || true; }

[ -s "$CERT_DIR/$DOMAIN.fullchain.pem" ] || {
  echo "缺少证书 $CERT_DIR/$DOMAIN.fullchain.pem" >&2
  echo "证书只签一次，请先保存到该目录，不要每天重签" >&2
  exit 1
}

# ---------- 1. 创建实例 ----------
log "创建实例 $SPEC"
R=$("${A[@]}" ecs RunInstances --RegionId "$REGION" --ImageId "$IMAGE" --InstanceType "$SPEC" \
  --VSwitchId "$VSW" --SecurityGroupId "$SG" \
  --InstanceChargeType PostPaid --SpotStrategy SpotAsPriceGo --SpotDuration 1 \
  --SystemDisk.Category cloud_essd --SystemDisk.Size 20 \
  --Password "$ECS_PASSWORD" --InstanceName "$NAME" --HostName "$NAME" --Amount 1 2>&1)
IID=$(echo "$R" | jget "d['InstanceIdSets']['InstanceIdSet'][0]")
[ -n "$IID" ] || { echo "创建失败：$R" >&2; exit 1; }
echo "InstanceId=$IID"

log "等待 Running"
for i in $(seq 1 40); do
  ST=$("${A[@]}" ecs DescribeInstances --RegionId "$REGION" --InstanceIds "[\"$IID\"]" 2>&1 \
    | jget "d['Instances']['Instance'][0]['Status']")
  echo "  [$((i*5))s] $ST"
  [ "$ST" = "Running" ] && break
  sleep 5
done

# ---------- 2. 申请并绑定 EIP ----------
# 阿里云香港 EIP 段对国内家宽连通性差异极大：8.210/8.217/8.218 常不通，
# 47.238/47.242 正常。申请后按前缀校验，不符合就释放重来。
log "申请 EIP（优先 ${EIP_PREFIXES:-任意}）"
NEW_ALLOC=""; EIP=""
for i in $(seq 1 "$EIP_MAX_TRY"); do
  EIP_JSON=$("${A[@]}" vpc AllocateEipAddress --region "$REGION" \
    --InternetChargeType PayByTraffic --Bandwidth 5 --Name "${NAME}-eip" 2>&1)
  ALLOC=$(echo "$EIP_JSON" | jget "d['AllocationId']")
  EIP=$(echo "$EIP_JSON" | jget "d['EipAddress']")
  [ -n "$ALLOC" ] || { echo "EIP 申请失败：$EIP_JSON" >&2; exit 1; }

  HIT=0
  for p in $EIP_PREFIXES; do
    case "$EIP" in "$p"*) HIT=1 ;; esac
  done
  if [ -z "$EIP_PREFIXES" ] || [ "$HIT" = "1" ]; then
    NEW_ALLOC="$ALLOC"
    echo "  [$i] $EIP  ✓"
    break
  fi
  echo "  [$i] $EIP  网段不符，释放重试"
  "${A[@]}" vpc ReleaseEipAddress --region "$REGION" --AllocationId "$ALLOC" >/dev/null 2>&1
  sleep 1
done
ALLOC="$NEW_ALLOC"
[ -n "$ALLOC" ] || { echo "重试 $EIP_MAX_TRY 次仍未拿到目标网段" >&2; exit 1; }

log "绑定 EIP"
for i in $(seq 1 12); do
  B=$("${A[@]}" vpc AssociateEipAddress --region "$REGION" --AllocationId "$ALLOC" \
    --InstanceId "$IID" --InstanceType EcsInstance 2>&1)
  echo "$B" | grep -q '"RequestId"' && { echo "  绑定成功"; break; }
  echo "  [$((i*5))s] 重试"; sleep 5
done

# ---------- 2.5 加入共享带宽 ----------
if [ -n "$CBWP" ]; then
  log "加入共享带宽 $CBWP"
  C=$("${A[@]}" vpc AddCommonBandwidthPackageIp --region "$REGION" \
    --BandwidthPackageId "$CBWP" --IpInstanceId "$ALLOC" 2>&1)
  if echo "$C" | grep -q '"RequestId"'; then
    echo "  已加入"
  else
    echo "  加入失败（关机时会因不在包内而无法释放，需检查）：$(echo "$C" | head -c 200)"
  fi
fi

# ---------- 3. 改 DNS ----------
log "更新 DNS $DOMAIN -> $EIP"
[ -n "$RECORD_ID" ] || { echo "缺少 RECORD_ID" >&2; exit 1; }
aliyun alidns UpdateDomainRecord --profile "$DNS_PROFILE" --RecordId "$RECORD_ID" \
  --RR "${DOMAIN%%.*}" --Type A --Value "$EIP" --TTL 600 >/dev/null
echo "  已提交，TTL 600 需等待缓存过期"

# ---------- 4. 部署 ----------
log "等待 sshd"
for i in $(seq 1 40); do
  sshpass -p "$ECS_PASSWORD" ssh "${SSH_OPTS[@]}" root@"$EIP" 'echo OK' >/dev/null 2>&1 && break
  sleep 5
done

log "部署 nginx + frps"
sshpass -p "$ECS_PASSWORD" ssh "${SSH_OPTS[@]}" root@"$EIP" "
set -e
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq nginx curl tar openssl ca-certificates >/dev/null 2>&1
systemctl enable --now nginx >/dev/null 2>&1

# 跨境高 RTT + 丢包链路必须开 BBR；Ubuntu 自带的 10-bufferbloat.conf 只把
# default_qdisc 注释掉，BBR 根本不会自动加载，必须自己写一份
printf 'net.core.default_qdisc=fq\nnet.ipv4.tcp_congestion_control=bbr\n' > /etc/sysctl.d/99-bbr.conf
# 移动 CGNAT 会静默回收空闲连接，frp 连接池里的长连接会变成"假活"，
# 默认 2 小时才探测太慢，缩短到 2 分钟，3 次探活失败即断开
printf 'net.ipv4.tcp_keepalive_time=120\nnet.ipv4.tcp_keepalive_intvl=30\nnet.ipv4.tcp_keepalive_probes=3\n' > /etc/sysctl.d/99-keepalive.conf
sysctl --system >/dev/null 2>&1

FRP_VER=0.72.0
curl -fsL -o /tmp/frp.tgz \"https://ghfast.top/https://github.com/fatedier/frp/releases/download/v\${FRP_VER}/frp_\${FRP_VER}_linux_amd64.tar.gz\"
tar xzf /tmp/frp.tgz -C /tmp
install -d /usr/local/frp
install -m 755 /tmp/frp_\${FRP_VER}_linux_amd64/frps /usr/local/frp/frps

cat > /usr/local/frp/frps.toml <<'CFG'
bindPort = $FRP_PORT
vhostHTTPPort = 8080
allowPorts = [{ start = 1, end = 65535 }]

[transport]
tcpMux = false
maxPoolCount = 200

[auth]
method = \"token\"
token = \"$FRP_TOKEN\"

[webServer]
addr = \"127.0.0.1\"
port = 7500
user = \"admin\"
password = \"HK#frp2026\$Panel9\"

[log]
to = \"/var/log/frps.log\"
level = \"info\"
maxDays = 7
CFG

cat > /etc/systemd/system/frps.service <<'UNIT'
[Unit]
Description=frp server
After=network.target
[Service]
Type=simple
ExecStart=/usr/local/frp/frps -c /usr/local/frp/frps.toml
Restart=always
RestartSec=5
[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable --now frps >/dev/null 2>&1
mkdir -p /etc/nginx/ssl /var/www/acme
"

log "下发证书"
sshpass -p "$ECS_PASSWORD" scp "${SSH_OPTS[@]}" \
  "$CERT_DIR/$DOMAIN.fullchain.pem" root@"$EIP":/etc/nginx/ssl/"$DOMAIN".fullchain.pem >/dev/null
sshpass -p "$ECS_PASSWORD" scp "${SSH_OPTS[@]}" \
  "$CERT_DIR/$DOMAIN.key" root@"$EIP":/etc/nginx/ssl/"$DOMAIN".key >/dev/null

log "写入 nginx 站点"
sshpass -p "$ECS_PASSWORD" ssh "${SSH_OPTS[@]}" root@"$EIP" "
set -e
cat > /etc/nginx/conf.d/00-acme.conf <<'CFG'
server {
    listen 80;
    server_name $DOMAIN;
    location ^~ /.well-known/acme-challenge/ { root /var/www/acme; }
    location / { return 301 https://\$host\$request_uri; }
}
CFG
cat > /etc/nginx/conf.d/$DOMAIN.conf <<'CFG'
map \$http_upgrade \$connection_upgrade {
    default upgrade;
    ''      close;
}

server {
    listen 443 ssl;
    server_name $DOMAIN;
    ssl_certificate     /etc/nginx/ssl/$DOMAIN.fullchain.pem;
    ssl_certificate_key /etc/nginx/ssl/$DOMAIN.key;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384;
    ssl_session_cache   shared:SSL:10m;
    ssl_session_timeout 1d;
    add_header Strict-Transport-Security \"max-age=31536000\" always;
    client_max_body_size 0;
    client_body_timeout 300s;

    location / {
        proxy_pass http://127.0.0.1:$REMOTE_PORT;
        proxy_set_header Host              \$host;
        proxy_set_header X-Real-IP         \$remote_addr;
        proxy_set_header X-Forwarded-For   \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header X-Forwarded-Host  \$host;
        proxy_http_version 1.1;
        proxy_set_header Upgrade    \$http_upgrade;
        proxy_set_header Connection \$connection_upgrade;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_buffering off;
        proxy_request_buffering off;
        proxy_socket_keepalive on;
        send_timeout 300s;
    }
}
CFG
rm -f /etc/nginx/sites-enabled/default
nginx -t && systemctl reload nginx && echo NGINX_OK
"

log "部署隧道自愈守护"
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
sshpass -p "$ECS_PASSWORD" ssh "${SSH_OPTS[@]}" root@"$EIP" \
  'cat > /usr/local/bin/frp-health.sh && chmod +x /usr/local/bin/frp-health.sh && ( crontab -l 2>/dev/null | grep -v frp-health; echo "* * * * * /usr/local/bin/frp-health.sh" ) | crontab -' \
  < "$SCRIPT_DIR/frp-health.sh"
echo "  已安装（每分钟探测，客户端在线但后端不通时自动重启 frps）"

cat <<EOF

================ 已开机 ================
InstanceId : $IID
EIP        : $EIP
域名       : https://$DOMAIN
预计生效   : 0~10 分钟（DNS TTL 600）

下一步：把 NAS 的 frpc 指向 $EIP:$FRP_PORT
关机：bash daily-down.sh $IID $ALLOC
========================================
EOF
