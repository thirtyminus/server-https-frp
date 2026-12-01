# 阿里云 ECS 自动开通要点

用 `aliyun` CLI 从零开一台机器并部署，踩过的坑都在这里。

## 1. 权限

下单链路需要两组权限（`ecs` 与 `vpc` 是**两个产品**），缺一个就卡住：

```
ecs:RunInstances                 创建实例
ecs:DescribeInstances            查状态与公网 IP
ecs:DeleteInstance               释放实例
ecs:DescribeImages               查镜像
ecs:DescribeAvailableResource    查可用规格
ecs:DescribePrice                查价格
ecs:DescribeSecurityGroups       查安全组
ecs:CreateSecurityGroup          建安全组
ecs:AuthorizeSecurityGroup       加放行规则
ecs:DescribeSecurityGroupAttribute  核对规则是否真的加上
ecs:DescribeKeyPairs             校验密钥对
ecs:ConvertNatPublicIpToEip      把已有 NAT 公网 IP 原地转 EIP
ecs:RunCommand                   云助手执行命令（SSH 不通时的后路）

vpc:DescribeVpcs                 查默认 VPC（交换机 ID 藏在里面）
vpc:DescribeEipAddresses         查 EIP
vpc:AllocateEipAddress           申请 EIP
vpc:AssociateEipAddress          绑定 EIP
vpc:UnassociateEipAddress        解绑 EIP
vpc:ReleaseEipAddress            释放 EIP
vpc:AddCommonBandwidthPackageIp  加入共享带宽
vpc:DescribeCommonBandwidthPackages  查共享带宽
```

最省事是绑系统策略 `AliyunECSFullAccess` + `AliyunVPCFullAccess`。

**典型半瘫状态**：只给了创建类权限，能开机能查价，但 `DeleteInstance`、`AssociateEipAddress`、`AddCommonBandwidthPackageIp` 全部 `Forbidden.RAM`，导致"买得起、删不掉、绑不上"。

排查时看 `error_code`：

- `Forbidden.RAM` = 该 Action 没授权
- `DryRunOperation` = 校验通过（正常）
- `InvalidSecurityGroupId` = 参数没传或 ID 不对，说明权限已够
- `--RegionId value "cn-hongkong" is not allowed` = RAM 策略里的 `acs:RequestedRegion` 地域条件卡住，不是参数写错

## 2. profile 隔离

```bash
aliyun configure --profile ecs          # 交互式输入 AK/SK
aliyun configure set --profile ecs --mode AK \
  --access-key-id xxx --access-key-secret yyy --region cn-qingdao
aliyun sts GetCallerIdentity --profile ecs   # 确认是哪个 RAM 用户
```

不同业务用不同 profile，避免一个 AK 权限过宽。注意 DNS 操作用另一个有 `AliyunDNSFullAccess` 的 profile。

## 3. 默认 VPC 与交换机

`ecs` 产品没有 `DescribeVSwitches`（那是 `vpc` 产品，且常常没授权）。但 **`DescribeVpcs` 的返回里已经带了交换机 ID**：

```bash
aliyun vpc DescribeVpcs --profile ecs --RegionId cn-qingdao
# → Vpcs.Vpc[0].VSwitchIds.VSwitchId[0]
```

所以不需要单独查交换机，也不需要 `vpc:DescribeVSwitches` 权限。

## 4. 镜像

```bash
aliyun ecs DescribeImages --profile ecs --RegionId cn-qingdao \
  --ImageOwnerAlias system --PageSize 100 --PageNumber 1
```

翻页找目标系统，注意 `Architecture` 必须是 `x86_64`（默认返回里混着 arm64）。Ubuntu 24.04 的 ID 形如 `ubuntu_24_04_x64_20G_alibase_20261016.vhd`。

**重要**：阿里云 Ubuntu 镜像的默认登录用户是 **root**，不一定有 `ecs-user`。不同时期/不同镜像不一致，开机后先测：

```bash
for u in root ecs-user ubuntu; do
  ssh -o BatchMode=yes -i key $u@IP 'echo OK' 2>&1 | tail -1
done
```

