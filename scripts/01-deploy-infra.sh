#!/usr/bin/env bash
# ============================================================
# 步骤 1：部署基础设施
#   S3 桶、3 个 IAM 角色、安全组、VPC egress network connector、
#   EFS + mount target、S3 Gateway Endpoint
# 关键点：MicroVM 仅在部分可用区(AZ)可用。脚本会用网络连接器
#         自动探测出受支持的子网，再在同一子网创建 EFS mount target。
# 幂等：重复执行会跳过已存在的资源。
# ============================================================
cd "$(dirname "$0")" && source ./00-env.sh

TRUST='{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"lambda.amazonaws.com"},"Action":["sts:AssumeRole","sts:TagSession"]}]}'

# ---------- VPC / 候选子网 ----------
if [ -z "$POC_VPC_ID" ]; then
  POC_VPC_ID=$(awsx ec2 describe-vpcs --filters Name=isDefault,Values=true --query 'Vpcs[0].VpcId' --output text)
  [ "$POC_VPC_ID" = "None" ] && { echo "!! 账号在 $POC_REGION 无默认 VPC，请在 00-env.sh 指定 POC_VPC_ID/POC_SUBNET_ID" >&2; exit 1; }
fi
if [ -n "$POC_SUBNET_ID" ]; then
  CANDIDATE_SUBNETS="$POC_SUBNET_ID"
else
  # 每个 AZ 取一个子网作为候选（去重 AZ）
  CANDIDATE_SUBNETS=$(awsx ec2 describe-subnets --filters Name=vpc-id,Values="$POC_VPC_ID" \
    --query 'Subnets[].[AvailabilityZone,SubnetId]' --output text | sort -u -k1,1 | awk '{print $2}')
fi
state_set VPC_ID "$POC_VPC_ID"
echo ">> VPC=$POC_VPC_ID  候选子网: $(echo $CANDIDATE_SUBNETS | tr '\n' ' ')"

# ---------- S3 桶 ----------
if ! awsx s3api head-bucket --bucket "$BUCKET" 2>/dev/null; then
  if [ "$POC_REGION" = "us-east-1" ]; then
    awsx s3api create-bucket --bucket "$BUCKET" >/dev/null
  else
    awsx s3api create-bucket --bucket "$BUCKET" --create-bucket-configuration LocationConstraint="$POC_REGION" >/dev/null
  fi
  echo ">> 已创建 S3 桶 $BUCKET"
else
  echo ">> S3 桶 $BUCKET 已存在，跳过"
fi
state_set BUCKET "$BUCKET"

# ---------- IAM 角色 ----------
create_role() { # name policy-name policy-doc
  if ! awsx iam get-role --role-name "$1" >/dev/null 2>&1; then
    awsx iam create-role --role-name "$1" --assume-role-policy-document "$TRUST" >/dev/null
    echo ">> 已创建角色 $1"
  else
    echo ">> 角色 $1 已存在，跳过创建"
  fi
  awsx iam put-role-policy --role-name "$1" --policy-name "$2" --policy-document "$3"
}

create_role "$BUILD_ROLE" build-perms "{
  \"Version\":\"2012-10-17\",
  \"Statement\":[
    {\"Effect\":\"Allow\",\"Action\":[\"s3:GetObject\"],\"Resource\":\"arn:aws:s3:::$BUCKET/*\"},
    {\"Effect\":\"Allow\",\"Action\":[\"logs:CreateLogGroup\",\"logs:CreateLogStream\",\"logs:PutLogEvents\"],\"Resource\":\"arn:aws:logs:*:*:*\"}
  ]}"

create_role "$EXEC_ROLE" s3-mount "{
  \"Version\":\"2012-10-17\",
  \"Statement\":[
    {\"Effect\":\"Allow\",\"Action\":[\"s3:ListBucket\"],\"Resource\":\"arn:aws:s3:::$BUCKET\"},
    {\"Effect\":\"Allow\",\"Action\":[\"s3:GetObject\",\"s3:PutObject\",\"s3:DeleteObject\",\"s3:AbortMultipartUpload\"],\"Resource\":\"arn:aws:s3:::$BUCKET/*\"}
  ]}"

