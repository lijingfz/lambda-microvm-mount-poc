#!/usr/bin/env bash
# ============================================================
# Lambda MicroVM EFS/S3 挂载 POC - 公共配置
# 所有脚本 source 本文件。客户只需修改下面「可配置区」。
# ============================================================

# ---------- 可配置区 ----------
export POC_REGION="${POC_REGION:-us-west-2}"        # MicroVM 可用区域
export POC_PREFIX="${POC_PREFIX:-microvm-poc}"      # 所有资源名前缀（小写字母数字和连字符）
# 留空则自动使用账号默认 VPC；也可指定已有 VPC/子网
export POC_VPC_ID="${POC_VPC_ID:-}"
export POC_SUBNET_ID="${POC_SUBNET_ID:-}"
# ---------- 可配置区结束 ----------

set -euo pipefail
# 兜底 UTF-8 locale：避免在非 UTF-8 环境下 bash 把全角标点并入变量名
export LANG="${LANG:-C.UTF-8}" LC_ALL="${LC_ALL:-C.UTF-8}" 2>/dev/null || true

# 状态文件：脚本间传递资源 ID，也是清理脚本的依据
STATE_FILE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/.poc-state"
touch "$STATE_FILE"

state_get() { grep "^$1=" "$STATE_FILE" 2>/dev/null | tail -1 | cut -d= -f2- || true; }
state_set() {
  local tmp
  tmp=$(grep -v "^$1=" "$STATE_FILE" 2>/dev/null || true)
  printf '%s\n%s=%s\n' "$tmp" "$1" "$2" | grep -v '^$' > "$STATE_FILE"
}

# lambda-microvms / lambda-core 需要较新的 CLI。
# 优先用系统 aws；若系统版本不带这两个命令，则自动装一个 venv CLI。
AWS_BIN="${AWS_BIN:-aws}"
ensure_cli() {
  if "$AWS_BIN" lambda-microvms help >/dev/null 2>&1; then return 0; fi
  local venv_aws="/tmp/microvm-poc-awscli/bin/aws"
  if [ ! -x "$venv_aws" ]; then
    echo ">> 系统 AWS CLI 不支持 lambda-microvms，正在安装独立 CLI 到 /tmp/microvm-poc-awscli ..."
    python3 -m venv /tmp/microvm-poc-awscli
    /tmp/microvm-poc-awscli/bin/pip -q install --upgrade awscli
  fi
  AWS_BIN="$venv_aws"
  if ! "$AWS_BIN" lambda-microvms help >/dev/null 2>&1; then
    echo "!! 无法获得支持 lambda-microvms 的 AWS CLI，请手动升级后重试" >&2
    exit 1
  fi
}
ensure_cli
export AWS_BIN

awsx() { "$AWS_BIN" --region "$POC_REGION" "$@"; }

ACCOUNT_ID=$(awsx sts get-caller-identity --query Account --output text)
export ACCOUNT_ID
export BUCKET="${POC_PREFIX}-${ACCOUNT_ID}"
export BUILD_ROLE="${POC_PREFIX}-build-role"
export EXEC_ROLE="${POC_PREFIX}-exec-role"
export CONNECTOR_ROLE="${POC_PREFIX}-connector-role"
export IMAGE_NAME="${POC_PREFIX}-image"
export IMAGE_ARN="arn:aws:lambda:${POC_REGION}:${ACCOUNT_ID}:microvm-image:${IMAGE_NAME}"
export BASE_IMAGE_ARN="arn:aws:lambda:${POC_REGION}:aws:microvm-image:al2023-1"
export INGRESS_ARN="arn:aws:lambda:${POC_REGION}:aws:network-connector:aws-network-connector:ALL_INGRESS"

# 等待条件成立：wait_for "描述" 超时秒 间隔秒 命令(输出与期待值比较) 期待值 [失败值...]
wait_for() {
  local desc=$1 timeout=$2 interval=$3 cmd=$4 want=$5; shift 5
  local start now v
  start=$(date +%s)
  while true; do
    v=$(eval "$cmd" 2>/dev/null || true)
    if [ "$v" = "$want" ]; then echo ">> $desc: $v"; return 0; fi
    for bad in "$@"; do
      if [ "$v" = "$bad" ]; then echo "!! $desc 进入失败状态: $v" >&2; return 1; fi
    done
    now=$(date +%s)
    if [ $((now - start)) -ge "$timeout" ]; then echo "!! $desc 等待超时（当前: ${v:-空}）" >&2; return 1; fi
    printf '   %s 等待中... 当前: %s\r' "$desc" "${v:-–}"
    sleep "$interval"
  done
}

echo ">> 环境就绪: region=$POC_REGION account=$ACCOUNT_ID prefix=$POC_PREFIX cli=$AWS_BIN"