如果只有 root，按需补建：

```bash
useradd -m -s /bin/bash ecs-user
mkdir -p /home/ecs-user/.ssh
cp /root/.ssh/authorized_keys /home/ecs-user/.ssh/
chown -R ecs-user:ecs-user /home/ecs-user/.ssh
chmod 700 /home/ecs-user/.ssh; chmod 600 /home/ecs-user/.ssh/authorized_keys
echo "ecs-user ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/ecs-user
chmod 440 /etc/sudoers.d/ecs-user
```

## 5. 价格查询必须带系统盘

`DescribePrice` 只传 InstanceType 会报 `InvalidSystemDiskCategory`，必须同时给系统盘参数：

```bash
aliyun ecs DescribePrice --profile ecs --RegionId cn-qingdao \
  --InstanceType ecs.u1-c1m1.large --ImageId <镜像> \
  --PriceUnit Hour --SpotStrategy SpotAsPriceGo --ResourceType instance --Amount 1 \
  --SystemDisk.Category cloud_essd --SystemDisk.Size 40 \
  --InternetChargeType PayByTraffic --InternetMaxBandwidthOut 50
```

返回里 `SpotInstanceTypeOriginalPrice` 是抢占价，`OriginalPrice` 是按需价。实测青岛 2C2G 抢占约 0.334 元/小时。

## 6. 抢占式参数

```bash
--InstanceChargeType PostPaid        # 抢占式属于按量付费的一种
--SpotStrategy SpotAsPriceGo         # 跟随市价，或 SpotWithPriceLimit
--SpotDuration 1                     # 1 = 保证前 1 小时不回收；0 = 不保证
```

回收前 5 分钟有系统事件通知。回收 = 实例销毁 + IP 释放，DNS 必须重指。不适合长期服务。

## 7. DryRun 先验后下单

```bash
aliyun ecs RunInstances <全部参数> --DryRun true
```

返回 `Request validation has been passed with DryRun flag set.` 才说明参数、权限、库存都 OK。去掉 `--DryRun true` 就是真下单。

建议永远先 DryRun，避免参数错误直接建出半成品资源。

## 8. 下单后取 IP

```bash
aliyun ecs DescribeInstances --profile ecs --RegionId <region> \
  --InstanceIds '["i-xxxx"]'
```

`PublicIpAddress.IpAddress[0]` 是公网 IP，`VpcAttributes.PrivateIpAddress` 是内网 IP。抢占式实例在 `Tags` 里带 `acs:ecs:payType=spot`。

## 9. 自动释放

```bash
aliyun ecs ModifyInstanceAutoReleaseTime --profile ecs --RegionId <region> \
  --InstanceId i-xxxx --AutoReleaseTime 2026-11-30T16:00:00Z
```

**时间是 UTC**。北京时间次日 00:00 = 前一天 `16:00:00Z`。到点实例和系统盘一起销毁，不可恢复。

## 10. 常见错误码

| 错误码 | 含义 | 处理 |
|---|---|---|
| `Forbidden.RAM` | 权限不足 | 加对应 Action 或系统策略 |
| `DryRunOperation` | 不是错误 | 校验通过 |
| `InvalidSecurityGroupId` | 安全组不存在或未传 | 先查/建安全组 |
| `InvalidSystemDiskCategory` | 价格查询缺系统盘参数 | 补 `--SystemDisk.Category` |
| `InvalidKeyPair.NotFound` | 密钥对名不对 | 确认 `--KeyPairName` |
| `OperationDenied.NoStock` | 规格无库存 | 换可用区或规格 |

## 11. 本机 curl 干扰

下单后验证公网时，本机代理（Clash 等）会把 curl 搞成 `000` 或 `error 35`。用 openssl 直接发请求最可靠：

```bash
printf 'GET / HTTP/1.1\r\nHost: 域名\r\nConnection: close\r\n\r\n' | \
  openssl s_client -connect 域名:443 -servername 域名 -quiet 2>/dev/null | head -5
```
