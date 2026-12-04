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

## 14. `ssl_ciphers PROFILE=SYSTEM` 在 Ubuntu 上直接炸

RHEL/CentOS 系的写法，Ubuntu 24.04 的 OpenSSL 3 不认识，`nginx -t` 报：

```
SSL_CTX_set_cipher_list("PROFILE=SYSTEM") failed (SSL: error:0A0000B9:SSL routines::no cipher match)
```

Ubuntu/Debian 上改用显式套件：

```nginx
ssl_ciphers ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305;
```

TLS1.3 的套件不受这行控制，所以不必列。

## 15. `sshpass` 与 heredoc 抢 stdin，报密码错

用 `sshpass -p xxx ssh host 'bash -s' <<EOF ... EOF` 传脚本时，stdin 被 heredoc 占用，ssh 拿不到 sshpass 送来的密码，表现为：

```
Permission denied, please try again.  (反复三次)
root@IP: Permission denied (publickey,password).
```

**不是密码错。** 改成本地写脚本 → `scp` 上传 → `ssh 'bash /tmp/x.sh'`，或者 `ssh host 'bash -c "$(cat script)"'`。

## 16. SSH 超时但服务器完全正常：先用第三方节点验证

本机 Clash TUN 会把到新 IP 的流量丢进不通的分支，SSH 表现为 `Operation timed out`，很容易误判成"机器没起来 / 安全组没开"。

用第三方多节点验证端口：

```bash
curl -s "https://check-host.net/check-tcp?host=IP:22&max_nodes=4" -H 'Accept: application/json'
# 取 request_id 后
curl -s "https://check-host.net/check-result/<request_id>"
```

若 4 个海外节点都在 0.3s 内连通，说明服务器侧完好，问题在本机。此时让 SSH 走本地代理：

```bash
ssh -o ProxyCommand='nc -X connect -x 127.0.0.1:7890 %h %p' root@IP
```

## 17. 抢占式规格选错，价格差 7 倍

同一地域、同样 2 核，不同实例族价格能差一个数量级（香港实测售价，2026-12）：

| 规格 | 抢占价 元/h |
|---|---|
| `ecs.e-c2m1.large`（2C1G，经济型） | **0.077** |
| `ecs.e-c1m1.large`（2C2G，经济型） | 0.139 |
| `ecs.t6-c1m1.large`（突发型） | 0.180 |
| `ecs.u1-c1m1.large`（2C2G，企业级） | 0.542 |

只跑 nginx + frps，`e` 系列足够，别默认套用上次的 `u1`。下单前务必按候选规格逐个查价：

```bash
aliyun ecs DescribePrice --RegionId cn-hongkong --InstanceType ecs.e-c2m1.large \
  --ImageId <镜像> --PriceUnit Hour --SpotStrategy SpotAsPriceGo \
  --ResourceType instance --Amount 1 \
  --SystemDisk.Category cloud_essd --SystemDisk.Size 40
```

`DescribePrice` 必须带 `--SystemDisk.Category`，否则报 `InvalidSystemDiskCategory`。

## 18. RAM 用户的权限是"问一次补一次"，先列全清单

只给了创建类权限时，会出现"能开机、不能删机、不能绑 EIP"的半瘫状态。一次性给足：

```json
{
  "Version": "1",
  "Statement": [{
    "Effect": "Allow",
    "Action": [
      "ecs:RunInstances", "ecs:DescribeInstances", "ecs:DeleteInstance",
      "ecs:DescribeImages", "ecs:DescribePrice", "ecs:DescribeKeyPairs",
      "ecs:CreateSecurityGroup", "ecs:DescribeSecurityGroups",
      "ecs:AuthorizeSecurityGroup", "ecs:DescribeSecurityGroupAttribute",
      "ecs:ConvertNatPublicIpToEip", "ecs:RunCommand",
      "vpc:DescribeVpcs", "vpc:DescribeEipAddresses",
      "vpc:AllocateEipAddress", "vpc:AssociateEipAddress",
      "vpc:UnassociateEipAddress", "vpc:ReleaseEipAddress",
      "vpc:AddCommonBandwidthPackageIp", "vpc:DescribeCommonBandwidthPackages"
    ],
    "Resource": "*"
  }]
}
```

注意 `vpc` 和 `ecs` 是**两个产品**，EIP 相关全部走 `vpc:` 前缀；只有 `DescribeEipAddresses` 在 ecs 侧也有同名接口。

还有一个隐蔽陷阱：策略里若写了 `acs:RequestedRegion` 条件，CLI 会报

```
--RegionId value "cn-hongkong" is not allowed  (did_you_mean: cn-beijing)
```

这是**策略地域条件**卡住，不是参数写错。

## 19. 不要用"分配公网 IP"，直接 EIP + 共享带宽

`RunInstances` 里传 `--InternetMaxBandwidthOut 50 --InternetChargeType PayByTraffic` 得到的是**随实例的 NAT 公网 IP**：释放实例即消失、不能换绑、不能进共享带宽。

正确做法是**创建时不带公网 IP，再单独挂 EIP**：

