# Shop Analytics Dashboard

Flask web app cho lab AWS: **EC2 Auto Scaling Group + RDS MySQL + Secrets Manager**.

## Cấu trúc project

```
shop-analytics/
├── app.py                   # Flask app chính
├── wsgi.py                  # Entry-point cho Gunicorn
├── requirements.txt
├── user_data.sh             # EC2 User Data (chạy lúc khởi động instance)
├── secrets_manager_setup.sh # Tạo secret trên Secrets Manager (chạy 1 lần)
├── templates/
│   └── index.html           # Dashboard UI
└── static/
    ├── css/style.css
    └── js/main.js
```

## Luồng hoạt động

```
Browser → ALB → EC2 (Auto Scaling Group) → Secrets Manager → RDS MySQL
```

1. EC2 instance khởi động, `user_data.sh` cài đặt và chạy Gunicorn.
2. Mỗi request vào `/`, Flask gọi **Secrets Manager** để lấy DB credentials.
3. Kết nối **RDS MySQL**, chạy 4 câu query analytics.
4. Render kết quả ra dashboard HTML.
5. `/health` trả về `200 OK` — dùng cho **ALB Health Check**.

---

## Hướng dẫn triển khai

### Bước 1 — Tạo RDS MySQL
- Engine: MySQL 8.x
- DB name: `shop`
- Chú ý ghi lại **endpoint**, **username**, **password**

### Bước 2 — Tạo Secrets Manager secret
```bash
# Sửa biến trong file rồi chạy:
chmod +x secrets_manager_setup.sh
./secrets_manager_setup.sh
```
Secret name mặc định: `rds/mysql/credentials`

### Bước 3 — IAM Role cho EC2
Tạo IAM Role với policy (script in ra sau bước 2), attach vào Instance Profile.

### Bước 4 — Launch Template / Auto Scaling Group
- AMI: Amazon Linux 2023
- User Data: dán nội dung `user_data.sh`
- Security Group: cho phép inbound TCP 5000 từ ALB
- Instance Profile: role tạo ở bước 3

### Bước 5 — Application Load Balancer
- Target Group: port **5000**, protocol HTTP
- Health Check path: `/health`

### Bước 6 — Truy cập
Mở DNS của ALB trên trình duyệt → xem dashboard.

---

## Biến môi trường (đặt trong `/etc/shop-analytics.env`)

| Biến | Mô tả | Mặc định |
|------|-------|---------|
| `SECRET_NAME` | Tên secret trong Secrets Manager | `rds/mysql/credentials` |
| `AWS_REGION`  | Region AWS | `us-east-1` |

---

## Chạy local (để test)

```bash
pip install -r requirements.txt

# Giả lập secret bằng biến môi trường nếu không có AWS creds:
# Sửa hàm get_secret() trong app.py để đọc từ env thay vì Secrets Manager

export SECRET_NAME=rds/mysql/credentials
export AWS_REGION=us-east-1
python app.py
```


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