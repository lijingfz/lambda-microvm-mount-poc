#!/usr/bin/env bash
# ============================================================
# 步骤 2：打包应用并构建 MicroVM 镜像
#   - zip(app.py + Dockerfile) 上传 S3
#   - create/update-microvm-image（带 additionalOsCapabilities=ALL）
#   - 轮询直到构建完成（正常 3-6 分钟）
# ============================================================
cd "$(dirname "$0")" && source ./00-env.sh

# ---------- 打包上传 ----------
( cd .. && rm -f app.zip && zip -q app.zip app.py Dockerfile && awsx s3 cp app.zip "s3://$BUCKET/app.zip" )
echo ">> 已上传 s3://$BUCKET/app.zip"

# ---------- 创建或更新镜像 ----------
CUR_STATE=$(awsx lambda-microvms get-microvm-image --image-identifier "$IMAGE_ARN" --query 'state' --output text 2>/dev/null || echo "ABSENT")
if [ "$CUR_STATE" = "ABSENT" ]; then
  awsx lambda-microvms create-microvm-image \
    --name "$IMAGE_NAME" \
    --code-artifact uri="s3://$BUCKET/app.zip" \
    --base-image-arn "$BASE_IMAGE_ARN" \
    --build-role-arn "arn:aws:iam::$ACCOUNT_ID:role/$BUILD_ROLE" \
    --additional-os-capabilities '["ALL"]' \
    --query '{state:state,version:imageVersion}' --output json
  WANT=CREATED; BAD=CREATE_FAILED
else
  echo ">> 镜像已存在 (state=${CUR_STATE})，触发更新构建新版本"
  awsx lambda-microvms update-microvm-image \
    --image-identifier "$IMAGE_ARN" \
    --code-artifact uri="s3://$BUCKET/app.zip" \
    --base-image-arn "$BASE_IMAGE_ARN" \
    --build-role-arn "arn:aws:iam::$ACCOUNT_ID:role/$BUILD_ROLE" \
    --additional-os-capabilities '["ALL"]' \
    --description "POC rebuild $(date +%Y%m%d-%H%M%S)" \
    --query '{state:state,version:imageVersion}' --output json
  WANT=UPDATED; BAD=UPDATE_FAILED
fi
state_set IMAGE_ARN "$IMAGE_ARN"

# ---------- 等待构建完成 ----------
if ! wait_for "镜像构建" 900 20 \
  "awsx lambda-microvms get-microvm-image --image-identifier $IMAGE_ARN --query 'state' --output text" "$WANT" "$BAD"; then
  echo ""
  echo "构建失败。排查构建日志："
  echo "  $AWS_BIN --region $POC_REGION logs tail /aws/lambda-microvms/$IMAGE_NAME --since 1h --format short | grep -iE 'error|fail'"
  exit 1
fi

VER=$(awsx lambda-microvms get-microvm-image --image-identifier "$IMAGE_ARN" --query 'latestActiveImageVersion' --output text)
echo ""
echo "=========================================="
echo "镜像构建成功: $IMAGE_ARN (version $VER)"
echo "下一步: ./03-run-and-verify.sh"
echo "=========================================="
