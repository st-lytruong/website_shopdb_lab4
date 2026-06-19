#!/bin/bash
# ─────────────────────────────────────────────────────────────────────────────
# EC2 User Data — Auto Scaling Group (Mutable / No-AMI-bake pattern)
#
# Flow mỗi lần deploy:
#   1. Local: docker build + push image lên Docker Hub (tag mới)
#   2. Cập nhật DOCKER_IMAGE bên dưới → tạo Launch Template version mới
#   3. Trigger Instance Refresh → ASG spin EC2 mới, script này tự chạy
#
# Không cần bake AMI mỗi lần — AMI base chỉ cần có Docker là đủ.
# ─────────────────────────────────────────────────────────────────────────────
set -euxo pipefail

# ══ Đổi dòng này mỗi khi deploy version mới ══════════════════════════════════
DOCKER_IMAGE="lytruongst/shopdb:v1.0"
# Nên dùng tag cụ thể để dễ rollback, vd: shop-analytics:v1.3
# ═════════════════════════════════════════════════════════════════════════════

# ── Cấu hình AWS (không đổi thường xuyên) ────────────────────────────────────
SECRET_NAME="lab4/rds/mysql/credentials"
AWS_REGION="ap-southeast-1"
DB_NAME="shopdb"           # fallback nếu secret không có key "dbname"
REDIS_HOST="shopdb-cache-d0ywwf.serverless.apse1.cache.amazonaws.com"
REDIS_PORT="6379"
REDIS_SSL="true"
CACHE_TTL="300"

# ── 1. Cài Docker (chỉ chạy nếu chưa có — idempotent) ────────────────────────
if ! command -v docker &>/dev/null; then
  dnf update -y
  dnf install -y docker
  systemctl enable --now docker
else
  systemctl start docker || true
fi

# ── 2. Pull image mới nhất ────────────────────────────────────────────────────
docker pull "$DOCKER_IMAGE"

# ── 3. Dừng & xóa container cũ nếu có ────────────────────────────────────────
docker stop shopdb 2>/dev/null || true
docker rm   shopdb 2>/dev/null || true

# ── 4. Chạy container ─────────────────────────────────────────────────────────
docker run -d \
  --name shopdb \
  --restart always \
  -p 5000:5000 \
  -e SECRET_NAME="$SECRET_NAME" \
  -e AWS_REGION="$AWS_REGION" \
  -e DB_NAME="$DB_NAME" \
  -e CACHE_ENABLED="true" \
  -e REDIS_HOST="$REDIS_HOST" \
  -e REDIS_PORT="$REDIS_PORT" \
  -e REDIS_SSL="$REDIS_SSL" \
  -e CACHE_TTL="$CACHE_TTL" \
  "$DOCKER_IMAGE"

echo "shopdb started — image: $DOCKER_IMAGE"
