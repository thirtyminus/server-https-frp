# frpc 配置模板。占位符：{{SERVER_IP}} {{FRP_PORT}} {{FRP_TOKEN}} {{PROXY_NAME}} {{LOCAL_PORT}} {{REMOTE_PORT}}
# 放到内网机器上（例如 /opt/frp/frpc.toml）
# 注意：只有 serverAddr/token 而没有 [[proxies]] 段时，frps 显示客户端在线但 proxies 为空，访问 502

serverAddr = "{{SERVER_IP}}"
serverPort = {{FRP_PORT}}

[auth]
method = "token"
token = "{{FRP_TOKEN}}"

[transport]
tls.enable = true
tcpMux = true

[[proxies]]
name = "{{PROXY_NAME}}"
type = "tcp"
localIP = "127.0.0.1"
localPort = {{LOCAL_PORT}}
remotePort = {{REMOTE_PORT}}

# systemd 单元示例：
# [Unit] Description=frpc  After=network-online.target
# [Service] Type=simple  Restart=always  RestartSec=5
#   ExecStart=/opt/frp/frpc -c /opt/frp/frpc.toml
# [Install] WantedBy=multi-user.target
