#!/usr/bin/env bash
# 自动开通阿里云 ECS（含默认 VPC、安全组、DryRun 与下单）
# 用法：
#   bash provision-ecs.sh <profile> <region> <spec> <image-id> <key-pair> <ports>
# 示例：
#   bash provision-ecs.sh ecs cn-qingdao ecs.u1-c1m1.large \
#        ubuntu_24_04_x64_20G_alibase_20261016.vhd ecs-key "22,80,443,47210"
#
# 依赖：aliyun CLI 已配置好带 ECS/VPC 权限的 profile
# 说明：脚本只读 + 建安全组 + 下单，不删除任何已有资源
set -euo pipefail

PROFILE="${1:?用法: provision-ecs.sh <profile> <region> <spec> <image-id> <key-pair> <ports>}"
REGION="${2:?缺 region}"
SPEC="${3:?缺实例规格}"
IMAGE="${4:?缺镜像 ID}"
KEYPAIR="${5:?缺密钥对名}"
PORTS="${6:-22,80,443,47210}"
NAME="${7:-frp-$(date +%m%d%H%M)}"

A=(aliyun --profile "$PROFILE")
log() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
jget() { python3 -c "import sys,json;d=json.load(sys.stdin);print($1)" 2>/dev/null || true; }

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
  | jget "d['SecurityGroups']['SecurityGroup'][0]['SecurityGroupId']")
if [ -z "$SG_ID" ]; then
  echo "没有安全组，创建 frp-sg"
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
  --SystemDisk.Category cloud_essd --SystemDisk.Size 40 \
  --InternetChargeType PayByTraffic --InternetMaxBandwidthOut 50 2>&1 \
  | jget "'抢占原价=%s 按需价=%s' % (d['PriceInfo']['Price'].get('SpotInstanceTypeOriginalPrice'), d['PriceInfo']['Price'].get('OriginalPrice'))" \
  || echo "（价格查询失败，继续）"

# ---------- 4. 下单参数 ----------
RUN_ARGS=(ecs RunInstances --RegionId "$REGION"
  --ImageId "$IMAGE" --InstanceType "$SPEC"
  --VSwitchId "$VSW_ID" --SecurityGroupId "$SG_ID"
  --InstanceChargeType PostPaid --SpotStrategy SpotAsPriceGo --SpotDuration 1
  --InternetChargeType PayByTraffic --InternetMaxBandwidthOut 50
  --SystemDisk.Category cloud_essd --SystemDisk.Size 40
  --KeyPairName "$KEYPAIR" --InstanceName "$NAME" --HostName "$NAME" --Amount 1)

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

# ---------- 6. 等 Running 并取公网 IP ----------
log "等待实例 Running"
IP=""
for i in $(seq 1 40); do
  J=$("${A[@]}" ecs DescribeInstances --RegionId "$REGION" --InstanceIds "[\"$IID\"]" 2>&1)
  ST=$(echo "$J" | jget "d['Instances']['Instance'][0]['Status']")
  IP=$(echo "$J" | jget "(d['Instances']['Instance'][0].get('PublicIpAddress',{}).get('IpAddress') or [''])[0]")
  echo "  [$((i*5))s] $ST ${IP:-}"
  [ "$ST" = "Running" ] && [ -n "$IP" ] && break
  sleep 5
done

cat <<EOF

================ 实例就绪 ================
InstanceId : $IID
公网 IP    : $IP
规格       : $SPEC
镜像       : $IMAGE
安全组     : $SG_ID
密钥对     : $KEYPAIR

下一步：
  ssh -i <私钥> root@$IP
  或 bash scripts/bootstrap.sh <域名> <邮箱> <frp端口> <远端端口> http <内网端口>
==========================================
EOF
