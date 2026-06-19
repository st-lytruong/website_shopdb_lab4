# Shop Analytics Dashboard

Flask web app cho lab AWS: **EC2 Auto Scaling Group + RDS MySQL + ElastiCache Valkey**.  
Đóng gói bằng Docker — build local, push Docker Hub, EC2 chỉ cần pull & run.

---

## Cấu trúc project

```
shop-analytics/
├── app.py                   # Flask app — cache-aside với Redis/Valkey
├── wsgi.py                  # Entry-point cho Gunicorn
├── requirements.txt
├── Dockerfile               # Multi-stage build (builder → runtime)
├── .dockerignore
├── docker-compose.yml       # Stack local: app + Redis
├── user_data.sh             # EC2 User Data — pull image & run container
├── secrets_manager_setup.sh # Tạo secret Secrets Manager (chạy 1 lần)
├── templates/index.html     # Dashboard — HIT/MISS badge + timing
└── static/
    ├── css/style.css
    └── js/main.js
```

---

## Luồng hoạt động runtime

```
Browser → ALB → EC2 (Docker container, ASG)
                    ↓ cache HIT            ↓ cache MISS
             ElastiCache Valkey      →    RDS MySQL
                                          ↓ write-back to cache
```

- Request 1 (cache MISS) → query RDS → lưu vào Valkey → trả về
- Request 2+ (cache HIT) → đọc thẳng từ Valkey (~1 ms)
- TTL hết hoặc bấm **Flush Cache** → cycle lặp lại

---

## Lần đầu deploy (setup một lần)

### 1. Secrets Manager

```bash
chmod +x secrets_manager_setup.sh
# Điền DB_HOST, DB_USER, DB_PASS thật vào file trước khi chạy
./secrets_manager_setup.sh
```

### 2. IAM Role cho EC2

Tạo IAM Role, attach 2 policy sau rồi gán vào Instance Profile:

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Action": ["secretsmanager:GetSecretValue"],
    "Resource": "arn:aws:secretsmanager:<region>:*:secret:rds/mysql/credentials-*"
  }]
}
```

### 3. Security Groups

| Resource     | Inbound rule               |
|--------------|----------------------------|
| EC2           | TCP 5000 from ALB SG       |
| RDS           | TCP 3306 from EC2 SG       |
| ElastiCache   | TCP 6379 from EC2 SG       |

### 4. ALB Health Check

- Path: `/health` · Port: `5000` · Protocol: HTTP

---

## Workflow deploy code mới — No-AMI-Bake Pattern

AMI base **cố định** — chỉ chứa OS + Docker, không bao giờ bake lại.  
Mỗi lần update code: push image mới → sửa tag trong Launch Template → Instance Refresh.  
EC2 mới spin lên sẽ tự `docker pull` image mới qua User Data.

```
Local code change
      │
      ▼
[1] docker build + push → Docker Hub (tag mới)
      │
      ▼
[2] Update Launch Template → version mới (chỉ đổi image tag trong User Data)
      │
      ▼
[3] Instance Refresh → ASG thay instances cũ bằng mới
      │
      ▼
EC2 mới boot → User Data chạy → docker pull image mới → container up
```

---

### Bước 1 — Local: build & push image

```bash
# Dùng tag version cụ thể để dễ rollback
docker build -t <dockerhub-username>/shop-analytics:v1.3 .
docker tag  <dockerhub-username>/shop-analytics:v1.3 \
            <dockerhub-username>/shop-analytics:latest

docker login
docker push <dockerhub-username>/shop-analytics:v1.3
docker push <dockerhub-username>/shop-analytics:latest
```

---

### Bước 2 — Update Launch Template (chỉ đổi image tag)

Trong `user_data.sh`, dòng duy nhất cần thay đổi mỗi lần deploy:

```bash
DOCKER_IMAGE="your-dockerhub-username/shop-analytics:v1.3"  # ← đổi tag
```

Sau đó tạo Launch Template version mới với User Data đã cập nhật.

#### Cách A — AWS Console

1. EC2 Console → **Launch Templates** → chọn template của ASG
2. **Actions → Modify template (Create new version)**
3. Kéo xuống **Advanced details → User data**
4. Sửa dòng `DOCKER_IMAGE=` → tag mới
5. **Create template version** → ghi lại version number

#### Cách B — AWS CLI (tự động hoá hoàn toàn)

```bash
LAUNCH_TEMPLATE_NAME="shop-analytics-lt"
NEW_TAG="v1.3"
DOCKER_USER="your-dockerhub-username"

