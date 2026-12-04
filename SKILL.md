---
name: server-https-frp
description: 在新服务器上安装 nginx 与基础软件、签发 SSL 证书、把域名解析到该服务器并配置 frps 内网穿透。当用户给一台新服务器要求装基础软件、绑域名、配 https 或配 frp 时使用。不用于已有系统的日常运维。
---

# 新服务器上线：基础软件 + 域名 + HTTPS + frps

用户丢来一台新服务器（IP、账号、密钥），要求把环境搭起来、域名指过来、上 HTTPS，并用 frp 把内网服务发布出去。全程在服务器上操作，输入只有下面几个变量。

## 先确认变量

| 变量 | 含义 | 示例 |
|---|---|---|
| `SERVER_IP` | 服务器公网 IP | 203.0.113.10 |
| `SSH_USER` | 登录用户 | root / ubuntu / ecs-user |
| `SSH_KEY` | 私钥本地路径 | ~/.ssh/id_ed25519 |
| `DOMAIN` | 完整域名 | nas.example.com |
| `ZONE` | 主域名（在哪个平台解析） | example.com |
| `BACKEND` | nginx 反代目标 | 127.0.0.1:8080 |
| `FRP_PORT` | frps 监听端口 | 47210 |
| `ALIYUN_PROFILE` | 有 DNS 权限的 AK profile（阿里云才需要） | default |
| `BANDWIDTH_PACKAGE` | 共享带宽包 ID（可选，有就挂上） | cbwp-xxxx |

缺项就问，不要猜。token 和面板密码每次现场生成：

```bash
openssl rand -hex 24      # frp token
openssl rand -base64 18   # dashboard 密码
```

## 0. 自动开通服务器（还没有机器时）

用户只有阿里云账号、没有现成服务器时，用 `scripts/provision-ecs.sh` 一条命令开出来。前提是已有一个带 ECS + VPC 全套权限的 profile（见 `references/aliyun-api.md` 的权限清单，**必须包含 EIP 与 DeleteInstance**）。

```bash
bash scripts/provision-ecs.sh ecs cn-hongkong ecs.e-c2m1.large \
  ubuntu_24_04_x64_20G_alibase_20261123.vhd ecs-key "22,80,443,47210" \
  nas-hk cbwp-j6c4tmr9adrxigx0l4kra
```

脚本会：查默认 VPC（交换机 ID 就在返回里）→ 复用或创建安全组 → 放行端口 → 查价 → DryRun → 正式下单（**不带公网 IP**）→ 轮询到 Running → 申请 EIP → 绑定实例 → 加入共享带宽 → 输出 EIP 地址。

### 选规格：先查价，别套用上次的

同地域同核心数价格能差 7 倍。香港实测（2026-12，抢占价）：

| 规格 | 元/h | 适用 |
|---|---|---|
| `ecs.e-c2m1.large`（2C1G） | 0.077 | nginx + frps 够用，**首选** |
| `ecs.e-c1m1.large`（2C2G） | 0.139 | 要稍多内存 |
| `ecs.t6-c1m1.large` | 0.180 | 突发型，不推荐 |
| `ecs.u1-c1m1.large`（2C2G） | 0.542 | 企业级，纯转发是浪费 |

下单前逐个候选跑一次 `DescribePrice` 比价，别默认沿用上批次的 `u1`。

**注意：`DescribePrice` 返回的 `SpotInstanceTypeOriginalPrice` 是抢占原价，不是实际账单。** 实际成交价要查 `DescribeSpotPriceHistory` 的 `SpotPrice`，通常只有原价的 1/10（香港 `e-c2m1.large` 原价 0.077、实际 0.009 元/h）。报成本时务必用实际成交价，否则会多报 8 倍。详见 `references/pitfalls.md` 第 23 条。

三个必须注意的点：

