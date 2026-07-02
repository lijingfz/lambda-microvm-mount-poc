#!/usr/bin/env bash
# ============================================================
# 清理：删除本 POC 创建的全部 AWS 资源
# 依据 .poc-state 文件；可重复执行，缺失的资源会跳过。
# ============================================================
cd "$(dirname "$0")" && source ./00-env.sh
set +e   # 清理过程中单项失败不中断

echo ">> 开始清理 region=${POC_REGION} prefix=${POC_PREFIX}"

# 1) 终止所有由本镜像启动的 MicroVM
for ID in $(awsx lambda-microvms list-microvms --image-identifier "$IMAGE_ARN" --query 'items[?state!=`TERMINATED`].microvmId' --output text 2>/dev/null); do
  echo "   终止 MicroVM $ID"
  awsx lambda-microvms terminate-microvm --microvm-identifier "$ID" >/dev/null 2>&1
done
sleep 5

# 2) 删除 MicroVM 镜像
if awsx lambda-microvms get-microvm-image --image-identifier "$IMAGE_ARN" >/dev/null 2>&1; then
  awsx lambda-microvms delete-microvm-image --image-identifier "$IMAGE_ARN" && echo "   已删除镜像 $IMAGE_NAME"
fi

# 3) 删除网络连接器（需等 MicroVM 全部终止）
NC_ARN=$(state_get NC_ARN)
if [ -n "$NC_ARN" ]; then
  for i in 1 2 3 4 5 6; do
    awsx lambda-core delete-network-connector --identifier "$NC_ARN" >/dev/null 2>&1 && { echo "   已删除网络连接器"; break; }
    echo "   等待 MicroVM 释放连接器后重试删除 ($i/6) ..."; sleep 20
  done
fi

# 4) EFS：先删 mount target 再删文件系统
MT_ID=$(state_get MT_ID); FS_ID=$(state_get FS_ID)
if [ -n "$MT_ID" ]; then
  awsx efs delete-mount-target --mount-target-id "$MT_ID" >/dev/null 2>&1 && echo "   已删除 EFS mount target"
fi
if [ -n "$FS_ID" ]; then
  for i in $(seq 1 18); do
    awsx efs delete-file-system --file-system-id "$FS_ID" >/dev/null 2>&1 && { echo "   已删除 EFS $FS_ID"; break; }
    sleep 10
  done
fi

# 5) S3 桶（清空后删除）
if awsx s3api head-bucket --bucket "$BUCKET" 2>/dev/null; then
  awsx s3 rb "s3://$BUCKET" --force >/dev/null 2>&1 && echo "   已删除 S3 桶 $BUCKET"
fi

# 6) S3 Gateway Endpoint
VPCE_ID=$(state_get VPCE_ID)
if [ "$(state_get VPCE_CREATED)" = "true" ] && [ -n "$VPCE_ID" ]; then
  # 本 POC 创建的 endpoint：整体删除
  awsx ec2 delete-vpc-endpoints --vpc-endpoint-ids "$VPCE_ID" >/dev/null 2>&1 && echo "   已删除 S3 Gateway Endpoint"
elif [ -n "$(state_get VPCE_RT_ADDED)" ] && [ -n "$VPCE_ID" ]; then
  # endpoint 是既有的，只移除我们追加的路由表关联，不动 endpoint 本身
  awsx ec2 modify-vpc-endpoint --vpc-endpoint-id "$VPCE_ID" --remove-route-table-ids "$(state_get VPCE_RT_ADDED)" >/dev/null 2>&1 \
    && echo "   已移除追加到既有 S3 Endpoint 的路由表关联"
fi

# 7) 安全组（ENI 释放可能滞后，重试）
SG_ID=$(state_get SG_ID)
if [ -n "$SG_ID" ]; then
  for i in $(seq 1 12); do
    awsx ec2 delete-security-group --group-id "$SG_ID" >/dev/null 2>&1 && { echo "   已删除安全组 $SG_ID"; break; }
    echo "   等待 ENI 释放后重试删除安全组 ($i/12) ..."; sleep 15
  done
fi

# 8) IAM 角色
for R in "$BUILD_ROLE" "$EXEC_ROLE" "$CONNECTOR_ROLE"; do
  if awsx iam get-role --role-name "$R" >/dev/null 2>&1; then
    for P in $(awsx iam list-role-policies --role-name "$R" --query 'PolicyNames[]' --output text); do
      awsx iam delete-role-policy --role-name "$R" --policy-name "$P"
    done
    awsx iam delete-role --role-name "$R" && echo "   已删除角色 $R"
  fi
done

# 9) 构建日志组
awsx logs delete-log-group --log-group-name "/aws/lambda-microvms/$IMAGE_NAME" >/dev/null 2>&1 && echo "   已删除构建日志组"

rm -f "$STATE_FILE" ../app.zip
echo ""
echo "=========================================="
echo "清理完成"
echo "=========================================="