```bash
# 1. 下单时不传带宽参数，实例只有内网
aliyun ecs RunInstances ... --InstanceType ecs.e-c2m1.large ...

# 2. 申请 EIP（按量）
aliyun vpc AllocateEipAddress --region cn-hongkong \
  --InternetChargeType PayByTraffic --Bandwidth 5 --Name nas-eip
# → AllocationId=eip-xxx  EipAddress=8.210.x.x

# 3. 绑定到实例
aliyun vpc AssociateEipAddress --region cn-hongkong \
  --AllocationId eip-xxx --InstanceId i-xxx --InstanceType EcsInstance

# 4. 加入共享带宽包（之后不再单独收 EIP 带宽费）
aliyun vpc AddCommonBandwidthPackageIp --region cn-hongkong \
  --BandwidthPackageId cbwp-xxx --IpInstanceId eip-xxx
```

EIP **未绑定时也计费**，申请后要立刻绑定。若实例已经开了 NAT 公网 IP 且不想重建，可用 `ecs:ConvertNatPublicIpToEip` 原地转换，IP 不变。

## 20. 一台 nginx 用 SNI 跑多个域名，各用各的证书

443 可以同时承载多个域名，靠客户端 SNI 分流，每个 `server` 块配自己的 `ssl_certificate`，互不干扰：

```nginx
server { listen 443 ssl http2; server_name a.example.com; ssl_certificate /etc/nginx/ssl/a.fullchain.pem; ... }
server { listen 443 ssl http2; server_name b.example.com; ssl_certificate /etc/nginx/ssl/b.fullchain.pem; ... }
```

验证每个域名拿到的是自己的证书：

```bash
for d in a.example.com b.example.com; do
  echo | openssl s_client -connect 127.0.0.1:443 -servername $d 2>/dev/null | openssl x509 -noout -subject
done
```

若某个域名返回的是**别人的 CN**，说明它没有独立 `server` 块，回落到了第一个 443 块。

## 21. 换 EIP 网段解决"客户端连不上服务器"

**这是最容易被误判成"服务器没配好"的坑。**

现象：frpc 日志刷

```
connect to server error: dial tcp x.x.x.x:47210: i/o timeout
```

而服务器侧 `ss -lntp` 监听正常、安全组放行 `0.0.0.0/0`、第三方海外节点探测端口秒通。此时**不是服务器问题，是国内运营商到该 IP 段的路由问题**。

阿里云香港不同 EIP 网段对国内家宽的连通性差异极大（实测 2026-12）：

| 网段 | 国内家宽 | 海外节点 |
|---|---|---|
| `8.210.x.x` | **不通（i/o timeout）** | 全通 0.2s |
| `47.238.x.x` | 通 | 全通 0.25s |

判断方法：用第三方节点探测端口，若海外全通而客户端超时，就是链路问题：

```bash
curl -s "https://check-host.net/check-tcp?host=IP:PORT&max_nodes=4" -H 'Accept: application/json'
curl -s "https://check-host.net/check-result/<request_id>"
```

解决：**重新申请 EIP，换一个网段**。EIP 可以随时解绑释放，域名和证书都不用动（Let's Encrypt 证书绑域名不绑 IP，换 IP 后只需更新 A 记录）：

```bash
aliyun vpc UnassociateEipAddress --region cn-hongkong --AllocationId eip-old
aliyun vpc ReleaseEipAddress     --region cn-hongkong --AllocationId eip-old
aliyun vpc AllocateEipAddress    --region cn-hongkong --InternetChargeType PayByTraffic --Bandwidth 5 --Name eip-new
aliyun vpc AssociateEipAddress   --region cn-hongkong --AllocationId eip-new --InstanceId i-xxx --InstanceType EcsInstance
aliyun vpc AddCommonBandwidthPackageIp --region cn-hongkong --BandwidthPackageId cbwp-xxx --IpInstanceId eip-new
```

换完立刻改 A 记录，`dig +short 域名 A @vip1.alidns.com` 确认生效即可。

**不要在这上面浪费时间重装 nginx、重配 frps、改安全组**——那些都跟这个现象无关。

### 补充：能不能「按 IP 找回」上次那个好 IP？

可以，但按需每天启停不合适。阿里云提供了 `AllocateEipAddressPro`（控制台叫「申请特定 EIP」）：

```bash
aliyun vpc AllocateEipAddressPro --region cn-hongkong \
  --IpAddress 47.242.38.105 --InstanceChargeType PostPaid \
  --InternetChargeType PayByTraffic --Bandwidth 5
```

限制与成本（实测 2026-12）：

| 项 | 值 |
|---|---|
| 额度 | **每月 20 次**（账号级），超限只能随机申请 |
| 可找回范围 | 只能找回**自己 7 天内用过**、且当前没被别人占用的 IP |
| 费用 | 与随机申请同价；失败不额外收费 |

对「每天关机、早上开机」的场景，20 次/月只够 20 天，必然不够用，所以**本项目不采用**，继续用随机申请 + 按网段前缀筛选（`EIP_PREFIXES="47.238. 47.242."`）的方案。

