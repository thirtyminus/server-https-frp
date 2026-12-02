# frps 配置模板。占位符：{{FRP_PORT}} {{FRP_TOKEN}} {{DASHBOARD_PWD}}
# 渲染到 /usr/local/frp/frps.toml，先 frps verify -c 再 systemctl restart frps

bindPort = {{FRP_PORT}}

# 转发端口只监听本机，公网必须经 nginx 进入
proxyBindAddr = "127.0.0.1"

[transport]
# 必须与 frpc.toml 的 [transport] tcpMux 一致，否则客户端报 EOF、
# 服务端 debug 日志报 "accept new mux stream error: invalid protocol version"
# 有大文件传输时设 false：yamux 窗口 256KB，跨境吞吐被限制在 窗口/RTT（约 40Mbps）
tcpMux = false
# 关闭 tcpMux 后连接不再复用，每个请求都要新建 work conn。
# 默认 maxPoolCount=5 很快被撑满，客户端日志刷
#   "work connection pool is full, discarding"
maxPoolCount = 200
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
