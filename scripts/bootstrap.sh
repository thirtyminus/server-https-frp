#!/usr/bin/env bash
# 一键初始化：nginx + frps + HTTPS 证书 + 反代
# 用法（在服务器上以 root 执行）：
#   bash bootstrap.sh <域名> <邮箱> [frp端口] [后端端口] [http|alpn]
# 示例：
#   bash bootstrap.sh nas.example.com me@example.com 47210 15666 http
#
# 说明：
#   - frp端口     frps 监听端口，默认 47210
#   - 后端端口    nginx 反代目标 127.0.0.1:<端口>，默认 15666
#   - acme模式    http 需要 80 放行；只开 443 用 alpn（会短暂停 nginx）
# 执行完会打印 token、面板密码和 frpc 配置模板
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "请用 root 运行：sudo bash $0 ..." >&2
  exit 1
fi

DOMAIN="${1:?用法: bootstrap.sh <域名> <邮箱> [frp端口] [远端端口] [http|alpn] [内网端口]}"
EMAIL="${2:?用法: bootstrap.sh <域名> <邮箱> [frp端口] [远端端口] [http|alpn] [内网端口]}"
FRP_PORT="${3:-47210}"
REMOTE_PORT="${4:-15666}"
ACME_MODE="${5:-http}"
LOCAL_PORT="${6:-8080}"

FRP_VER=0.72.0
FRP_TOKEN="$(openssl rand -hex 24)"
DASH_PWD="$(openssl rand -hex 10)"
TPL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SSL_DIR=/etc/nginx/ssl

log() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }

# ---------- 1. 基础软件 ----------
log "安装基础软件"
if command -v apt-get >/dev/null 2>&1; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y -qq
  apt-get install -y -qq nginx curl tar openssl ca-certificates
elif command -v dnf >/dev/null 2>&1; then
  dnf install -y -q nginx curl tar openssl ca-certificates
else
  echo "不支持的包管理器" >&2; exit 1
fi
systemctl enable --now nginx

# ---------- 2. frps 二进制 ----------
log "安装 frps ${FRP_VER}"
case "$(uname -m)" in
  x86_64|amd64) ARCH=amd64 ;;
  aarch64|arm64) ARCH=arm64 ;;
  *) echo "不支持的架构 $(uname -m)" >&2; exit 1 ;;
esac
curl -fL -o /tmp/frp.tgz \
  "https://ghfast.top/https://github.com/fatedier/frp/releases/download/v${FRP_VER}/frp_${FRP_VER}_linux_${ARCH}.tar.gz"
tar xzf /tmp/frp.tgz -C /tmp
install -d /usr/local/frp
install -m 755 "/tmp/frp_${FRP_VER}_linux_${ARCH}/frps" /usr/local/frp/frps

# ---------- 3. frps 配置 ----------
log "写入 frps 配置"
sed -e "s|{{FRP_PORT}}|${FRP_PORT}|g" \
    -e "s|{{FRP_TOKEN}}|${FRP_TOKEN}|g" \
    -e "s|{{DASHBOARD_PWD}}|${DASH_PWD}|g" \
    "$TPL_DIR/frps.toml.tpl" > /usr/local/frp/frps.toml

/usr/local/frp/frps verify -c /usr/local/frp/frps.toml

cat > /etc/systemd/system/frps.service <<'EOF'
[Unit]
Description=frps
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
Restart=always
RestartSec=5
LimitNOFILE=1048576
ExecStart=/usr/local/frp/frps -c /usr/local/frp/frps.toml

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now frps
sleep 2
systemctl is-active --quiet frps || { journalctl -u frps -n 20 --no-pager; exit 1; }

# ---------- 4. nginx 站点 ----------
log "配置 nginx 站点 ${DOMAIN}"
mkdir -p "$SSL_DIR" /var/www/acme
sed -e "s|{{DOMAIN}}|${DOMAIN}|g" \
    -e "s|{{BACKEND}}|127.0.0.1:${REMOTE_PORT}|g" \
    "$TPL_DIR/nginx-site.conf.tpl" > "/etc/nginx/conf.d/${DOMAIN}.conf"

# 证书还没签，先放一张 1 天自签证书让 nginx 能起来
if [ ! -f "$SSL_DIR/${DOMAIN}.fullchain.pem" ]; then
  openssl req -x509 -nodes -newkey rsa:2048 -days 1 \
    -subj "/CN=${DOMAIN}" \
    -keyout "$SSL_DIR/${DOMAIN}.key" \
    -out "$SSL_DIR/${DOMAIN}.fullchain.pem" >/dev/null 2>&1
fi

nginx -t
systemctl reload nginx

# ---------- 5. 签发证书 ----------
log "签发 Let's Encrypt 证书（模式 ${ACME_MODE}）"
bash "$TPL_DIR/issue-cert.sh" "$DOMAIN" "$EMAIL" "$ACME_MODE"
nginx -t && systemctl reload nginx

# ---------- 6. 汇总 ----------
PUBIP="$(curl -s --max-time 5 https://api.ipify.org || echo '<服务器公网IP>')"
cat > /root/frpc.toml <<EOF
serverAddr = "${PUBIP}"
serverPort = ${FRP_PORT}

[auth]
method = "token"
token = "${FRP_TOKEN}"

[transport]
tls.enable = true
tcpMux = true

[[proxies]]
name = "web"
type = "tcp"
localIP = "127.0.0.1"
localPort = ${LOCAL_PORT}
remotePort = ${REMOTE_PORT}
EOF

cat <<EOF

================ 部署完成 ================
域名        : https://${DOMAIN}
frps 端口   : ${FRP_PORT}
frps token  : ${FRP_TOKEN}
面板地址    : 127.0.0.1:7500  (需 SSH 隧道)
面板账号    : admin / ${DASH_PWD}
反代目标    : 127.0.0.1:${REMOTE_PORT}

客户端 frpc 配置已写到 /root/frpc.toml，
其中 localPort = ${LOCAL_PORT}（内网服务端口），按实际修改后拷到内网机器。

自检命令：
  systemctl is-active nginx frps
  curl -sI https://${DOMAIN}/ | head -1
  curl -s -u admin:${DASH_PWD} http://127.0.0.1:7500/api/proxy/tcp
==========================================
EOF