另一个看似更省事的做法是**保留 EIP 不释放**，这样 IP 永久固定、DNS 也不用改。代价是香港 EIP 保有费 **0.04 元/小时/个**，只在未绑定 ECS 时收；按每晚闲置 12 小时算约 **0.48 元/天、14 元/月**，对按需场景不划算。

结论：**按需启停就老老实实每天释放、每天挑段**，多试几次的成本远低于以上两种方案。

## 22. 飞牛内置 FRP 客户端要单独"添加代理"

飞牛 fnOS 的「设置 → 远程访问 → FRP」有四个标签：服务器 / 添加代理 / 配置文件 / 日志。

改服务器地址只是换连接目标，**转发规则要在「添加代理」里单独建**，否则 frps 面板显示 `clientCounts: 1` 但 `proxies: []`，访问 502：

| 字段 | 值 |
|---|---|
| 代理名称 | `fnos-web` |
| 类型 | TCP |
| 本地 IP | `127.0.0.1` |
| 本地端口 | `5666`（飞牛 Web 端口） |
| 远程端口 | `15666`（与 nginx `proxy_pass` 保持一致） |

排障先看「日志」标签，`i/o timeout` 是链路问题，`token mismatch` 是密码问题，`login to server success` 之后才是代理规则问题。

## 23. `DescribePrice` 的抢占价是"原价"，不是实际账单

**最容易把用户带偏的一个字段。**

```bash
aliyun ecs DescribePrice --SpotStrategy SpotAsPriceGo ...
# 返回 SpotInstanceTypeOriginalPrice: 0.077
```

这个 `0.077` 是**抢占原价（封顶参考价）**，不是实际扣费价。实际按市场供需成交，通常低一个数量级。真实成交价要用另一个接口：

```bash
aliyun ecs DescribeSpotPriceHistory --RegionId cn-hongkong --ZoneId cn-hongkong-c \
  --InstanceType ecs.e-c2m1.large --NetworkType vpc
# SpotPriceType[].SpotPrice = 实际成交价；OriginPrice = 原价
```

实测（香港，2026-12-02）：

| 规格 | 配置 | 原价 | **实际成交价** | 月成本 |
|---|---|---|---|---|
| `ecs.e-c1m1.small` | 1C1G | 0.077 | **0.007** | ≈5 元 |
| `ecs.e-c2m1.large` | 2C1G | 0.077 | **0.009** | ≈6.5 元 |
| `ecs.n1.tiny` | 1C1G（老共享型） | 0.105 | **0.011** | ≈7.9 元 |
| `ecs.u1-c1m1.large` | 2C2G | 0.542 | 视时段 | ≈12 元起 |

给用户报成本时必须用 `SpotPrice`，否则会报出 8 倍的数字，用户会以为你算错了。

**而且只报 `SpotPrice` 同样会偏低**——它不含系统盘。网页购买页的「当前配置市场价格（总价）」= 实例成交价 + 系统盘 + 带宽，这才是用户实际会付的钱。报给用户的必须是总价，并注明构成。实测 `n1.tiny`：

```
实例成交价 (SpotPrice)     0.011 元/时
系统盘 40G (按量)         ≈ 0.019 元/时
────────────────────────────────────
总价                      0.0305 元/时   ← 与网页显示一致
```

自检口诀：**报总价、注构成、说清楚含不含盘和带宽**。只报实例价会让用户以为你算错了。

另外两点：

- 抢占价**随时浮动**，网页上看到的和 API 查到的、不同小时查到的都可能不同，属于正常
- `n1` 系老规格只支持 `cloud_efficiency` / `cloud_ssd` 系统盘，用 `cloud_essd` 询价会报 `InvalidInstanceType.NotSupportDiskCategory`，容易误判成"下架无货"
- `DescribeZones` 返回的 `AvailableInstanceTypes` 列表**不完整**（不含 n1 系），不能用它判断某规格是否存在，要用 `DescribePrice` 实测

## 24. CDT 流量：只记地域，海外 200GB 免费

用户问「流量走国内还是国外」时，答案是**只看服务器所在地域**。香港 ECS 的所有公网出流量（含 frpc 隧道到内网）全部记在 `cn-hongkong`，不会出现「国内流量」条目。

免费额度按地域区分：

| 方向 | 每月免费额度 |
|---|---|
| 海外地域（香港等） | **200 GB** |
| 中国内地地域 | **20 GB** |

不要看到控制台出现「中国内地」字样就以为流量走国内，那只是产品说明文案。

### 查询方法：aliyun CLI 没有 cdt 产品

CLI 3.5.4 及目前 brew 最新版都不内置 CDT，`aliyun cdt` 会报 `not a valid command or product`。用 Python SDK：

```bash
pip3 install alibabacloud_cdt20210813 alibabacloud_tea_openapi
```

