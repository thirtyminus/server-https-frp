#!/usr/bin/env bash
# 自动开通阿里云 ECS（默认 VPC + 安全组 + DryRun + 下单 + EIP + 共享带宽）
#
# 用法：
#   bash provision-ecs.sh <profile> <region> <spec> <image-id> <key-pair|-> <ports> [name] [cbwp-id]
#
# 示例（香港最便宜，用密码登录，挂共享带宽）：
#   ECS_PASSWORD='YourPwd#2026' bash provision-ecs.sh ecs cn-hongkong ecs.e-c2m1.large \
#     ubuntu_24_04_x64_20G_alibase_20261123.vhd - "22,80,443,47210" nas-hk \
#     cbwp-j6c4tmr9adrxigx0l4kra
#
# 说明：
#   - key-pair 传 "-" 表示不用密钥对，改用密码（从 ECS_PASSWORD 读，缺省随机生成）
#   - 实例创建时不带公网 IP，创建后单独申请 EIP 并绑定，可随时换绑到新实例
#   - 给了 cbwp-id 就把 EIP 加入共享带宽包，之后不再单独收 EIP 带宽费
#   - 脚本只读 + 建安全组 + 下单 + 绑 EIP，不删除任何已有资源
set -euo pipefail

PROFILE="${1:?用法: provision-ecs.sh <profile> <region> <spec> <image> <keypair|-> <ports> [name] [cbwp]}"
REGION="${2:?缺 region}"
SPEC="${3:?缺实例规格}"
IMAGE="${4:?缺镜像 ID}"
KEYPAIR="${5:-}"
PORTS="${6:-22,80,443,47210}"
NAME="${7:-frp-$(date +%m%d%H%M)}"
CBWP="${8:-}"

A=(aliyun --profile "$PROFILE")
log() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
jget() { python3 -c "import sys,json;d=json.load(sys.stdin);print($1)" 2>/dev/null || true; }

# ---------- 0. 登录方式 ----------
if [ -z "$KEYPAIR" ] || [ "$KEYPAIR" = "-" ]; then
  USE_KEY=0
  ECS_PASSWORD="${ECS_PASSWORD:-$(openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | cut -c1-14)@Aa1}"
else
  USE_KEY=1
fi

# ---------- 1. 默认 VPC 与交换机 ----------
log "查询默认 VPC"
VPC_JSON=$("${A[@]}" vpc DescribeVpcs --RegionId "$REGION" 2>&1)
VPC_ID=$(echo "$VPC_JSON" | jget "d['Vpcs']['Vpc'][0]['VpcId']")
VSW_ID=$(echo "$VPC_JSON" | jget "d['Vpcs']['Vpc'][0]['VSwitchIds']['VSwitchId'][0]")
if [ -z "$VPC_ID" ] || [ -z "$VSW_ID" ]; then
  echo "未找到默认 VPC/交换机，请先在控制台开通默认 VPC" >&2
  exit 1
fi
echo "VPC=$VPC_ID  VSwitch=$VSW_ID"

# ---------- 2. 安全组 ----------
log "准备安全组"
SG_ID=$("${A[@]}" ecs DescribeSecurityGroups --RegionId "$REGION" --VpcId "$VPC_ID" 2>&1 \
  | jget "d['SecurityGroups']['SecurityGroup'][0]['SecurityGroupId']" || true)
if [ -z "$SG_ID" ]; then
  echo "没有可用安全组，创建 frp-sg"
  SG_ID=$("${A[@]}" ecs CreateSecurityGroup --RegionId "$REGION" --VpcId "$VPC_ID" \
    --SecurityGroupName frp-sg --Description "frp https proxy" 2>&1 \
    | jget "d['SecurityGroupId']")
fi
echo "SecurityGroup=$SG_ID"

IFS=',' read -ra PARR <<< "$PORTS"
for p in "${PARR[@]}"; do
  "${A[@]}" ecs AuthorizeSecurityGroup --RegionId "$REGION" --SecurityGroupId "$SG_ID" \
    --IpProtocol tcp --PortRange "$p/$p" --SourceCidrIp 0.0.0.0/0 \
    --Description "allow-$p" >/dev/null 2>&1 \
    && echo "  放行 $p" || echo "  $p 已存在或失败"
done

# ---------- 3. 价格 ----------
log "查询价格"
"${A[@]}" ecs DescribePrice --RegionId "$REGION" --InstanceType "$SPEC" --ImageId "$IMAGE" \
  --PriceUnit Hour --SpotStrategy SpotAsPriceGo --ResourceType instance --Amount 1 \
  --SystemDisk.Category cloud_essd --SystemDisk.Size 40 2>&1 \
  | jget "'抢占价=%s 元/h  按量价=%s 元/h' % (d['PriceInfo']['Price'].get('SpotInstanceTypeOriginalPrice'), d['PriceInfo']['Price'].get('OriginalPrice'))" \
  || echo "（价格查询失败，继续）"