- 参数错误被拒时看 `error_code`：`Forbidden.RAM` 是缺权限，`DryRunOperation` 是通过
- 抢占式加 `--SpotDuration 1`，只保证首小时不被回收，长期服务别用
- 阿里云 Ubuntu 镜像默认用户可能是 **root**，开机后先探测 `root/ecs-user/ubuntu`，缺 `ecs-user` 就按 `references/aliyun-api.md` 第 4 节补建

### 为什么必须用 EIP 而不是自带公网 IP

`RunInstances` 带 `--InternetMaxBandwidthOut` 得到的是随实例的 NAT 公网 IP：释放即消失、不能换绑、进不了共享带宽。所以下单时**不传任何带宽参数**，创建后单独挂 EIP：

```bash
aliyun vpc AllocateEipAddress --region cn-hongkong --InternetChargeType PayByTraffic --Bandwidth 5 --Name nas-eip
aliyun vpc AssociateEipAddress --region cn-hongkong --AllocationId eip-xxx --InstanceId i-xxx --InstanceType EcsInstance
aliyun vpc AddCommonBandwidthPackageIp --region cn-hongkong --BandwidthPackageId cbwp-xxx --IpInstanceId eip-xxx
```

EIP 未绑定也计费，申请后立刻绑。已有 NAT 公网 IP 又不想重建时，用 `ecs:ConvertNatPublicIpToEip` 原地转换，IP 不变。

### SSH 连不上先别怀疑服务器

新机器 `Operation timed out` 时，先用第三方节点验证端口是否真的通：

```bash
curl -s "https://check-host.net/check-tcp?host=IP:22&max_nodes=4" -H 'Accept: application/json'
```

海外节点都在 0.3s 内连通 → 服务器没问题，是本机 Clash 分流。让 SSH 走本地代理：

```bash
ssh -o ProxyCommand='nc -X connect -x 127.0.0.1:7890 %h %p' root@IP
```

### 按需开机关机（只白天用）

用户只在白天访问、晚上不需要服务时，可以每天创建再删除，成本从常驻约 14 元/月降到约 **7 元/月**（实例+盘都按实际小时计费）。

```bash
# 早上
ECS_PASSWORD='xxx' RECORD_ID=2088253983516626944 \
  bash scripts/daily-up.sh
# 晚上（输出里会给 IID 和 ALLOC）
bash scripts/daily-down.sh i-xxxx eip-xxxx
```

三条硬约束，脚本已内置：

1. **证书只签一次**，存本地 `~/.frp-certs/`，每天上传。Let's Encrypt 同一域名 **7 天限 5 张**，每天重签第 6 天就会被拒。
2. **DNS TTL 600**，每天改 A 记录后有 0~10 分钟生效窗口，这段时间访问会失败。
3. **先删实例再释放 EIP**，顺序反了会出现中间态，且释放的 IP 可能被分给他人。

成本对照（香港 `e-c2m1.large` + 20G ESSD 盘，ESSD 单价 0.0184 元/h）：

| 模式 | 实例 | 系统盘 | 合计/月 |
|---|---|---|---|
| 常驻 24h | 6.48 元 | 13.24 元 | ≈19.7 元 |
| 按需 12h + 全删 | 3.24 元 | 6.62 元 | **≈9.9 元** |
| 按需 12h + 保留 EIP | 3.24 元 | 6.62 元 | ≈12 元（EIP 闲置费 2.2 元） |

**系统盘占三分之二的成本**，20G 已经是最小值（Ubuntu 镜像本身 20G，再小报 `InvalidSystemDiskSize.LessThanImageSize`）。想再省只能换更便宜的盘类型，但 `e` 系列只支持 `cloud_essd`。

注意：关机模式下 **NAS 无法访问**，frp 没有中转节点。

**`e` 系列不支持 `cloud_efficiency` 高效云盘**，只能用 `cloud_essd`，写错会直接报 `InvalidSystemDiskCategory.ValueNotSupported`。

### EIP 网段要挑：8.x 国内常不通

