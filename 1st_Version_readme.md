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

## Luồng hoạt động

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

## Workflow: Build → Push → Deploy

### Bước 1 — Build & test local

```bash
# Build image
docker build -t your-dockerhub-username/shop-analytics:latest .

# Test với compose (app + Redis, kết nối MySQL local)
# Điền DB_PASSWORD vào docker-compose.yml trước
docker compose up --build
# Mở http://localhost:5000
```

### Bước 2 — Push lên Docker Hub

```bash
docker login
docker push your-dockerhub-username/shop-analytics:latest
```

### Bước 3 — Chuẩn bị AWS

**3a. Tạo Secrets Manager secret** (chạy 1 lần):
```bash
chmod +x secrets_manager_setup.sh
./secrets_manager_setup.sh   # điền DB_HOST, DB_USER, DB_PASS thật vào trước
```

**3b. IAM Role cho EC2** — cần 2 policy:
```json
{
  "Action": ["secretsmanager:GetSecretValue"],
  "Resource": "arn:aws:secretsmanager:<region>:*:secret:rds/mysql/credentials-*"
}
```

**3c. Security Groups:**
| Resource | Inbound |
|---|---|
| EC2 | TCP 5000 from ALB SG |
| RDS | TCP 3306 from EC2 SG |
| ElastiCache | TCP 6379 from EC2 SG |

### Bước 4 — Launch Template

- AMI: **Amazon Linux 2023**
- Instance Profile: role tạo ở bước 3b
- User Data: dán nội dung `user_data.sh` (sửa 3 biến ở đầu file)

### Bước 5 — ALB Health Check

- Path: `/health`
- Port: `5000`
- Protocol: HTTP

---

## Biến môi trường (truyền qua `docker run -e` hoặc `--env-file`)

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



## Basic CI/CD 
```
vậy update version mới của code thì luôn phải tạo AMI mới à

Không bắt buộc. Không phải lúc nào update code cũng phải tạo AMI mới — tuỳ kiến trúc bạn chọn.

Có 3 mô hình phổ biến:

1. Immutable (chuẩn production AWS) → CÓ AMI mới (hoặc image mới)

Mỗi lần deploy:

Build code
Bake vào AMI (hoặc Docker image)
Update Launch Template version
Instance Refresh
Code change → AMI v2 → Launch Template v2 → ASG refresh
Khi nào dùng:
System production nghiêm túc
Cần rollback nhanh
Cần môi trường giống nhau 100%
Security compliance
Ưu:
Không drift config
Deploy rất ổn định
Rollback cực dễ (chỉ quay LT version)
Nhược:
Build AMI mất thời gian
Pipeline phức tạp hơn

👉 Đây là kiểu của Netflix / AWS best practice

2. Mutable (phổ biến cho startup / nhỏ) → KHÔNG cần AMI mới

EC2 boot từ AMI base (OS + runtime), rồi:

UserData:
git pull origin main
npm install
pm2 restart

Hoặc Docker:

docker pull app:latest
docker restart

Sau đó bạn chỉ cần:

aws autoscaling start-instance-refresh
Khi nào dùng:
App đơn giản
Deploy nhanh
Không cần strict immutability
Ưu:
Rất nhanh
Pipeline đơn giản
Không cần build AMI mỗi lần
Nhược:
Có “drift” giữa instances
Khó rollback chính xác version code
Debug production khó hơn
3. Hybrid (khuyến nghị thực tế nhất)

👉 Đây là cách nhiều team dùng nhất:

AMI chỉ chứa:
OS hardened
Docker
CloudWatch agent
runtime dependencies
Code thì:
nằm trong Docker image (ECR)

Flow:

GitHub push
   ↓
Build Docker image
   ↓
Push ECR (tag version)
   ↓
Update Launch Template (chỉ đổi tag image)
   ↓
Instance Refresh

👉 Không cần build AMI mỗi lần
```
 


## Query SQL
```
-- Top 5 customer with the highest number of orders
SELECT concat(c.first_name, " ", c.last_name) as fullname, count(o.customer_id) as total_orders
FROM shopdb.customers c
left join shopdb.orders o
on c.customer_id = o.customer_id
group by o.customer_id, c.first_name, c.last_name 
order by total_orders desc
limit 5;


-- Top 5 customer with the highest spending
SELECT concat(c.first_name, " ", c.last_name) as fullname, sum(o.total_amount) as total_spending
FROM shopdb.customers c
left join shopdb.orders o
on c.customer_id = o.customer_id
GROUP BY c.customer_id, c.first_name, c.last_name
order by total_spending desc
limit 5;


-- Top 5 the most ordered products
SELECT p.`name` , sum(o.quantity) as sold_quantity
from shopdb.orders o, shopdb.products p
where o.product_id = p.product_id
group by p.product_id
order by sold_quantity desc
limit 5;


-- Top 5 products generated the highest revenue 
-- total_amount là tổng tiền của cả đơn hàng =>>>> query nay` co the sai 
SELECT p.`name`, sum(o.quantity) as sold_quantity, sum(o.total_amount) as revenue
from shopdb.orders o, shopdb.products p
where o.product_id = p.product_id
group by p.product_id
order by revenue desc
limit 5;

-- Query này đúng nhưng để kiểm tra thử tại sao top 5 sản phẩm được mua nhiều nhất nhưng không đem về lời nhuận nhiều nhất thì dùng query dưới
SELECT p.`name` , sum(o.quantity) as sold_quantity, p.price, SUM(o.quantity) * p.price AS revenue
from shopdb.orders o, shopdb.products p
where o.product_id = p.product_id
group by p.product_id
order by revenue desc
limit 5;

SELECT p.`name` , sum(o.quantity) as sold_quantity, p.price, SUM(o.quantity) * p.price AS revenue
from shopdb.orders o, shopdb.products p
where o.product_id = p.product_id
group by p.product_id
order by sold_quantity desc
limit 5;
```