# ---------- 4. 下单参数（不带公网 IP，靠 EIP） ----------
RUN_ARGS=(ecs RunInstances --RegionId "$REGION"
  --ImageId "$IMAGE" --InstanceType "$SPEC"
  --VSwitchId "$VSW_ID" --SecurityGroupId "$SG_ID"
  --InstanceChargeType PostPaid --SpotStrategy SpotAsPriceGo --SpotDuration 1
  --SystemDisk.Category cloud_essd --SystemDisk.Size 40
  --InstanceName "$NAME" --HostName "$NAME" --Amount 1)

if [ "$USE_KEY" = "1" ]; then
  RUN_ARGS+=(--KeyPairName "$KEYPAIR")
else
  RUN_ARGS+=(--Password "$ECS_PASSWORD")
fi

log "DryRun 预检"
DR=$("${A[@]}" "${RUN_ARGS[@]}" --DryRun true 2>&1)
if ! echo "$DR" | grep -q "DryRunOperation"; then
  echo "DryRun 未通过：" >&2; echo "$DR" | head -c 600 >&2; exit 1
fi
echo "DryRun 通过"

# ---------- 5. 正式下单 ----------
log "正式创建实例"
R=$("${A[@]}" "${RUN_ARGS[@]}" 2>&1)
IID=$(echo "$R" | jget "d['InstanceIdSets']['InstanceIdSet'][0]")
if [ -z "$IID" ]; then echo "创建失败：" >&2; echo "$R" | head -c 600 >&2; exit 1; fi
echo "InstanceId=$IID"

# ---------- 6. 等 Running ----------
log "等待实例 Running"
for i in $(seq 1 40); do
  ST=$("${A[@]}" ecs DescribeInstances --RegionId "$REGION" --InstanceIds "[\"$IID\"]" 2>&1 \
    | jget "d['Instances']['Instance'][0]['Status']")
  echo "  [$((i*5))s] $ST"
  [ "$ST" = "Running" ] && break
  sleep 5
done

# ---------- 7. 申请 EIP 并绑定 ----------
log "申请弹性公网 EIP"
EIP_JSON=$("${A[@]}" vpc AllocateEipAddress --region "$REGION" \
  --InternetChargeType PayByTraffic --Bandwidth 5 --Name "${NAME}-eip" 2>&1)
ALLOC=$(echo "$EIP_JSON" | jget "d['AllocationId']")
EIP=$(echo "$EIP_JSON" | jget "d['EipAddress']")
if [ -z "$ALLOC" ]; then
  echo "EIP 申请失败（检查 vpc:AllocateEipAddress 权限）：" >&2
  echo "$EIP_JSON" | head -c 500 >&2; exit 1
fi
echo "AllocationId=$ALLOC  EIP=$EIP"

log "绑定 EIP 到实例"
for i in $(seq 1 12); do
  B=$("${A[@]}" vpc AssociateEipAddress --region "$REGION" --AllocationId "$ALLOC" \
    --InstanceId "$IID" --InstanceType EcsInstance 2>&1)
  if echo "$B" | grep -q '"RequestId"'; then echo "  绑定成功"; break; fi
  echo "  [$((i*5))s] 重试：$(echo "$B" | head -c 120)"
  sleep 5
done

# ---------- 8. 加入共享带宽 ----------
if [ -n "$CBWP" ]; then
  log "加入共享带宽包 $CBWP"
  C=$("${A[@]}" vpc AddCommonBandwidthPackageIp --region "$REGION" \
    --BandwidthPackageId "$CBWP" --IpInstanceId "$ALLOC" 2>&1)
  if echo "$C" | grep -q '"RequestId"'; then
    echo "  已加入共享带宽"
  else
    echo "  加入失败（检查 vpc:AddCommonBandwidthPackageIp 权限）：$(echo "$C" | head -c 300)"
  fi
fi

cat <<EOF

================ 实例就绪 ================
InstanceId : $IID
EIP        : $EIP  ($ALLOC)
规格       : $SPEC
镜像       : $IMAGE
安全组     : $SG_ID
EOF

if [ "$USE_KEY" = "1" ]; then
  echo "登录       : ssh -i <私钥> root@$EIP"
else
  echo "登录       : ssh root@$EIP   密码：$ECS_PASSWORD"
fi

cat <<EOF

下一步：
  1) bash scripts/bootstrap.sh <域名> <邮箱> <frp端口> <远端端口> http <内网端口>
  2) 改 DNS 指向 ${EIP}，再签证书
注意：本机若开了 Clash，SSH 可能超时，用
  ssh -o ProxyCommand='nc -X connect -x 127.0.0.1:7890 %h %p' root@$EIP
==========================================
EOF