阿里云香港的 EIP 是随机分配的，不同网段对国内家宽连通性差异极大。实测 5 次分配结果：

```
8.210.180.246   不通
8.218.135.114   不通
8.217.81.168    不通
47.238.146.177  ✓
47.242.40.154   ✓
```

**每次分配有约 40% 概率落在 47 段**。`daily-up.sh` 已内置筛选：申请后检查前缀，不在 `47.238.` / `47.242.` 就立即释放重试，最多 15 次（实测平均 2~4 次命中）。

```bash
EIP_PREFIXES="47.238. 47.242."   # 默认值，留空表示不挑
EIP_MAX_TRY=15
```

判断某个 IP 国内是否可达，不能用海外节点测（海外全通），要在 NAS 或家里电脑上 `nc -zv IP 端口` 实测。

### 关机顺序：EIP 在共享带宽包内必须先移除
EIP 一旦加入共享带宽包，`ReleaseEipAddress` 会直接失败：

```
IncorrectEipStatus: Current elastic IP status does not support this operation.
```

正确顺序（`daily-down.sh` 已按此实现）：

```
1. RemoveCommonBandwidthPackageIp   移出共享带宽
2. UnassociateEipAddress            从实例解绑
3. DeleteInstance                   删除实例（盘一起释放）
4. ReleaseEipAddress                释放 EIP
5. DescribeEipAddresses / DescribeInstances 校验残留为 0
```

缺 `vpc:RemoveCommonBandwidthPackageIp` 权限时，第 1 步会 `Forbidden.RAM`，后面的释放必然失败，EIP 会一直卡在包里计费。这个权限容易漏配，因为申请和加入带宽都有权限、只有移除没有。

### 证书签发与续期（DNS 手动模式）

证书从没签过、或域名还没指向任何服务器时，用 DNS-01 手动验证，不需要起机器：

```bash
# 1. 发起，记下输出的 TXT 值
acme.sh --issue --dns -d 域名 --yes-I-know-dns-manual-mode-enough-go-ahead-please

# 2. 加 TXT 记录 _acme-challenge.<前缀>
aliyun alidns AddDomainRecord --profile default --DomainName <主域> \
  --RR "_acme-challenge.<前缀>" --Type TXT --Value "<TXT值>" --TTL 600

# 3. 确认权威 DNS 已生效
dig +short TXT _acme-challenge.<域名> @vip1.alidns.com

# 4. 完成签发
acme.sh --renew -d 域名 --yes-I-know-dns-manual-mode-enough-go-ahead-please

# 5. 证书保存在 <acme-home>/<域名>_ecc/fullchain.cer 和 .key
#    拷到本地 ~/.frp-certs/ 持久保存，之后每次开机器直接下发

# 6. 删掉临时 TXT 记录
aliyun alidns DeleteDomainRecord --profile default --RecordId <上面的RecordId>
```

手动模式的续期同样要走一遍（90 天一次）。想全自动续期就改用 `--dns dns_ali` 插件，需要 `Ali_Key`/`Ali_Secret` 和 `alidns:AddDomainRecord` 权限。

注意 macOS 上 acme.sh 会报 `Cannot parse _ssldate2time`，这是 BSD date 的兼容性警告，不影响证书签发和有效期。

## 一键部署（优先走这条）

确认变量后，把脚本传到服务器一次跑完，跳过下面 2–7 步：

```bash
scp -i "$SSH_KEY" scripts/bootstrap.sh scripts/issue-cert.sh \
    scripts/frps.toml.tpl scripts/nginx-site.conf.tpl "$SSH_USER@$SERVER_IP:/tmp/"
ssh -i "$SSH_KEY" "$SSH_USER@$SERVER_IP" \
    "sudo bash /tmp/bootstrap.sh $DOMAIN <邮箱> $FRP_PORT $REMOTE_PORT http <内网端口>"
```

