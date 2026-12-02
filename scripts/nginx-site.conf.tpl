# nginx 站点模板。占位符：{{DOMAIN}} {{BACKEND}}
# 渲染到 /etc/nginx/conf.d/{{DOMAIN}}.conf（http 上下文）

map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      close;
}

server {
    listen 80;
    server_name {{DOMAIN}};

    # Let's Encrypt HTTP-01 验证
    location /.well-known/acme-challenge/ {
        root /var/www/acme;
    }

    # 证书就绪后自动跳 HTTPS；未就绪时注释掉这段
    location / {
        return 301 https://$host$request_uri;
    }
}

server {
    # 默认不开 http2：媒体流被上游掐断时 HTTP/2 只会报 ERR_HTTP2_PROTOCOL_ERROR，
    # 浏览器无法按 Range 重连续传；HTTP/1.1 观感更稳。需要 http2 再自行加回。
    listen 443 ssl;
    server_name {{DOMAIN}};

    ssl_certificate     /etc/nginx/ssl/{{DOMAIN}}.fullchain.pem;
    ssl_certificate_key /etc/nginx/ssl/{{DOMAIN}}.key;
    ssl_protocols       TLSv1.2 TLSv1.3;
    # 不要用 PROFILE=SYSTEM（RHEL 系写法），Ubuntu 的 OpenSSL 3 会报 no cipher match
    ssl_ciphers         HIGH:!aNULL:!MD5;
    ssl_session_cache   shared:SSL:10m;
    ssl_session_timeout 1d;

    add_header Strict-Transport-Security "max-age=31536000" always;

    client_max_body_size 0;
    client_body_timeout 300s;

    location / {
        proxy_pass http://{{BACKEND}};

        proxy_http_version 1.1;
        proxy_set_header Host              $host;
        proxy_set_header X-Real-IP         $remote_addr;
        proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header X-Forwarded-Host  $host;

        # 只对真正的 WebSocket 请求发 Upgrade；切勿把 Connection 硬编码成 "upgrade"，
        # 否则普通 GET/Range 都会被后端当成畸形升级请求，传几 MB 就断（见 pitfalls 第 29 条）
        proxy_set_header Upgrade    $http_upgrade;
        proxy_set_header Connection $connection_upgrade;

        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_buffering off;
        proxy_request_buffering off;
        proxy_socket_keepalive on;
        send_timeout 300s;
    }
}
