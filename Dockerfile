FROM public.ecr.aws/amazonlinux/amazonlinux:2023

# nfs-utils: EFS (NFSv4) mount; mount-s3: Mountpoint for Amazon S3 (FUSE)
RUN dnf install -y python3 nfs-utils util-linux \
    && ARCH=$(uname -m | sed 's/aarch64/arm64/') \
    && dnf install -y "https://s3.amazonaws.com/mountpoint-s3-release/latest/${ARCH}/mount-s3.rpm" \
    && dnf clean all \
    && mkdir -p /mnt/efs /mnt/s3

WORKDIR /app
COPY app.py .

EXPOSE 8080
CMD ["python3", "app.py"]