脚本依次完成：装基础软件 → 装 frps → 渲染配置并起服务 → 配 nginx 反代 → 放自签证书占位 → 签发正式证书 → 打印 token、面板密码和客户端 frpc 配置（写到 `/root/frpc.toml`）。

跑完只需做两件事：改 DNS（第 5 步）、把 `/root/frpc.toml` 拷到内网机器并改 `localPort`（第 8 步）。

脚本失败或需要手工微调时，再按下面逐步执行。逐项核对用 `references/checklist.md`。

## 1. 环境摸底

```bash
ssh -o StrictHostKeyChecking=accept-new -i "$SSH_KEY" "$SSH_USER@$SERVER_IP" \
  'cat /etc/os-release | head -2; uname -m; nproc; free -h | head -2; df -h / | tail -1; sudo -n true && echo SUDO_OK'
```

确认包管理器（apt / dnf）、架构（amd64 / arm64）、sudo 是否免密。sudo 要密码就先向用户要。

## 2. 安装基础软件

Debian/Ubuntu：

```bash
sudo apt-get update -y
sudo apt-get install -y nginx curl tar openssl ca-certificates
```

RHEL 系用 `dnf install -y nginx ...`。装完 `systemctl enable --now nginx`，并确认 `curl -sI http://127.0.0.1` 有响应。

如果系统自带 frps 包，先卸载，避免和手装版本冲突。

## 3. 放行端口

云厂商安全组入方向需要：`443/tcp`（必须）、`80/tcp`（要 HTTP-01 或 http 跳转时）、`FRP_PORT/tcp`。

同时检查服务器自身防火墙（`ufw status` / `firewall-cmd --list-ports`），别只改一边。

只看到 `ss -lntp` 有监听不代表外部可达，必须从公网验证：

```bash
nc -zv "$SERVER_IP" 443
```

## 4. 域名解析

阿里云（其他平台让用户在控制台手动加 A 记录）：

```bash
aliyun alidns DescribeDomainRecords --DomainName "$ZONE" --profile "$ALIYUN_PROFILE" --PageSize 50
```

- 新增或更新 `DOMAIN` 的 A 记录为 `SERVER_IP`，TTL 600
- **删掉该域名下所有 AAAA 记录**，残留的 `fe80::` 之类会让手机优先走 IPv6 卡死
- 检查同一域名是否被 DDNS 自动维护（看 `DescribeRecordLogs`），有就提醒用户先关掉，否则会覆盖你的修改

验证查权威 DNS，别只查本地缓存：

```bash
dig +short "$DOMAIN" A @vip1.alidns.com
```

## 5. 签发 SSL 证书

```bash
bash scripts/issue-cert.sh "$DOMAIN" "$EMAIL" http   # 80 可用
bash scripts/issue-cert.sh "$DOMAIN" "$EMAIL" alpn   # 只开了 443
```

脚本会把证书装到 `/etc/nginx/ssl/`。http 模式用 webroot，不停服务；alpn 模式需要临时停 nginx 让出 443。装完确认：

```bash
openssl x509 -in /etc/nginx/ssl/$DOMAIN.fullchain.pem -noout -subject -dates
```

## 6. nginx 站点

以 `scripts/nginx-site.conf.tpl` 渲染到 `/etc/nginx/conf.d/$DOMAIN.conf`（占位符 `{{DOMAIN}}`、`{{BACKEND}}`）。模板已含 WebSocket 升级、大文件上传、ACME 验证目录。改完 `nginx -t && systemctl reload nginx`。

## 7. 安装 frps

```bash
FRP_VER=0.72.0
curl -fL -o /tmp/frp.tgz "https://ghfast.top/https://github.com/fatedier/frp/releases/download/v${FRP_VER}/frp_${FRP_VER}_linux_amd64.tar.gz"
tar xzf /tmp/frp.tgz -C /tmp
sudo install -d /usr/local/frp
sudo install -m 755 "/tmp/frp_${FRP_VER}_linux_amd64/frps" /usr/local/frp/frps
```

