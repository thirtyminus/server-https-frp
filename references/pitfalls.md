# 通用踩坑记录

以下是这套"云服务器 + 域名 + HTTPS + frp"架构实际踩过的坑，按排查成本排序。

## 1. 本机代理会伪造"服务器挂了"

Clash 等 TUN 模式会劫持本机流量，curl 报 `Connection reset` 或返回 `000`。判断方法：

- 服务器本机 `curl -H "Host: 域名" https://127.0.0.1 --insecure` 正常
- 公网 `openssl s_client -connect 域名:443 -servername 域名` 正常
- 只有本机 curl 失败

→ 是本机代理问题。给该域名加 `DIRECT` 规则，不要动服务器。

## 2. 安全组"开了"其实没开

`ss -lntp` 只能证明监听，不能证明可达。三级验证：

```bash
ss -lntp | grep :443
curl -sI https://127.0.0.1 --insecure
nc -zv SERVER_IP 443      # 从公网
```

第三层不通就是安全组，注意规则要绑在实例所在的安全组上。

## 3. 残留 AAAA 记录导致手机卡死

域名下若有 `fe80::` 之类链路本地地址，手机会优先尝试 IPv6 超时。部署时必查：

```bash
for d in 223.5.5.5 119.29.29.29 114.114.114.114 8.8.8.8 1.1.1.1; do
  dig +short 域名 AAAA @$d
done
```

全部为空才干净。服务器没有可用 IPv6 时不要加 AAAA。

## 4. DDNS 会把解析改回去

家宽/内网设备上的 DDNS 客户端会持续把域名指向家庭 IP。表现是"配好能用，过一段自己坏了"。

```bash
aliyun alidns DescribeRecordLogs --DomainName 主域名 --profile default --PageSize 20
```

看到同一记录反复 `UPDATE` 到 `39.x/100.64.x` 之类地址就是 DDNS，让用户关掉。

## 5. 家庭宽带的 CGNAT 让 IP 白名单失效

移动/联通的"假公网"是运营商共享 NAT：出口 IP 会变，且同片区用户共用。所以不要用 iptables 绑家庭 IP 做白名单。改用「高位端口 + `transport.tls.force` + 48 位随机 token」，frpc 主动出站即可穿透。

## 6. 80 未开只能用 alpn

- 80 可用 → HTTP-01（webroot），不停服务，推荐
- 只有 443 → `--alpn`，签发和续期都要 `pre-hook` 停 nginx、`post-hook` 启 nginx，续期时服务中断几秒

大陆未备案域名访问 80/443 可能被云厂商拦截，需提前和用户确认。

## 7. frpc 连上但没有代理

frps 面板 `clientCounts: 1`，但 `proxies: []`、访问 502。原因是 frpc 只填了连接信息，漏写：

```toml
[[proxies]]
name = "xxx"
type = "tcp"
localIP = "127.0.0.1"
localPort = 内网端口
remotePort = 服务器映射端口
```

图形化 frp 客户端也要在界面里单独加转发规则。

## 8. 后端强制 HTTPS 会循环

内网服务（飞牛、群晖、部分管理面板）开启强制 HTTPS 跳转时，nginx 代理到它的 HTTPS 端口会 301 回自己。`localPort` 应指向 HTTP 端口。

## 9. tcpMux 是否生效的实证方法

配置没写不代表没开，v0.50+ 默认 `true`。实证：`ss -tnp | grep FRP_PORT` 只有 **1 条** established，而代理有大流量，说明复用同一条连接，mux 已开。

## 10. 先看访问日志再猜

```bash
sudo awk '{print $1}' /var/log/nginx/access.log | sort | uniq -c | sort -rn | head
```

用户设备 IP 完全没出现，说明请求没出用户局域网，方向应转向 DNS、路由器或代理，而不是继续改服务器。

## 11. nginx 版本决定 http2 写法

Ubuntu 24.04 官方源装的是 **nginx 1.24**，它不认识 `http2 on;` 这个指令（1.25.1 才引入），配置校验会直接失败：

```
unknown directive "http2" in /etc/nginx/conf.d/xxx.conf
```

在 1.24 上必须写成一行：

```nginx
listen 443 ssl http2;
```

这条在 1.25.1+ 仍可用（只是有 deprecated 警告），所以模板统一用这种写法兼容性最好。

## 12. 脚本里的变量分词（zsh vs bash）

把一组参数存进变量再拼接，在 zsh 里不会自动分词，整串会被当成一个参数：

```bash
P="--profile ecs --RegionId cn-qingdao"
aliyun ecs DescribeInstances $P --PageSize 1
# 报错：'--profile ecs --RegionId cn-qingdao' is not a valid parameter
```

要么直接展开写全，要么用数组（`A=(aliyun --profile ecs ...); "${A[@]}" ...`），要么在 zsh 里用 `${=P}`。写在脚本里时用数组最稳。

## 13. 阿里云镜像默认用户不一定是 root 或 ecs-user

同一家云、同一个 Ubuntu 大版本，不同镜像批次的默认登录用户可能不同。遇到过只有 `root` 可用、`ecs-user` 根本没创建的情况。

开机后第一件事就是探测：

```bash
for u in root ecs-user ubuntu; do
  ssh -o BatchMode=yes -i key $u@IP 'echo OK' 2>&1 | tail -1
done
```

别默认 `ecs-user` 一定存在。