```python
from alibabacloud_tea_openapi import models as open_api_models
from alibabacloud_cdt20210813.client import Client
from alibabacloud_cdt20210813 import models

conf = open_api_models.Config(access_key_id=AK, access_key_secret=SK)
conf.endpoint = 'cdt.aliyuncs.com'
c = Client(conf)

c.get_cdt_service_status()           # {'Enabled': True} 服务是否开通
c.get_cdt_internet_service_status()  # 互联网服务是否开通

# 各地域已用流量（单位：字节）
c.list_cdt_internet_traffic(models.ListCdtInternetTrafficRequest())

# 流量阶梯（必须带 business_region_id）
c.list_cdt_traffic_tiers(models.ListCdtTrafficTiersRequest(business_region_id='cn-hongkong'))
```

返回结构：

```
TrafficDetails[].BusinessRegionId   地域
              [].ProductTrafficDetails[]  按产品拆分（cbwp / publicip）
              [].TrafficTierDetails[]     落在哪个阶梯
```

### 权限容易加错用户

同一个账号下多个 RAM 子用户权限完全不同。本例中：

- `default`（zhengshu）：只有 DNS 权限，查 CDT 全部 403
- `ecs`（create-ecs）：有 ECS/VPC/CDT 权限

报 `NoPermission` 且 `AccessDeniedDetail.AuthAction` 明确指出缺哪个 Action 时，先用 `aliyun sts GetCallerIdentity` 确认当前 AK 到底是谁，再去对应子用户加权限。反复在错误的用户上加策略是白费功夫。

需要的最小权限：

```
cdt:GetCdtServiceStatus
cdt:GetCdtInternetServiceStatus
cdt:ListCdtInternetTraffic
cdt:ListCdtTrafficTiers
cdt:ListCdtProducts
```

## 25. tcpMux 必须两端一致，只改一边会 EOF

**改 `tcpMux` 一定要同时改 frps 和 frpc，否则直接连不上。**

现象：客户端每 10 秒重试一次，全部失败：

```
[client/service.go:369] try to connect to server...
[client/service.go:380] connect to server error: EOF
```

`EOF` 而不是 `timeout` 说明 TCP 通了、服务器主动断开。此时把 frps 日志开到 debug 才能看到真正原因：

```toml
[log]
level = "debug"
```

```
[server/service.go:812] accept new mux stream error: invalid protocol version
```

原因：frpc 设了 `transport.tcpMux = false`，frps 还是默认的 `true`，双方对首包的协议头理解不一致，服务端解析失败直接断开。

修复：两边都设同一个值。

```toml
# frps.toml
[transport]
tcpMux = false

# frpc.toml
[transport]
tcpMux = false
```

改完 `systemctl restart frps`，客户端会自动重连，`clientCounts` 回到 1。

### 排查手法：抓包看 FIN 是谁发的

```bash
tcpdump -i any -nn -c 20 "tcp port 47210"
```

- `Out ... Flags [F.]` 从服务器发出 → frps 主动拒绝，去看 frps 日志
- 只有 `In` 没有 `Out` → 包没打到服务器，是链路或安全组问题

区分 `EOF`（TCP 通、被对端关闭）和 `i/o timeout`（TCP 都没建立）能少走很多弯路：前者查协议/认证，后者查网络。

## 26. tcpMux 的 256KB 窗口才是大文件上传的瓶颈

`tcpMux = true` 时 frp 用 yamux 把多个代理复用到一条 TCP 上，yamux 的流控窗口只有 **256KB**。跨境链路的 RTT 通常在 40~80ms，单流吞吐上限：

```
吞吐 = 窗口大小 ÷ RTT
     = 256 KB ÷ 0.05 s
     ≈ 5.1 MB/s ≈ 41 Mbps
```

**云带宽加到 200M 甚至 1G 都没用**，瓶颈在窗口不在带宽。这是"加带宽不提速"最常见的原因。

### 症状对照：为什么平时不卡、一传大文件就卡死

| 场景 | 数据量 | 表现 |
|---|---|---|
| 打开页面、点按钮 | 几 KB | 远小于窗口，瞬间完成，无感 |
| 上传图片、小文档 | 几 MB | 零点几秒，感觉不出来 |
| **上传视频** | 几百 MB ~ 几 GB | 必须持续占满窗口，立刻撞上限 |

### 更隐蔽的：队头阻塞导致页面假死

`tcpMux = true` 时**所有代理共用一条 TCP**。飞牛页面本身每 2 秒轮询一次接口，这些请求和视频上传挤在同一条流里：

```
yamux 窗口 256KB
├── 视频上传流   占满窗口
├── 轮询请求流   被饿死 → 页面转圈
└── WebSocket 流 被饿死 → 页面假死
```

上传一开始，页面其他请求全部卡住，这就是用户说的"上传视频卡死"。**关掉 tcpMux 后每个代理各走独立 TCP，互不干扰，BBR 也能把拥塞窗口涨起来。**

### 优化顺序

1. **两端都关 `tcpMux`**（必须一致，只改一边会 `invalid protocol version`，见第 25 条）
2. 两端都开 BBR，跨境高 RTT 链路提升明显：