用 `scripts/frps.toml.tpl` 渲染 `/usr/local/frp/frps.toml`，然后：

```bash
sudo /usr/local/frp/frps verify -c /usr/local/frp/frps.toml
```

写 systemd 单元（`Restart=always`、`ExecStart=/usr/local/frp/frps -c /usr/local/frp/frps.toml`），`enable --now`。

三个关键配置：`proxyBindAddr = "127.0.0.1"`（转发端口不对公网暴露）、`transport.tls.force = true`、`webServer.addr = "127.0.0.1"`（面板只走 SSH 隧道）。

**`transport.tcpMux` 必须与客户端一致**，默认 `true`。若有大文件上传/下载，两端都设 `false`——yamux 窗口只有 256KB，跨境吞吐被压在 `256KB ÷ RTT`（约 40Mbps），此时加带宽完全无效。只改一端会让客户端报 `EOF`、服务端报 `invalid protocol version`。

## 8. 客户端 frpc

用 `scripts/frpc.toml.tpl` 渲染后交给用户放到内网机器上。**最容易漏的是 `[[proxies]]` 段**：只填 serverAddr 和 token 时，frps 面板会显示 `clientCounts: 1` 但 `proxies: []`，访问报 502。

如果内网服务开了强制 HTTPS 跳转，`localPort` 要填它的 HTTP 端口，否则代理会循环。

## 9. 验证

```bash
# frps 在线且代理已注册
curl -s -u admin:"$DASHBOARD_PWD" http://127.0.0.1:7500/api/proxy/tcp
# 本机反代
curl -sI -H "Host: $DOMAIN" https://127.0.0.1/ --insecure | head -1
# 公网 TLS + 响应
openssl s_client -connect "$DOMAIN:443" -servername "$DOMAIN" </dev/null 2>/dev/null | grep "Verify return code"
curl -sI "https://$DOMAIN/" | head -1
```

三项都返回 200 才算完成。本机 curl 失败但服务器侧正常时，先怀疑本机代理（Clash 等），不要改服务器。

## 常见问题

