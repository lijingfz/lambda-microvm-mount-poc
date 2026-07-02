# AWS Lambda MicroVM 挂载 EFS / S3 —— 可复现 POC

本 POC 验证一个问题：**AWS Lambda MicroVM 沙箱内能否挂载 EFS 和 S3？**

**结论（已在真实 AWS 账号端到端验证，9/9 通过）：可以。**
Lambda MicroVM 没有像 Lambda 函数那样的「托管挂载」配置项，但 MicroVM 提供完整的操作系统能力，允许你在沙箱内**自行挂载**文件系统：

- **EFS** —— 沙箱内用 NFS v4.1 客户端挂载 EFS mount target（经 VPC egress network connector 打通到你的 VPC）。
- **S3** —— 沙箱内用 Mountpoint for Amazon S3（`mount-s3`，FUSE）把 S3 桶挂成文件系统，凭证来自 MicroVM 的 execution role。
- 两个挂载在 **suspend / resume** 后依然可读写。

> 上次实测环境：region `us-west-2`，2026-07-02。

---

## 1. 它验证了什么

`scripts/03-run-and-verify.sh` 会跑 6 组测试：

| 编号 | 测试 | 通过标准 |
|---|---|---|
| T1 | MicroVM HTTPS 端点健康检查 | 返回 `{"status":"ok"}` |
| T2 | 沙箱内环境 | root 权限 + `mount.nfs4` + `mount-s3` 均就绪 |
| T3 | **EFS 挂载读写** | NFS 挂载成功，写入文件并读回 |
| T4 | **S3 挂载读写** | `mount-s3` 挂载成功，写入文件并读回 |
| T5 | S3 交叉验证 | 从本机 `aws s3 cp` 读到沙箱内写入的对象，内容一致 |
| T6 | **suspend/resume 存活性** | 挂起再恢复后，EFS/S3 挂载点仍可读 |

---

## 2. 前置条件

1. **AWS 账号凭证**，具备创建以下资源的权限：Lambda MicroVM、EC2（VPC/子网/安全组/VPC endpoint）、EFS、S3、IAM 角色、CloudWatch Logs。
2. **目标 region 支持 Lambda MicroVM**，且账号有一个 VPC（默认 VPC 即可）。
3. **较新的 AWS CLI**（需带 `lambda-microvms` 和 `lambda-core` 命令）。
   - 脚本会自动检测；若你系统的 CLI 不支持，脚本会在 `/tmp/microvm-poc-awscli` 里自动装一个独立 CLI，不影响你系统的 CLI。
4. `python3`、`zip`、`curl`（macOS / Linux 自带）。

配置凭证（任选其一）：
```bash
export AWS_ACCESS_KEY_ID=...
export AWS_SECRET_ACCESS_KEY=...
# 或 aws configure / 使用 AWS_PROFILE
```

---

## 3. 快速开始（4 步）

```bash
cd microvm-mount-demo/scripts

# 可选：自定义 region / 资源名前缀（默认 us-west-2 / microvm-poc）
export POC_REGION=us-west-2
export POC_PREFIX=microvm-poc

./01-deploy-infra.sh      # 部署基础设施（约 2-4 分钟）
./02-build-image.sh       # 构建 MicroVM 镜像（约 3-6 分钟）
./03-run-and-verify.sh    # 运行 MicroVM 并验证挂载（约 3-5 分钟）
./99-cleanup.sh           # 清理全部资源
```

预期最终输出：
```
验证结果: 9 通过, 0 失败
```

> 脚本幂等：中途失败可直接重跑，已创建的资源会自动跳过。资源 ID 记录在 `scripts/.poc-state`。

---

## 4. 架构

```
                         ┌──────────────────────────────────────┐
   你的机器               │            你的 VPC                    │
   (aws CLI)             │                                        │
      │                  │   ┌────────────┐    ┌──────────────┐  │
      │ run-microvm      │   │ EFS mount   │    │ S3 Gateway   │  │
      ▼                  │   │ target(NFS) │    │ Endpoint     │  │
 ┌─────────────┐  egress │   └─────▲──────┘    └──────▲───────┘  │
 │  MicroVM    │─────────┼─────────┘  network         │          │
 │  (Firecracker)        │      connector             │          │
 │             │         │   (VPC egress)             │          │
 │  /mnt/efs ──┼─ NFS4.1 ┘                            │          │
 │  /mnt/s3  ──┼─ mount-s3 (FUSE) ───────────────────┘          │
 └──────┬──────┘         └──────────────────────────────────────┘
        │ HTTPS 端点 + JWE token                         │
        └── 你通过 /exec 下发 shell 命令进行验证        │
                                          execution role 提供 S3 凭证
```

**为什么 EFS 需要 VPC egress connector**：MicroVM 默认走公网出口，访问不到你 VPC 私网里的 EFS mount target。`lambda-core create-network-connector` 会在你的子网里挂 ENI，把 MicroVM 出站流量引入 VPC。

**为什么 S3 需要 Gateway Endpoint**：一旦用了 VPC egress，出站就不再走公网，因此需要 S3 Gateway Endpoint 让 MicroVM 在 VPC 内到达 S3。⚠️ Endpoint 必须关联到**你 MicroVM 所在子网实际使用的那张路由表**（脚本已自动处理，见下方「踩坑」）。

---

## 5. 关键配置点（客户自建时务必注意）

1. **镜像必须开启完整 OS 能力**：`create-microvm-image --additional-os-capabilities '["ALL"]'`，否则沙箱内无权 `mount`。能力被限制在 VM 隔离边界内，不影响宿主机或其他 MicroVM。

