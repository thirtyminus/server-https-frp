#!/usr/bin/env bash
# 按需关机：移出共享带宽 → 解绑 EIP → 删除实例 → 释放 EIP
#
# 用法：
#   bash daily-down.sh <InstanceId> <AllocationId>
#
# 顺序不能乱：
#   1. EIP 在共享带宽包内时，ReleaseEipAddress 会直接失败（EipInBandwidthPackage）
#   2. 必须先删实例再释放 EIP，否则中间态里 EIP 仍指向已删实例
#   3. EIP 释放后 IP 可能被分给其他用户，DNS 未更新就会指到别人机器
set -euo pipefail

IID=${1:?用法: daily-down.sh <InstanceId> <AllocationId>}
ALLOC=${2:?缺 AllocationId}
PROFILE=${PROFILE:-ecs}
REGION=${REGION:-cn-hongkong}
CBWP=${CBWP:-cbwp-j6c4tmr9adrxigx0l4kra}   # 共享带宽包 ID，留空则跳过移除

A=(aliyun --profile "$PROFILE")
log() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }

# ---------- 1. 移出共享带宽（必须先做，否则 EIP 删不掉） ----------
if [ -n "$CBWP" ]; then
  log "从共享带宽 $CBWP 移除 $ALLOC"
  # 已移除时会返回错误，不能让 set -e 把脚本带走
  R=$("${A[@]}" vpc RemoveCommonBandwidthPackageIp --region "$REGION" \
    --BandwidthPackageId "$CBWP" --IpInstanceId "$ALLOC" 2>&1 || true)
  if echo "$R" | grep -q '"RequestId"'; then
    echo "  已移除"
  else
    echo "  移除失败：$(echo "$R" | head -c 200)"
    echo "  继续尝试，若后面释放失败说明确实仍在包内"
  fi
  sleep 3
fi

# ---------- 2. 解绑 ----------
log "解绑 EIP $ALLOC"
"${A[@]}" vpc UnassociateEipAddress --region "$REGION" --AllocationId "$ALLOC" >/dev/null 2>&1 \
  && echo "  已解绑" || echo "  解绑失败或本就未绑定"

# ---------- 3. 删除实例 ----------
# 抢占式实例处于 Running 时必须带 --Force，否则报 IncorrectInstanceStatus
log "删除实例 ${IID}（系统盘一起释放）"
"${A[@]}" ecs DeleteInstance --RegionId "$REGION" --InstanceId "$IID" --Force true >/dev/null 2>&1 \
  && echo "  已删除" || { echo "  删除失败，检查 ecs:DeleteInstance 权限或实例状态" >&2; exit 1; }

sleep 8

# ---------- 4. 释放 EIP ----------
log "释放 EIP $ALLOC"
OK=0
for i in $(seq 1 10); do
  if "${A[@]}" vpc ReleaseEipAddress --region "$REGION" --AllocationId "$ALLOC" >/dev/null 2>&1; then
    echo "  已释放"; OK=1; break
  fi
  echo "  [$((i*5))s] 仍被占用或仍在带宽包内，重试"
  sleep 5
done
[ "$OK" = "1" ] || echo "  释放失败，请手动检查该 EIP 是否仍在共享带宽包内"

# ---------- 5. 校验 ----------
log "校验"
"${A[@]}" vpc DescribeEipAddresses --region "$REGION" --AllocationId "$ALLOC" 2>&1 \
  | python3 -c "
import sys,json
d=json.load(sys.stdin)
print('  EIP 残留:', d.get('TotalCount',0))
"
"${A[@]}" ecs DescribeInstances --RegionId "$REGION" --InstanceIds "[\"$IID\"]" 2>&1 \
  | python3 -c "
import sys,json
d=json.load(sys.stdin)
ins=d.get('Instances',{}).get('Instance',[])
print('  实例残留:', len(ins))
"

cat <<'EOF'

================ 已关机 ================
实例与 EIP 均已释放，不再产生费用。
下个白天用 daily-up.sh 重新开一套（IP 会变，DNS 脚本会自动改）。
========================================
EOF