create_role "$CONNECTOR_ROLE" eni-perms '{
  "Version":"2012-10-17",
  "Statement":[
    {"Sid":"CreateENI","Effect":"Allow","Action":"ec2:CreateNetworkInterface","Resource":["arn:aws:ec2:*:*:network-interface/*","arn:aws:ec2:*:*:subnet/*","arn:aws:ec2:*:*:security-group/*"]},
    {"Sid":"TagENI","Effect":"Allow","Action":"ec2:CreateTags","Resource":"arn:aws:ec2:*:*:network-interface/*","Condition":{"StringEquals":{"ec2:ManagedResourceOperator":"network-connectors.lambda.amazonaws.com"}}}
  ]}'

# 新建角色可能有传播延迟，稍等
sleep 8

# ---------- 安全组（自引用放行 NFS 2049，AZ 无关） ----------
SG_ID=$(awsx ec2 describe-security-groups --filters Name=group-name,Values="$POC_PREFIX-sg" Name=vpc-id,Values="$POC_VPC_ID" --query 'SecurityGroups[0].GroupId' --output text)
if [ "$SG_ID" = "None" ]; then
  SG_ID=$(awsx ec2 create-security-group --group-name "$POC_PREFIX-sg" --description "MicroVM EFS/S3 mount POC" --vpc-id "$POC_VPC_ID" --query GroupId --output text)
  awsx ec2 authorize-security-group-ingress --group-id "$SG_ID" --protocol tcp --port 2049 --source-group "$SG_ID" >/dev/null
  echo ">> 已创建安全组 ${SG_ID} (self-ref TCP 2049)"
else
  echo ">> 安全组 $SG_ID 已存在，跳过"
fi
state_set SG_ID "$SG_ID"

# ---------- VPC egress network connector（同时探测受支持的 AZ/子网） ----------
NC_ARN=$(state_get NC_ARN)
CHOSEN_SUBNET=$(state_get SUBNET_ID)
if [ -n "$NC_ARN" ] && awsx lambda-core get-network-connector --identifier "$NC_ARN" >/dev/null 2>&1; then
  echo ">> 网络连接器已存在，跳过 (subnet=$CHOSEN_SUBNET)"
else
  CHOSEN_SUBNET=""
  for SUBNET in $CANDIDATE_SUBNETS; do
    AZ=$(awsx ec2 describe-subnets --subnet-ids "$SUBNET" --query 'Subnets[0].AvailabilityZone' --output text)
    echo ">> 尝试在子网 $SUBNET ($AZ) 创建网络连接器 ..."
    if OUT=$(awsx lambda-core create-network-connector \
        --name "$POC_PREFIX-connector" \
        --configuration "{\"VpcEgressConfiguration\":{\"SubnetIds\":[\"$SUBNET\"],\"SecurityGroupIds\":[\"$SG_ID\"],\"NetworkProtocol\":\"IPv4\",\"AssociatedComputeResourceTypes\":[\"MicroVm\"]}}" \
        --operator-role "arn:aws:iam::$ACCOUNT_ID:role/$CONNECTOR_ROLE" --output json 2>&1); then
      NC_ARN=$(echo "$OUT" | python3 -c 'import json,sys; print(json.load(sys.stdin)["Arn"])')
      CHOSEN_SUBNET="$SUBNET"
      echo ">> 成功：$AZ 支持 MicroVM，连接器 $NC_ARN"
      break
    elif echo "$OUT" | grep -q "not available for compute type MicroVm"; then
      echo "   $AZ 不支持 MicroVM，尝试下一个 AZ"
    else
      echo "!! 创建网络连接器出错：$OUT" >&2; exit 1
    fi
  done
  [ -z "$CHOSEN_SUBNET" ] && { echo "!! 该 VPC 的所有 AZ 均不支持 MicroVM，请换 region 或指定其它 VPC" >&2; exit 1; }
fi
state_set NC_ARN "$NC_ARN"
state_set SUBNET_ID "$CHOSEN_SUBNET"
POC_SUBNET_ID="$CHOSEN_SUBNET"

# ---------- EFS + mount target（建在受支持的子网） ----------
FS_ID=$(state_get FS_ID)
if [ -z "$FS_ID" ] || ! awsx efs describe-file-systems --file-system-id "$FS_ID" >/dev/null 2>&1; then
  FS_ID=$(awsx efs create-file-system --creation-token "$POC_PREFIX-$ACCOUNT_ID" --tags Key=Name,Value="$POC_PREFIX" --query FileSystemId --output text)
  echo ">> 已创建 EFS $FS_ID"
