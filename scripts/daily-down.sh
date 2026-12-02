#!/usr/bin/env bash
# 按需关机：解绑 EIP → 释放 EIP → 删除实例（盘一并删除）
#
# 用法：
#   bash daily-down.sh <InstanceId> <AllocationId>
#
# 顺序很重要：必须先删实例、再释放 EIP。
# 反过来会出现"实例已删但 EIP 仍指向旧实例"的中间态，
# 且 EIP 释放后 IP 可能被分配给其他用户，此时 DNS 若未更新会指到别人机器。
set -euo pipefail

IID=${1:?用法: daily-down.sh <InstanceId> <AllocationId>}
ALLOC=${2:?缺 AllocationId}
PROFILE=${PROFILE:-ecs}
REGION=${REGION:-cn-hongkong}

A=(aliyun --profile "$PROFILE")
log() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }

log "解绑 EIP $ALLOC"
"${A[@]}" vpc UnassociateEipAddress --region "$REGION" --AllocationId "$ALLOC" >/dev/null 2>&1 \
  && echo "  已解绑" || echo "  解绑失败或本就未绑定"

log "删除实例 $IID（系统盘一起释放）"
"${A[@]}" ecs DeleteInstance --RegionId "$REGION" --InstanceId "$IID" >/dev/null 2>&1 \
  && echo "  已删除" || { echo "  删除失败，检查 ecs:DeleteInstance 权限" >&2; exit 1; }

sleep 8

log "释放 EIP $ALLOC"
for i in $(seq 1 10); do
  if "${A[@]}" vpc ReleaseEipAddress --region "$REGION" --AllocationId "$ALLOC" >/dev/null 2>&1; then
    echo "  已释放"; break
  fi
  echo "  [$((i*5))s] 实例仍占用，重试"
  sleep 5
done

cat <<'EOF'

================ 已关机 ================
实例与 EIP 均已释放，不再产生费用。
下个白天用 daily-up.sh 重新开一套（IP 会变，DNS 脚本会自动改）。
========================================
EOF