# Lấy User Data hiện tại (base64 encoded)
CURRENT_USERDATA=$(aws ec2 describe-launch-template-versions \
  --launch-template-name "$LAUNCH_TEMPLATE_NAME" \
  --versions '$Latest' \
  --query "LaunchTemplateVersions[0].LaunchTemplateData.UserData" \
  --output text)

# Decode → thay tag → encode lại
NEW_USERDATA=$(echo "$CURRENT_USERDATA" | base64 -d \
  | sed "s|$DOCKER_USER/shop-analytics:[^ ]*|$DOCKER_USER/shop-analytics:$NEW_TAG|g" \
  | base64 -w 0)

# Tạo Launch Template version mới
NEW_VERSION=$(aws ec2 create-launch-template-version \
  --launch-template-name "$LAUNCH_TEMPLATE_NAME" \
  --source-version '$Latest' \
  --launch-template-data "{\"UserData\":\"$NEW_USERDATA\"}" \
  --query "LaunchTemplateVersion.VersionNumber" \
  --output text)

echo "Launch Template version mới: $NEW_VERSION"

# Set làm default
aws ec2 modify-launch-template \
  --launch-template-name "$LAUNCH_TEMPLATE_NAME" \
  --default-version "$NEW_VERSION"
```

---

### Bước 3 — Instance Refresh

Instance Refresh thay thế instances cũ lần lượt — không có downtime nếu ASG có ít nhất 2 instances.

#### Cách A — AWS Console

1. EC2 Console → **Auto Scaling Groups** → chọn ASG
2. Tab **Instance refresh** → **Start instance refresh**
3. **Min healthy percentage**: `50` · **Instance warmup**: `60`s
4. **Start**

#### Cách B — AWS CLI

```bash
ASG_NAME="shop-analytics-asg"

aws autoscaling start-instance-refresh \
  --auto-scaling-group-name "$ASG_NAME" \
  --preferences '{"MinHealthyPercentage": 50, "InstanceWarmup": 60}'

# Theo dõi tiến trình
watch -n 10 "aws autoscaling describe-instance-refreshes \
  --auto-scaling-group-name $ASG_NAME \
  --query 'InstanceRefreshes[0].{Status:Status,Progress:PercentageComplete}' \
  --output table"
```

---

### Rollback

Vì mỗi deploy tạo một Launch Template version mới, rollback chỉ cần quay lại version cũ:

```bash
# Xem danh sách versions
aws ec2 describe-launch-template-versions \
  --launch-template-name "shop-analytics-lt" \
  --query "LaunchTemplateVersions[].{Ver:VersionNumber,Tag:LaunchTemplateData.UserData}" \
  --output table

# Set về version cũ (vd: version 3)
aws ec2 modify-launch-template \
  --launch-template-name "shop-analytics-lt" \
  --default-version 3

# Trigger refresh
aws autoscaling start-instance-refresh \
  --auto-scaling-group-name "shop-analytics-asg" \
  --preferences '{"MinHealthyPercentage": 50, "InstanceWarmup": 60}'
```

---

### Tóm tắt — mỗi lần có code change (3 bước)

```bash
# ── Bước 1: Local ─────────────────────────────────────────────────────────────
docker build -t <user>/shop-analytics:vX.X .
docker push <user>/shop-analytics:vX.X

# ── Bước 2: Update Launch Template (thay tag trong User Data) ─────────────────
NEW_TAG="vX.X"
CURRENT=$(aws ec2 describe-launch-template-versions \
  --launch-template-name shop-analytics-lt --versions '$Latest' \
  --query "LaunchTemplateVersions[0].LaunchTemplateData.UserData" --output text)

NEW_UD=$(echo "$CURRENT" | base64 -d \
  | sed "s|shop-analytics:[^ ]*|shop-analytics:$NEW_TAG|g" \
  | base64 -w 0)

VER=$(aws ec2 create-launch-template-version \
  --launch-template-name shop-analytics-lt \
  --source-version '$Latest' \
  --launch-template-data "{\"UserData\":\"$NEW_UD\"}" \
  --query "LaunchTemplateVersion.VersionNumber" --output text)