| 现象 | 原因 |
|---|---|
| 502 Bad Gateway | frpc 没注册代理，或 BACKEND 端口填错 |
| clientCounts=1 但 proxies 为空 | frpc 漏写 `[[proxies]]` |
| 手机打不开、电脑正常 | 残留 AAAA / 手机 DNS 缓存 / 路由器劫持，先用 4G 测 |
| 用一段时间自己坏了 | DDNS 把 A 记录改回旧 IP |
| 本机 curl 报 RST 或 000 | 本机代理劫持，与服务器无关 |
| SSH `Operation timed out`，但 check-host 多节点秒通 | 本机 Clash 分流，用 `ProxyCommand` 走本地代理 |
| `sshpass` + heredoc 报 `Permission denied` 反复三次 | heredoc 占了 stdin，不是密码错，改 scp 传脚本执行 |
| `nginx -t` 报 `SSL_CTX_set_cipher_list("PROFILE=SYSTEM") failed` | Ubuntu 不认 RHEL 写法，换显式 `ssl_ciphers` 列表 |
| 抢占式价格比上次贵好几倍 | 规格套用了 `u1`，同地域 `e` 系列只要 1/7 |
| EIP 能申请但不能绑定 | 缺 `vpc:AssociateEipAddress` / `vpc:AddCommonBandwidthPackageIp` |
| `--RegionId value "cn-hongkong" is not allowed` | RAM 策略里的 `acs:RequestedRegion` 地域条件卡住 |
| 续期后短暂 502 | alpn 模式停过 nginx，几秒后自愈 |
| frpc 报 `dial tcp IP:端口: i/o timeout`，但海外节点探测端口秒通 | 国内运营商到该 IP 段不通，**换 EIP 网段**（如 `8.210.x`→`47.238.x`），不要重装服务器 |
| frps 显示 `clientCounts: 1` 但 `proxies: []` | 飞牛等客户端要单独「添加代理」，不是只改服务器地址 |
| 查 CDT 流量报 `NoPermission` | 权限加错了 RAM 子用户，先用 `aliyun sts GetCallerIdentity` 确认身份 |
| `aliyun cdt` 报 not a valid product | CLI 不内置 CDT，用 Python SDK `alibabacloud_cdt20210813` |
| frpc 报 `connect to server error: EOF` | TCP 通了被服务器关闭，多半是 `tcpMux` 两端不一致 |
| 带宽加到 200M 上传还是只有几十 M | `tcpMux` 的 256KB 窗口卡住，关两端 tcpMux + 开 BBR |
| 关 tcpMux 后刷 `work connection pool is full` | 改**客户端** `transport.poolCount`（默认 5），改 frps 的 maxPoolCount 无效 |
| 下载/上传只有 5~6 MB/s，带宽却空闲 | 家宽上行 30~50Mbps 是硬上限，云侧加带宽无效 |
| 大文件传输 CPU 很高 | 关掉 `useCompression`（已压缩文件无收益）和重复的 `useEncryption` |
| 看视频卡、每 30 秒断一次、浏览器报 `ERR_HTTP2_PROTOCOL_ERROR` | nginx 把 `Connection` 硬编码成 `"upgrade"`，普通 Range 请求被后端当畸形升级请求掐断；改用 `map $http_upgrade $connection_upgrade`，并去掉 `http2` |
| 删实例报 `IncorrectInstanceStatus`，但实例明明是 Running | 抢占式实例运行中删除要加 `--Force true`；`Forbidden.RAM` 才是权限问题 |
| 443 握手成功但页面一直转圈，各服务都显示 active | 隧道 TCP 假活，`ss -tin` 看到 `rto:65536 backoff` / `lastrcv` 是几百秒前，`systemctl restart frps` 即可 |
| 以为开了 BBR 其实没开 | Ubuntu 的 `10-bufferbloat.conf` 用 `-` 禁用了 qdisc，且没配 congestion_control，需自建 `/etc/sysctl.d/99-bbr.conf` |
| 视频卡但网页正常 | 先在服务器上拉静态大文件对比：静态 5-6MB/s 而媒体 0.1MB/s，问题在 NAS 应用层（飞牛远程播放码率限制），不是网络 |
| 媒体流恒定卡在 ~1Mbps 且换 IP 无变化 | 文件多半挂在网盘（夸克/阿里云盘/115）上，非会员被限速 1Mbps；转存到 NAS 本地盘再播 |
| 假活反复出现 | 已装 frp-health.sh 分钟级自愈；不要改回 tcpMux=true，会请回上传卡死的老问题 |

详细记录见 `references/pitfalls.md`。

## 交付

给用户的清单：域名、证书到期日、frps 面板地址（仅本机，需 SSH 隧道）、面板密码、客户端 frpc 配置、以及需要人工确认的安全组端口。

## 配套文件

- `scripts/provision-ecs.sh` —— 自动开通阿里云 ECS（默认 VPC、安全组、DryRun、下单、取 IP）
- `scripts/daily-up.sh` —— 按需开机：建实例 → 申请 EIP → 绑 DNS → 部署 → 下发证书
- `scripts/daily-down.sh` —— 按需关机：解绑并释放 EIP → 删除实例
- `scripts/bootstrap.sh` —— 一键完成服务器端全部初始化，执行后打印 token 与面板密码
- `scripts/issue-cert.sh` —— 单独签发证书（http / alpn 两种模式）
- `scripts/*.tpl` —— frps、nginx、frpc 配置模板
- `references/checklist.md` —— 下单到交付的逐项核对清单
- `references/aliyun-api.md` —— 阿里云 API 权限、参数与错误码速查
- `references/pitfalls.md` —— 实战踩坑记录