```bash
modprobe tcp_bbr
echo "net.core.default_qdisc=fq" >> /etc/sysctl.conf
echo "net.ipv4.tcp_congestion_control=bbr" >> /etc/sysctl.conf
sysctl -p
```

3. 家宽上行仍是硬上限，云侧再优化也突破不了

### 代价与取舍

关闭 tcpMux 后每个代理建一条独立 TCP，连接数变多，但 frps 完全支持，2 核 1G 足够。公网暴露面不变（仍只有 `bindPort` 和 `443`）。

**只有一种情况建议保持 `tcpMux = true`**：代理数量很多、每个流量都很小（比如几十个 IoT 端口转发），这时连接数复用更有价值。

### 关掉 tcpMux 后要调大客户端 poolCount

关闭复用后每个请求都要新建 work conn。**池的大小由客户端登录时上报的 `poolCount` 决定，默认只有 5**，飞牛页面每 2 秒轮询多次，立刻撑满：

```
[client/control.go:153] StartWorkConn contains error:
work connection pool is full, discarding
```

这个错误打印在**客户端日志**里，修也必须在**客户端**改——frps 的 `maxPoolCount` 只是允许的上限，改它没用：

```toml
# frpc.toml（标准分段写法）
[transport]
tcpMux = false
poolCount = 50
```

飞牛内置客户端的「配置文件」页是**点号格式**，且大部分行带 `# 不能删除` 保护注释，直接加一行即可：

```toml
transport.tcpMux = false
transport.poolCount = 50        ← 加这行
transport.protocol = "tcp"
auth.token = "33445566"
serverPort = 47210
serverAddr = "47.242.38.105"
```

保存后飞牛会自动热重载。若仍报 `pool is full`，说明该行被程序过滤掉了，把值加大到 100 再试。

判断 tcpMux 是否真的关掉了，看 frps 上 `bindPort` 的 established 连接数：

```bash
ss -tn state established "( dport = :47210 or sport = :47210 )" | tail -n +2 | wc -l
```

只有 1~2 条说明还在复用（tcpMux 仍开着），有十几条说明已关闭。

## 27. 跨境带宽的真正上限是家宽上行

带宽加到 200M 甚至 1G，速度上不去时先算一下数据流向：

```
下载 NAS 文件：  NAS 硬盘 → 家宽上行 → 云服务器 → 你的电脑
                瓶颈↑

上传到 NAS：     你的电脑 → 云服务器 → 家宽下行 → NAS
                瓶颈↑（你的上行）
```

实测从香港服务器下载 NAS 文件只有 **6.5 MB/s（52 Mbps）**，而服务器侧 200M 带宽几乎空闲——因为数据要先从家里传出来，第一段就被家宽上行卡死了。

移动/联通家宽常见配置是下行 300~500M、**上行只有 30~50Mbps**，52Mbps 已经是上限。

所以：

- 云侧加带宽对这类"回源到家"的场景**完全无效**
- 想提速只能升级家宽上行，或者在家时直接访问 NAS 的局域网 IP，走千兆内网
- 判断方法：看服务器网卡实时速率，如果远低于带宽上限且 CPU 空闲，瓶颈就在链路另一端

## 28. 代理层压缩会拖慢已压缩文件

飞牛内置客户端自动生成的 `[[proxies]]` 段默认带：

```toml
[proxies.transport]
useEncryption = true
useCompression = true
```

这两个开关在大文件场景下都是负担：

| 参数 | 问题 |
|---|---|
| `useCompression` | 视频、图片、zip 本身已是压缩格式，压缩率接近 0，纯耗 CPU + 增加处理延迟 |
| `useEncryption` | nginx 已经用 TLS 终结了加密，这里再套一层 frp 加密属于双重加密，CPU 开销翻倍 |

建议改成：

```toml
[proxies.transport]
useEncryption = false
useCompression = false
```

正确理解：**TLS 负责链路加密，代理层加密是多余的**；压缩只对文本类数据（日志、JSON、源码）有意义，对媒体文件是负收益。

判断是否真的生效：改完看 frpc 的 CPU 占用，如果从高负载降到接近 0，说明之前一直在做无用功。

改完用 `ss -i` 或抓包看实际速率，别凭感觉判断有没有效果。

## 29. 把 `Connection` 硬编码成 `"upgrade"`，媒体流会每 30 秒被掐断

从 WebSocket 反代模板抄过来的写法：

```nginx
proxy_set_header Upgrade    $http_upgrade;
proxy_set_header Connection "upgrade";   # ← 错
```

`Connection: upgrade` 被**写死**给了所有请求，包括普通 GET、Range、XHR。浏览器只在真正的 WebSocket 握手时才带 `Upgrade` 头，其余请求发给后端的是「声明要升级但没有 Upgrade 字段」的畸形请求，飞牛后端传一小段就直接 RST。

典型症状：

| 现象 | 具体数据（实测） |
|---|---|
| nginx error.log | 反复 `upstream prematurely closed connection while reading upstream` |
| access.log | 每个 206 分片只有约 3MB，前后间隔恰好约 30 秒 |
| 实际速率 | 约 100 KB/s，而服务器 200M 带宽基本空闲 |
| 浏览器 | `net::ERR_HTTP2_PROTOCOL_ERROR`，播放器卡住重试 |

