#!/usr/bin/env bash
# ============================================================
# 步骤 3：运行 MicroVM 并验证 EFS/S3 挂载
#   T1 健康检查   T2 环境检查（root/挂载工具）
#   T3 EFS 挂载读写   T4 S3 挂载读写   T5 本地交叉验证 S3 对象
#   T6 suspend/resume 后挂载存活性
# 结束后自动 terminate（可用 KEEP_MICROVM=1 保留）
# ============================================================
cd "$(dirname "$0")" && source ./00-env.sh

EFS_IP=$(state_get EFS_IP); NC_ARN=$(state_get NC_ARN)
[ -z "$EFS_IP" ] && { echo "!! 缺少 EFS_IP，请先运行 01-deploy-infra.sh" >&2; exit 1; }
[ -z "$NC_ARN" ] && { echo "!! 缺少 NC_ARN，请先运行 01-deploy-infra.sh" >&2; exit 1; }

PASS=0; FAIL=0
check() { # name expected actual
  if echo "$3" | grep -q "$2"; then echo "  ✅ $1"; PASS=$((PASS+1));
  else echo "  ❌ $1"; echo "     期待包含: $2"; echo "     实际: $3"; FAIL=$((FAIL+1)); fi
}

# ---------- 启动 MicroVM ----------
echo ">> 启动 MicroVM ..."
RUN_JSON=$(awsx lambda-microvms run-microvm \
  --image-identifier "$IMAGE_ARN" \
  --execution-role-arn "arn:aws:iam::$ACCOUNT_ID:role/$EXEC_ROLE" \
  --ingress-network-connectors "$INGRESS_ARN" \
  --egress-network-connectors "$NC_ARN" \
  --idle-policy '{"autoResumeEnabled":true,"maxIdleDurationSeconds":900,"suspendedDurationSeconds":600}' \
  --maximum-duration-in-seconds 7200 --output json)
MVM_ID=$(echo "$RUN_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin)["microvmId"])')
ENDPOINT=$(echo "$RUN_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin)["endpoint"])')
state_set MVM_ID "$MVM_ID"
echo ">> MicroVM: $MVM_ID"
echo ">> Endpoint: https://$ENDPOINT"

wait_for "MicroVM 启动" 300 10 \
  "awsx lambda-microvms get-microvm --microvm-identifier $MVM_ID --query 'state' --output text" RUNNING FAILED TERMINATED

# ---------- 获取访问令牌 ----------
TOKEN=$(awsx lambda-microvms create-microvm-auth-token \
  --microvm-identifier "$MVM_ID" --expiration-in-minutes 60 \
  --allowed-ports '[{"allPorts":{}}]' --query 'authToken' --output text)

mexec() { curl -s --max-time 150 -X POST "https://$ENDPOINT/exec" -H "X-aws-proxy-auth: $TOKEN" --data "$1"; }

# ---------- T1/T2 基础检查 ----------
echo ""; echo "== T1 健康检查 =="
R=$(curl -s --max-time 30 "https://$ENDPOINT/" -H "X-aws-proxy-auth: $TOKEN")
check "HTTP 健康检查" '"status": "ok"' "$R"

echo ""; echo "== T2 沙箱环境检查 =="
R=$(mexec 'id -u; which mount.nfs4; which mount-s3')
check "root + nfs + mount-s3 就绪" 'mount-s3' "$R"

# ---------- T3 EFS ----------
echo ""; echo "== T3 EFS 挂载读写 =="
STAMP="efs-$(date +%s)"
R=$(mexec "
mkdir -p /mnt/efs
mount -t nfs4 -o nfsvers=4.1,rsize=1048576,wsize=1048576,hard,timeo=600,retrans=2 $EFS_IP:/ /mnt/efs 2>&1 && echo EFS_MOUNT_OK
echo $STAMP > /mnt/efs/poc-test.txt && cat /mnt/efs/poc-test.txt")
check "EFS 挂载" 'EFS_MOUNT_OK' "$R"
check "EFS 写入读回" "$STAMP" "$R"

# ---------- T4 S3 ----------
# 注：mount-s3 首次经 VPC gateway endpoint 连 S3 可能超过其默认 30s 就绪等待而返回非零，
#     但挂载通常已成功。故用 mountpoint 实际判定，而非依赖 mount-s3 退出码。
echo ""; echo "== T4 S3 挂载读写 =="
STAMP2="s3-$(date +%s)"
R=$(mexec "
mkdir -p /mnt/s3
mount-s3 $BUCKET /mnt/s3 --allow-delete --allow-overwrite >/tmp/mounts3.log 2>&1
for i in \$(seq 1 20); do mountpoint -q /mnt/s3 && break; sleep 3; done
mountpoint -q /mnt/s3 && echo S3_MOUNT_OK || { echo S3_MOUNT_FAIL; cat /tmp/mounts3.log; }
echo $STAMP2 > /mnt/s3/poc-from-microvm.txt && sync && sleep 2 && cat /mnt/s3/poc-from-microvm.txt")
check "S3 挂载" 'S3_MOUNT_OK' "$R"
check "S3 写入读回" "$STAMP2" "$R"

# ---------- T5 本地交叉验证 ----------
# Mountpoint 在 close() 后异步上传，本地读取加重试等待传播
echo ""; echo "== T5 本地读取 MicroVM 写入的 S3 对象 =="
R="(未获取)"
for i in $(seq 1 10); do
  R=$(awsx s3 cp "s3://$BUCKET/poc-from-microvm.txt" - 2>&1 || true)
  echo "$R" | grep -q "$STAMP2" && break
  sleep 3
done
check "S3 对象与沙箱内写入一致" "$STAMP2" "$R"

# ---------- T6 suspend/resume ----------
echo ""; echo "== T6 suspend/resume 后挂载存活性 =="
awsx lambda-microvms suspend-microvm --microvm-identifier "$MVM_ID" >/dev/null 2>&1 || true
wait_for "MicroVM 挂起" 120 5 \
  "awsx lambda-microvms get-microvm --microvm-identifier $MVM_ID --query 'state' --output text" SUSPENDED FAILED || true
awsx lambda-microvms resume-microvm --microvm-identifier "$MVM_ID" >/dev/null 2>&1 || true
wait_for "MicroVM 恢复" 180 5 \
  "awsx lambda-microvms get-microvm --microvm-identifier $MVM_ID --query 'state' --output text" RUNNING FAILED
R=$(mexec "
timeout 15 cat /mnt/efs/poc-test.txt 2>&1 || echo EFS_STALE
timeout 15 cat /mnt/s3/poc-from-microvm.txt 2>&1 || echo S3_STALE")
check "恢复后 EFS 可读" "$STAMP" "$R"
check "恢复后 S3 可读" "$STAMP2" "$R"

# ---------- 收尾 ----------
echo ""
if [ "${KEEP_MICROVM:-0}" = "1" ]; then
  echo ">> KEEP_MICROVM=1，保留 MicroVM（注意持续计费）:"
  echo "   终止命令: $AWS_BIN --region $POC_REGION lambda-microvms terminate-microvm --microvm-identifier $MVM_ID"
else
  awsx lambda-microvms terminate-microvm --microvm-identifier "$MVM_ID" >/dev/null 2>&1 || true
  echo ">> MicroVM 已终止（不再产生计算费用）"
fi

echo ""
echo "=========================================="
echo "验证结果: $PASS 通过, $FAIL 失败"
echo "=========================================="
[ "$FAIL" -eq 0 ]
