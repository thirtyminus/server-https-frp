#!/usr/bin/env bash
# 在服务器上签发并安装 Let's Encrypt 证书
# 用法: issue-cert.sh <domain> <email> [http|alpn]
#   http : 80 端口可用（推荐，不停服务）
#   alpn : 只开了 443，需临时停 nginx
# 前提: 域名 A 记录已指向本机，对应端口已放行
set -euo pipefail

DOMAIN="${1:?usage: issue-cert.sh <domain> <email> [http|alpn]}"
EMAIL="${2:?usage: issue-cert.sh <domain> <email> [http|alpn]}"
MODE="${3:-http}"
SSL_DIR=/etc/nginx/ssl
WEBROOT=/var/www/acme
ACME=/root/.acme.sh/acme.sh

if [ ! -x "$ACME" ]; then
  curl -fsSL https://get.acme.sh | sh -s email="$EMAIL"
fi

mkdir -p "$SSL_DIR"

if [ "$MODE" = "alpn" ]; then
  "$ACME" --issue --alpn -d "$DOMAIN" --server letsencrypt --force \
    --pre-hook  "systemctl stop nginx" \
    --post-hook "systemctl start nginx"
else
  mkdir -p "$WEBROOT"
  "$ACME" --issue -d "$DOMAIN" --server letsencrypt --force \
    --webroot "$WEBROOT"
fi

"$ACME" --install-cert -d "$DOMAIN" \
  --key-file       "$SSL_DIR/$DOMAIN.key" \
  --fullchain-file "$SSL_DIR/$DOMAIN.fullchain.pem" \
  --reloadcmd      "systemctl reload nginx"

systemctl start nginx 2>/dev/null || true
echo "==== 证书信息 ===="
openssl x509 -in "$SSL_DIR/$DOMAIN.fullchain.pem" -noout -subject -dates