正确写法必须用 `map` 按请求动态取值：

```nginx
map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      close;
}

server {
    ...
    location / {
        proxy_set_header Upgrade    $http_upgrade;
        proxy_set_header Connection $connection_upgrade;
    }
}
```

`map` 属于 http 上下文，放在 `conf.d/*.conf` 里合法；但**同一个变量名不要在多个站点文件里重复定义**，否则报 `duplicate map`。

媒体站还建议 `listen 443 ssl;` 不带 `http2`：HTTP/2 下上游断流会被浏览器统一折叠成 `ERR_HTTP2_PROTOCOL_ERROR`，看不到真实状态码；HTTP/1.1 下播放器能按 Range 自动重连续传，观感明显平滑。

修复后实测：同一视频分片 3~7MB 在几十毫秒内返回，error.log 不再出现 upstream 断开。

**排查顺序**：先 grep `prematurely` 看 error.log，再对 access.log 里该 URL 的 206 记录算「字节数 ÷ 相邻请求时间差」，落在 3MB/30s 基本就是这条。

## 30. 抢占式实例 Running 状态删除必须带 `--Force`

按需关机时执行：

```bash
aliyun ecs DeleteInstance --RegionId cn-hongkong --InstanceId i-xxx
```

返回：

```
IncorrectInstanceStatus
The current status of the resource does not support this operation.
```

实例 `Status` 明明是 `Running`，`OperationLocks` 也是空数组，看起来毫无问题。原因是抢占式实例（`SpotStrategy: SpotAsPriceGo`）运行中直接删除要走强制释放：

```bash
aliyun ecs DeleteInstance --RegionId cn-hongkong --InstanceId i-xxx --Force true
```

加上就立即返回 RequestId。**注意区分错误码**：`Forbidden.RAM` 是权限问题（缺 `ecs:DeleteInstance`），`IncorrectInstanceStatus` 是状态问题（加 `--Force`），两者都要分别处理，别混为一谈。

顺带两个脚本坑（都是实测踩到的）：

- `log "删除实例 $IID（系统盘一起释放）"` —— 中文全角括号会被 bash 当成变量名的一部分，`set -u` 下直接 `IID<乱码>: unbound variable` 并静默退出。变量后紧跟中文标点一律写 `${VAR}`。
- 幂等重跑时 `RemoveCommonBandwidthPackageIp` 会因 EIP 已不在包内返回 400，`R=$(...)` 的失败状态在 `set -e` 下会直接终止脚本。这类"预期可能失败"的调用要写成 `R=$(... 2>&1 || true)`。

## 31. 隧道"假活"：443 握手成功，但页面一直转圈

现象：

- 浏览器/curl 能完成 TLS 握手（0.2 秒），但 TTFB 永远等不到，20 秒超时
- 服务器上 `systemctl is-active nginx frps` 都是 `active`
- frps 面板 `clientCounts: 1`，代理也在线，日志还在刷 `get a user connection`

**看起来一切正常，其实隧道里那条 TCP 已经废了。**

定位方法（服务器上执行）：

```bash
# 1. 后端直连是否响应
curl -sS -o /dev/null -w "%{http_code} %{time_starttransfer}\n" --max-time 10 http://127.0.0.1:15666/

# 2. 看隧道连接的真实状态
ss -tin "( sport = :47210 )" | grep -E "ESTAB|rto|cwnd|lastrcv"
```

关键判据：

| 指标 | 正常 | 假活 |
|---|---|---|
| `rto` / `backoff` | 0.2s 级 | `rto:65536 backoff:8` |
| `cwnd` | 十几~几十 | `cwnd:1 ssthresh:7` |
| `lost` / `bytes_retrans` | 0 | `lost:1`、`bytes_retrans` 几千 |
| `lastrcv` | 几秒内 | 几百秒前 |
| `Send-Q` | 0 | 堆积（如 1063） |

`lastrcv` 是最后一次收到对端**数据**的时间。几百秒没动静，说明客户端早就不发了，只是 frps 不知道——请求被派发到这条死连接上，只能等 RTO 退避，看起来就是"网络卡住"。

解决：

```bash
systemctl restart frps
```

客户端 8 秒内自动重连，后端立刻恢复 200（实测 TTFB 从超时变成 60ms）。**不要重装、不要改配置**，重启 frps 清空连接池就够了。

### 根因：移动 CGNAT 会静默回收空闲连接

这条如果反复出现（一天两次以上），说明不是偶发，而是运营商 NAT 会话表把空闲 TCP 悄悄清了，frp 池里的连接变成"僵尸"，frps 却毫不知情。

默认 `net.ipv4.tcp_keepalive_time` 是 **7200 秒（2 小时）**，等于完全没有保护。把服务端探活缩短：

