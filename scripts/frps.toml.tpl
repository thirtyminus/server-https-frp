# frps 配置模板。占位符：{{FRP_PORT}} {{FRP_TOKEN}} {{DASHBOARD_PWD}}
# 渲染到 /usr/local/frp/frps.toml，先 frps verify -c 再 systemctl restart frps

bindPort = {{FRP_PORT}}

# 转发端口只监听本机，公网必须经 nginx 进入
proxyBindAddr = "127.0.0.1"

[transport]
tcpMux = true
# 强制 frpc 使用 TLS
tls.force = true

[auth]
method = "token"
token = "{{FRP_TOKEN}}"

[webServer]
addr = "127.0.0.1"
port = 7500
user = "admin"
password = "{{DASHBOARD_PWD}}"

[log]
to = "/var/log/frps.log"
level = "info"
maxDays = 7
