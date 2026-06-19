#!/bin/bash
# ─────────────────────────────────────────────────────────────────────────────
# EC2 User Data — Auto Scaling Group
# Pull Docker image từ Docker Hub và chạy container.
# Không cần cài Python, pip hay git — chỉ cần Docker.
# ─────────────────────────────────────────────────────────────────────────────
set -euxo pipefail

# ══ Cấu hình — chỉnh sửa 3 dòng này ═════════════════════════════════════════
DOCKER_IMAGE="your-dockerhub-username/shop-analytics:latest"
SECRET_NAME="rds/mysql/credentials"
AWS_REGION="us-east-1"

# ElastiCache Valkey primary endpoint (không có cổng)
REDIS_HOST="your-elasticache-endpoint.cache.amazonaws.com"
REDIS_PORT="6379"
REDIS_SSL="true"          # ElastiCache thường bật in-transit encryption
CACHE_TTL="300"
# ═════════════════════════════════════════════════════════════════════════════

# ── 1. Cài Docker ─────────────────────────────────────────────────────────────
dnf update -y
dnf install -y docker
systemctl enable --now docker

# ── 2. Pull image ─────────────────────────────────────────────────────────────
docker pull "$DOCKER_IMAGE"

# ── 3. Dừng container cũ nếu có (rolling update) ─────────────────────────────
docker stop shop-analytics 2>/dev/null || true
docker rm   shop-analytics 2>/dev/null || true

# ── 4. Chạy container ─────────────────────────────────────────────────────────
# Không truyền LOCAL_DEV → app tự dùng Secrets Manager để lấy DB credentials
docker run -d \
  --name shop-analytics \
  --restart always \
  -p 5000:5000 \
  -e SECRET_NAME="$SECRET_NAME" \
  -e AWS_REGION="$AWS_REGION" \
  -e CACHE_ENABLED="true" \
  -e REDIS_HOST="$REDIS_HOST" \
  -e REDIS_PORT="$REDIS_PORT" \
  -e REDIS_SSL="$REDIS_SSL" \
  -e CACHE_TTL="$CACHE_TTL" \
  "$DOCKER_IMAGE"

echo "✅ shop-analytics container started"