aws ec2 modify-launch-template \
  --launch-template-name shop-analytics-lt --default-version "$VER"

# ── Bước 3: Instance Refresh ──────────────────────────────────────────────────
aws autoscaling start-instance-refresh \
  --auto-scaling-group-name shop-analytics-asg \
  --preferences '{"MinHealthyPercentage":50,"InstanceWarmup":60}'
```

---

## Test local với Docker Compose

```bash
# Điền DB_PASSWORD vào docker-compose.yml
docker compose up --build
# → http://localhost:5000
```

---

## Biến môi trường

| Biến | Mô tả | Mặc định |
|------|-------|---------|
| `LOCAL_DEV` | `true` → đọc DB creds từ env thay vì Secrets Manager | `false` |
| `SECRET_NAME` | Tên secret trong Secrets Manager | `rds/mysql/credentials` |
| `AWS_REGION` | Region AWS | `us-east-1` |
| `DB_HOST` | MySQL host (chỉ dùng khi `LOCAL_DEV=true`) | — |
| `DB_PORT` | MySQL port | `3306` |
| `DB_NAME` | Database name | — |
| `DB_USER` | MySQL user | — |
| `DB_PASSWORD` | MySQL password | — |
| `CACHE_ENABLED` | Bật/tắt cache | `true` |
| `REDIS_HOST` | Redis/Valkey host | `127.0.0.1` |
| `REDIS_PORT` | Redis port | `6379` |
| `REDIS_PASSWORD` | Redis password (để trống nếu không có) | — |
| `REDIS_SSL` | Bật TLS (dùng khi kết nối ElastiCache AWS) | `false` |
| `CACHE_TTL` | Thời gian cache tồn tại (giây) | `300` |

---

## Các kiểu deploy — so sánh nhanh

| | Immutable (bake AMI mỗi lần) | **Mutable — No-AMI-bake** ✓ | Hybrid (Docker image + AMI base) |
|---|---|---|---|
| Rollback | Cực dễ — đổi LT version | Dễ — đổi image tag | Dễ — đổi image tag |
| Tốc độ deploy | Chậm (build AMI 2-5 phút) | **Nhanh nhất** | Trung bình |
| Consistency | 100% giống nhau | Cao (same image) | Cao |
| Cần Golden EC2 | Có | **Không** | Có |
| Phù hợp | Production nghiêm túc | **Lab này** ✓ | Production trung bình |

> Lab này dùng **Mutable — No-AMI-bake**: AMI base cố định chứa Docker,  
> mỗi lần update code chỉ đổi image tag trong Launch Template → Instance Refresh.

---

## SQL Queries tham khảo

```sql
-- Top 5 customers với nhiều orders nhất
SELECT CONCAT(c.first_name, ' ', c.last_name) AS fullname,
       COUNT(o.customer_id) AS total_orders
FROM shopdb.customers c
LEFT JOIN shopdb.orders o ON c.customer_id = o.customer_id
GROUP BY o.customer_id, c.first_name, c.last_name
ORDER BY total_orders DESC
LIMIT 5;

-- Top 5 customers chi tiêu nhiều nhất
SELECT CONCAT(c.first_name, ' ', c.last_name) AS fullname,
       SUM(o.total_amount) AS total_spending
FROM shopdb.customers c
LEFT JOIN shopdb.orders o ON c.customer_id = o.customer_id
GROUP BY c.customer_id, c.first_name, c.last_name
ORDER BY total_spending DESC
LIMIT 5;

-- Top 5 sản phẩm được order nhiều nhất
SELECT p.name, SUM(o.quantity) AS sold_quantity
FROM shopdb.orders o
JOIN shopdb.products p ON o.product_id = p.product_id
GROUP BY p.product_id
ORDER BY sold_quantity DESC
LIMIT 5;

-- Top 5 sản phẩm doanh thu cao nhất (dùng quantity * price để chính xác)
SELECT p.name,
       SUM(o.quantity)               AS sold_quantity,
       p.price,
       SUM(o.quantity) * p.price     AS revenue
FROM shopdb.orders o
JOIN shopdb.products p ON o.product_id = p.product_id
GROUP BY p.product_id, p.price
ORDER BY revenue DESC
LIMIT 5;
```