```bash
cat > /etc/sysctl.d/99-keepalive.conf <<'EOF'
net.ipv4.tcp_keepalive_time=120
net.ipv4.tcp_keepalive_intvl=30
net.ipv4.tcp_keepalive_probes=3
EOF
sysctl --system
```

效果：空闲 2 分钟后开始探活，每 30 秒一次，连续 3 次无响应就断开，僵尸连接最多存在约 3.5 分钟，不会再被派发请求。`daily-up.sh` 已内置这段。

客户端侧还可以加一行（可选，需要改飞牛配置）：

```toml
transport.dialServerKeepalive = 30
```

两端都开探活，恢复时间可以压到 1 分钟内。

## 32. BBR 在 Ubuntu 上不会自动生效

很多人（包括我）会以为"开了 BBR"，实际查一下：

```bash
sysctl -n net.ipv4.tcp_available_congestion_control
# 输出：reno cubic     ← 没有 bbr，模块根本没加载
sysctl -n net.ipv4.tcp_congestion_control
# 输出：cubic
```

原因有两个，叠在一起：

1. Ubuntu 自带 `/etc/sysctl.d/10-bufferbloat.conf`，里面写的是 `-net.core.default_qdisc = fq_codel`——**行首的减号表示禁用**，所以 `default_qdisc` 并不会被设成 fq_codel
2. 系统里没有任何地方设置 `tcp_congestion_control=bbr`

正确做法是自己写一份覆盖：

```bash
cat > /etc/sysctl.d/99-bbr.conf <<'EOF'
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
EOF
sysctl --system
```

再验证：

```bash
sysctl -n net.ipv4.tcp_congestion_control   # bbr
sysctl -n net.core.default_qdisc            # fq
```

这一步对跨境高 RTT + 丢包链路影响极大：cubic 遇到丢包会把 `cwnd` 砍到 1 并 RTO 退避到 64 秒（正是上一条"假活"的成因之一），BBR 则是按带宽时延积估算，丢包后恢复快得多。`daily-up.sh` 已内置这段配置。

## 33. 视频卡不等于网络差：用静态大文件一步判定

"视频卡、页面正常"这种情况，90% 的人第一反应是查带宽，但带宽往往是无辜的。**在同一条 frp 隧道上拉一个静态大文件做对照**，一次就能定性：

```bash
# 在服务器上执行，走 frp 隧道到 NAS
curl -s http://127.0.0.1:15666/ | grep -oE 'src="[^"]+\.js"' | head -3
curl -sS -o /dev/null -w "%{size_download}B %{speed_download}B/s\n" \
  http://127.0.0.1:15666/assets/index-xxxx.js
```

实测对比（2026-12，同一分钟、同一条隧道）：

| 对象 | 速度 | 说明 |
|---|---|---|
| 静态 JS（2.9MB） | **5.0~6.0 MB/s** | 家宽上行 + 隧道 + 服务器全部正常 |
| 飞牛 `/v/api/v1/media/range/xxx` | **0.1 MB/s** | 应用层被限速或转码跟不上 |

判读方法：

- 静态文件快、媒体接口慢 → **问题在 NAS 应用层**（转码码率限制、硬件加速没开、媒体服务卡死），跟网络无关
- 两者都慢 → 才是上行带宽或链路问题

一个非常好用的数字特征：如果媒体速度稳定在 **0.8~1.0 Mbps（100~125 KB/s）**，几乎肯定是飞牛影视的「远程播放码率限制」设成了 1Mbps。此时客户端表现为每 30 秒断一次、`ERR_CONTENT_LENGTH_MISMATCH`，看着像断网，其实是转码输出被压到 1Mbps 后切开分片。

解决：播放器里选「原画 / 直接播放」，或在飞牛影视设置里把远程播放码率调到「不限制」。

**教训**：`upstream prematurely closed` 只说明上游把连接关了，不代表上游网络有问题——应用主动切分片也会触发同样的日志，别一看到这条日志就去改 nginx。

### 进阶：用 nginx 的三个时间字段直接算出真实速率

只看 `body_bytes_sent` 和日志时间戳对不上账，加一行带计时的 log_format 就能一锤定音：

```nginx
# /etc/nginx/conf.d/00-logformat.conf（注意前缀要排在站点配置之前）
log_format timed '$time_local "$request" $status body=$body_bytes_sent req=$request_time up=$upstream_response_time first=$upstream_header_time';
```

然后在 server 块里 `access_log /var/log/nginx/timed.log timed;`。

实测样本：

```
media/range  206  body=3,068,336  req=30.064s  up=30.065s  first=0.241s
play/record  200  body=31         req=0.070s
```

怎么读：

| 字段 | 值 | 结论 |
|---|---|---|
| `first` | 0.24s | 上游响应快，排除建连慢、找不到文件 |
| `up` | 30.06s | 上游确实在持续传数据 |
| `body ÷ up` | 3MB ÷ 30s ≈ 102KB/s ≈ **816kbps** | 稳定在 1Mbps，是限速不是超时 |

两个要点：

