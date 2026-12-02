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
    # nginx 1.25.1 之前用这条；1.25.1+ 也可用，只是会有 deprecated 警告
    # 若用 1.25.1+ 想消除警告，改成两行：listen 443 ssl;  +  http2 on;
    listen 443 ssl http2;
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