fi
state_set FS_ID "$FS_ID"
wait_for "EFS 文件系统" 120 5 \
  "awsx efs describe-file-systems --file-system-id $FS_ID --query 'FileSystems[0].LifeCycleState' --output text" available

MT_ID=$(awsx efs describe-mount-targets --file-system-id "$FS_ID" --query 'MountTargets[0].MountTargetId' --output text)
if [ "$MT_ID" = "None" ]; then
  MT_ID=$(awsx efs create-mount-target --file-system-id "$FS_ID" --subnet-id "$POC_SUBNET_ID" --security-groups "$SG_ID" --query MountTargetId --output text)
  echo ">> 已创建 EFS mount target $MT_ID (subnet $POC_SUBNET_ID)"
fi
state_set MT_ID "$MT_ID"
wait_for "EFS mount target" 300 10 \
  "awsx efs describe-mount-targets --mount-target-id $MT_ID --query 'MountTargets[0].LifeCycleState' --output text" available
EFS_IP=$(awsx efs describe-mount-targets --mount-target-id "$MT_ID" --query 'MountTargets[0].IpAddress' --output text)
state_set EFS_IP "$EFS_IP"
echo ">> EFS mount target IP: $EFS_IP"

# ---------- S3 Gateway Endpoint（VPC egress 下访问 S3 必需） ----------
# 关键：endpoint 必须关联到「选中子网实际使用的那张路由表」，否则该子网内的
#       MicroVM 没有到 S3 的路由，mount-s3 会 30s 超时。
# 选中子网若有显式路由表关联则用它，否则回退到主路由表。
RT_ID=$(awsx ec2 describe-route-tables --filters Name=association.subnet-id,Values="$POC_SUBNET_ID" --query 'RouteTables[0].RouteTableId' --output text)
if [ "$RT_ID" = "None" ] || [ -z "$RT_ID" ]; then
  RT_ID=$(awsx ec2 describe-route-tables --filters Name=vpc-id,Values="$POC_VPC_ID" Name=association.main,Values=true --query 'RouteTables[0].RouteTableId' --output text)
fi
echo ">> 选中子网使用的路由表: $RT_ID"
state_set RT_ID "$RT_ID"

VPCE_ID=$(awsx ec2 describe-vpc-endpoints --filters Name=vpc-id,Values="$POC_VPC_ID" Name=service-name,Values="com.amazonaws.$POC_REGION.s3" Name=vpc-endpoint-type,Values=Gateway --query 'VpcEndpoints[0].VpcEndpointId' --output text)
if [ "$VPCE_ID" = "None" ]; then
  VPCE_ID=$(awsx ec2 create-vpc-endpoint --vpc-id "$POC_VPC_ID" --service-name "com.amazonaws.$POC_REGION.s3" --vpc-endpoint-type Gateway --route-table-ids "$RT_ID" --query 'VpcEndpoint.VpcEndpointId' --output text)
  state_set VPCE_CREATED "true"   # 仅删除我们自己创建的 endpoint
  echo ">> 已创建 S3 Gateway Endpoint $VPCE_ID (路由表 $RT_ID)"
else
  # endpoint 已存在：确保它关联了选中子网的路由表
  ASSOC=$(awsx ec2 describe-vpc-endpoints --vpc-endpoint-ids "$VPCE_ID" --query 'VpcEndpoints[0].RouteTableIds' --output text)
  if echo "$ASSOC" | grep -qw "$RT_ID"; then
    echo ">> S3 Gateway Endpoint $VPCE_ID 已关联路由表 $RT_ID，跳过"
  else
    awsx ec2 modify-vpc-endpoint --vpc-endpoint-id "$VPCE_ID" --add-route-table-ids "$RT_ID" >/dev/null
    echo ">> 已将路由表 $RT_ID 关联到既有 S3 Gateway Endpoint $VPCE_ID"
    state_set VPCE_RT_ADDED "$RT_ID"   # 记录我们追加的关联，清理时移除
  fi
fi
state_set VPCE_ID "$VPCE_ID"

# ---------- 等待连接器 ACTIVE ----------
wait_for "网络连接器" 600 15 \
  "awsx lambda-core get-network-connector --identifier $NC_ARN --query 'State' --output text" ACTIVE FAILED

echo ""
echo "=========================================="
echo "基础设施部署完成。下一步: ./02-build-image.sh"
echo "=========================================="