- `req` 与 `up` 几乎相等，说明瓶颈 100% 在上游，nginx 自身没有拖后腿
- 「3MB / 30 秒」这种整数关系往往不是巧合，而是 **固定码率** 的结果（3MB ÷ 1Mbps = 30s），不要误判成 30 秒超时

### 恒定 ~1Mbps 的头号嫌疑：挂载的网盘

实测踩到的真实案例：飞牛影视播放卡顿、每 30 秒断一次，五次计时全部落在 **101~104 KB/s（约 820kbps）**，误差 <3%；同一时间拉 NAS 本地静态文件是 **3.1 MB/s**。

原因不是转码、不是运营商、不是 EIP 网段：**那部片子挂在夸克网盘上，非会员下载被限速在 1Mbps**。换成新 EIP 后一个字节都没变，才回头查到网盘这一层。

判据总结：

| 特征 | 结论 |
|---|---|
| 速率忽高忽低、随时间波动 | 网络拥塞 / 运营商 QoS |
| 多次实测稳定在同一数值（误差 <5%） | **人为固定限速**（应用、网盘会员等级、转码档位） |
| 静态文件快、媒体接口慢 | 与应用/文件来源有关，与网络无关 |
| 换 EIP 网段后速率完全不变 | 与运营商、跨境链路无关 |

排查顺序建议：先确认媒体文件到底存在哪里——**NAS 本地盘 / 挂载的网盘（夸克、阿里云盘、115 等）/ STRM 指向的远端**。网盘非会员普遍限速在 1Mbps 左右，播放 4K 必然卡。

解决办法：把文件转存/下载到 NAS 本地目录再播，或开通网盘会员。

---

## 34. EIP 被回收复用后，ssh 拒绝密码登录

按需开关机时 EIP 会被释放再申请，很可能**又拿到昨天用过的同一个 IP**（实测连续两天都是 `47.242.248.253`）。此时本机 `~/.ssh/known_hosts` 里存着上一次实例的主机指纹，与新机器的指纹冲突，ssh 会直接拒绝密码认证：

```
IT IS POSSIBLE THAT SOMEONE IS DOING SOMETHING NASTY!
Offending ED25519 key in /home/user/.ssh/known_hosts:44
Password authentication is disabled to avoid man-in-the-middle attacks.
root@47.242.248.253: Permission denied (publickey,password).
```

关键点：**`-o StrictHostKeyChecking=no` 对这种冲突无效**，它只跳过“未知主机”的确认，不处理“指纹已变”的情况。脚本会卡在「等待 sshd」直到超时，然后静默退出。

解决：所有 ssh/scp 都加 `-o UserKnownHostsFile=/dev/null`，不读本机 known_hosts。

```bash
SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=15)
```

`daily-up.sh` 已内置。

## 35. sshd 在 apt 安装期间会短暂拒绝密码登录

部署中刚跑完 `apt-get install`（装 nginx 等）时，紧接着的 ssh 可能失败：

```
Permission denied, please try again.
root@x.x.x.x: Permission denied (publickey,password).
```

过 10~20 秒再连就正常了，属于 sshd 启动初期的限流，不是密码错、也不是权限问题。**不要因此重装机器或改密码**，加重试即可（脚本里等待 sshd 的那段循环会自动跳过，所以部署中途失败时手动重跑最后一步就行）。

## 36. "假活"会反复出现：装自愈守护，别靠人盯

`tcpMux = false` 带来的连接池假活不是一次性故障，实测**连续两天各出现 1~2 次**。keepalive 只能发现物理断链；如果 NAT 映射还在、TCP 探活有应答，但 frpc 那端不再处理请求，服务端完全无从察觉——只能重启 frps。

这是模式选择的必然代价，记住权衡：

| 配置 | 优点 | 代价 |
|---|---|---|
| `tcpMux = true`（默认） | 单连接，不会有池假活 | 所有代理共用一条 TCP，大文件占满后飞牛轮询饿死，页面假死 |
| `tcpMux = false` + 连接池 | 上传/浏览互不抢占 | 需要维护几十条长连接，容易假活 |

所以不要试图通过改回 `tcpMux = true` 来"治"它，那会把上传卡死的老问题请回来。

正确做法是装一个分钟级自愈守护（`scripts/frp-health.sh`），`daily-up.sh` 已自动部署：

```bash
# /usr/local/bin/frp-health.sh 逻辑
curl 后端 → 失败 → 3 秒后再试 → 仍失败 → 查 clientCounts
  ≥1（客户端在线，说明是假活）→ systemctl restart frps
  =0 （客户端真离线，可能 NAS 关机）→ 什么都不做，只记日志
```

```bash
* * * * * /usr/local/bin/frp-health.sh
```

判据：`clientCounts = 1` 但后端超时 → 假活，重启 frps 一定好；`clientCounts = 0` → 查 NAS 是否开机。**这个区分很重要**，不然 NAS 晚上关机时会被无意义地反复重启 frps。

进一步降低概率（客户端侧，需在飞牛里改）：

```toml
transport.poolCount = 10              # 池子小，被回收的概率低
transport.dialServerKeepalive = 30    # 客户端主动探活，恢复更快
```