2. **预装挂载工具**（见 `Dockerfile`）：`nfs-utils`（EFS）+ Mountpoint for S3（`mount-s3`）。
   - ⚠️ Mountpoint RPM 的 arm64 路径目录名是 `arm64`，而 `uname -m` 在 Graviton 上输出 `aarch64`，需要转换。MicroVM 构建默认在 Graviton/ARM64 上，直接用 `$(uname -m)` 拼 URL 会 403。

3. **EFS 挂载用 mount target 的 IP，不要用 DNS 名**：沙箱内不一定能解析 `fs-xxx.efs.region.amazonaws.com`，直接 `mount -t nfs4 <mount-target-ip>:/ /mnt/efs` 最稳。

4. **S3 凭证零配置**：`run-microvm --execution-role-arn` 授予的角色凭证，`mount-s3` 通过标准凭证链自动获取，沙箱里不需要放任何 access key。

5. **安全组**：EFS mount target 的安全组需放行来自 connector 子网的 **TCP 2049**（本 POC 用同一个自引用安全组解决）。

6. **可用区限制**：Lambda MicroVM 只在部分 AZ 可用。脚本用「创建 connector 时若 AZ 不支持会同步报错」这一特性，自动遍历候选子网选出受支持的 AZ。

---

## 6. 我们踩过的坑（脚本已全部规避）

| 现象 | 根因 | 解决 |
|---|---|---|
| 镜像构建 `CREATE_FAILED`，日志 403 | Mountpoint RPM URL 用了 `aarch64`，正确目录是 `arm64` | Dockerfile 里 `sed 's/aarch64/arm64/'` |
| `create-network-connector` 报 `Availability zone ... not available for compute type MicroVm` | 子网所在 AZ 不支持 MicroVM | 脚本自动探测可用 AZ |
| `mount-s3` 30s 超时 / 本地读 S3 对象 404 | S3 Gateway Endpoint 只关联了主路由表，而 MicroVM 所在子网用的是另一张路由表，没有到 S3 的路由 | 脚本把 endpoint 关联到**选中子网实际使用的路由表** |
| S3 对象本地立刻读不到 | Mountpoint 在文件 `close()` 后**异步**上传 | 交叉验证加重试等待传播 |

---

## 7. 文件说明

| 文件 | 作用 |
|---|---|
| `app.py` | 沙箱内运行的极简 HTTP 服务，`/exec` 端点接收 shell 命令（仅用于 POC 演示，勿用于生产） |
| `Dockerfile` | 基于 AL2023，预装 python3 + nfs-utils + mount-s3 |
| `scripts/00-env.sh` | 公共配置与工具函数（region/prefix、CLI 检测、状态文件、等待器） |
| `scripts/01-deploy-infra.sh` | 部署 S3 桶、IAM 角色、安全组、network connector、EFS、S3 endpoint |
| `scripts/02-build-image.sh` | 打包上传、创建/更新 MicroVM 镜像、等待构建完成 |
| `scripts/03-run-and-verify.sh` | 运行 MicroVM，跑 T1–T6 验证，结束后自动终止 |
| `scripts/99-cleanup.sh` | 按 `.poc-state` 删除全部资源 |

---

## 8. 成本

跑一轮的增量成本 **不到 1 美元**（MicroVM 运行数分钟、EFS 近乎空、S3 两个小对象、Gateway Endpoint 免费）。
`03` 脚本结束会自动 `terminate-microvm` 停止计算计费；`99-cleanup.sh` 清空全部资源。

> 想保留 MicroVM 手动探索：`KEEP_MICROVM=1 ./03-run-and-verify.sh`（注意持续计费，用完记得手动终止）。

---

## 9. 清理

```bash
cd microvm-mount-demo/scripts
./99-cleanup.sh
```

会依次终止 MicroVM、删除镜像、connector、EFS、S3 桶、以及本 POC 创建的安全组 / endpoint / IAM 角色 / 日志组。若 endpoint 是复用你既有的，脚本只移除自己追加的路由表关联，不动 endpoint 本身。

---

## 10. 手动逐条命令（不用脚本时参考）

```bash
AWS=aws   # 或 /tmp/microvm-poc-awscli/bin/aws
R=us-west-2

# 建镜像
$AWS --region $R lambda-microvms create-microvm-image \
  --name demo --code-artifact uri=s3://<bucket>/app.zip \
  --base-image-arn arn:aws:lambda:$R:aws:microvm-image:al2023-1 \
  --build-role-arn <build-role-arn> \
  --additional-os-capabilities '["ALL"]'

# 建 VPC egress connector
$AWS --region $R lambda-core create-network-connector --name demo \
  --configuration '{"VpcEgressConfiguration":{"SubnetIds":["<subnet>"],"SecurityGroupIds":["<sg>"],"NetworkProtocol":"IPv4","AssociatedComputeResourceTypes":["MicroVm"]}}' \
  --operator-role <connector-role-arn>

# 运行 MicroVM
$AWS --region $R lambda-microvms run-microvm \
  --image-identifier <image-arn> \
  --execution-role-arn <exec-role-arn> \
  --ingress-network-connectors "arn:aws:lambda:$R:aws:network-connector:aws-network-connector:ALL_INGRESS" \
  --egress-network-connectors <connector-arn>

# 取 token，在沙箱内挂载
$AWS --region $R lambda-microvms create-microvm-auth-token --microvm-identifier <id> \
  --expiration-in-minutes 60 --allowed-ports '[{"allPorts":{}}]'
curl -s -X POST https://<endpoint>/exec -H "X-aws-proxy-auth: <token>" --data '
  mount -t nfs4 -o nfsvers=4.1 <efs-mount-target-ip>:/ /mnt/efs
  mount-s3 <bucket> /mnt/s3 --allow-delete --allow-overwrite'
```
