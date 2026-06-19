# CI/CD Pipeline — Shop Analytics

Tài liệu này mô tả quy trình CI/CD khi tích hợp vào workflow hiện tại  
(Docker Hub + Launch Template + Instance Refresh).

---

## Tổng quan: Manual vs CI/CD

### Hiện tại — Manual

```
Developer
   │
   ├─ git commit + push
   │
   ├─ [thủ công] docker build & push lên Docker Hub
   │
   ├─ [thủ công] update Launch Template version (đổi image tag)
   │
   └─ [thủ công] trigger Instance Refresh trên ASG
```

### Sau khi có CI/CD

```
Developer
   │
   └─ git push lên GitHub
          │
          ▼
    GitHub Actions tự động:
          │
          ├─ [CI] chạy tests
          ├─ [CI] docker build
          ├─ [CI] docker push → Docker Hub
          ├─ [CD] update Launch Template version mới
          └─ [CD] trigger Instance Refresh → ASG deploy
```

---

## Luồng chi tiết

```
┌─────────────────────────────────────────────────────────────────┐
│                        DEVELOPER                                │
│                                                                 │
│   code changes → git commit → git push origin main             │
└───────────────────────────┬─────────────────────────────────────┘
                            │ push event
                            ▼
┌─────────────────────────────────────────────────────────────────┐
│                     GITHUB ACTIONS                              │
│                                                                 │
│  ┌──────────────────────────────────────────────────────────┐   │
│  │  JOB 1 — CI (Build & Test)                               │   │
│  │                                                          │   │
│  │  1. Checkout code                                        │   │
│  │  2. Set up Python                                        │   │
│  │  3. pip install -r requirements.txt                      │   │
│  │  4. Run tests (pytest)                          ──────►  │   │
│  │  5. docker build (multi-stage)                  FAIL →  │   │
│  │  6. docker push → Docker Hub                    STOP    │   │
│  │     tag: v<SHA>, latest                                  │   │
│  └────────────────────────┬─────────────────────────────────┘   │
│                           │ success                             │
│  ┌────────────────────────▼─────────────────────────────────┐   │
│  │  JOB 2 — CD (Deploy to AWS)                              │   │
│  │                                                          │   │
│  │  7. AWS credentials (via GitHub Secrets)                 │   │
│  │  8. Lấy User Data hiện tại từ Launch Template            │   │
│  │  9. Thay image tag mới trong User Data                   │   │
│  │  10. Tạo Launch Template version mới                     │   │
│  │  11. Set làm default version                             │   │
│  │  12. Trigger Instance Refresh trên ASG                   │   │
│  │  13. (Tùy chọn) Chờ Refresh hoàn tất + notify Slack     │   │
│  └──────────────────────────────────────────────────────────┘   │
└─────────────────────────────────────────────────────────────────┘
                            │
                            ▼
┌─────────────────────────────────────────────────────────────────┐
│                          AWS                                    │
│                                                                 │
│   Auto Scaling Group                                            │
│      │                                                          │
│      ├─ terminate instance cũ (1 lần, giữ min healthy %)       │
│      ├─ launch instance mới từ Launch Template mới             │
│      │     └─ User Data chạy: docker pull <new-tag>            │
│      │                        docker run ...                   │
│      └─ ALB health check pass → traffic chuyển sang            │
│                                                                 │
└─────────────────────────────────────────────────────────────────┘
```

---

## Branching strategy

```
main ──────────────────────────────────────────────► production deploy
  ▲
  │ merge (pull request)
  │
feature/xxx ──► dev/staging deploy (tùy chọn)
```

| Branch | Trigger CI | Trigger CD |
|--------|-----------|-----------|
| `main` | ✅ | ✅ auto deploy |
| `feature/*` | ✅ (chỉ build + test) | ❌ |
| Pull Request | ✅ (chỉ build + test) | ❌ |

---

## GitHub Actions workflow file

Tạo file `.github/workflows/deploy.yml` trong repo:

```yaml
name: CI/CD — Shop Analytics

on:
  push:
    branches: [main]
  pull_request:
    branches: [main]

env:
  DOCKER_IMAGE: ${{ secrets.DOCKERHUB_USERNAME }}/shop-analytics
  AWS_REGION: us-east-1
  LAUNCH_TEMPLATE_NAME: shop-analytics-lt
  ASG_NAME: shop-analytics-asg

jobs:
  # ── JOB 1: Build & Test ─────────────────────────────────────────────────────
  ci:
    name: Build & Test
    runs-on: ubuntu-latest

    steps:
      - name: Checkout code
        uses: actions/checkout@v4

      - name: Set up Python
        uses: actions/setup-python@v5
        with:
          python-version: "3.12"

      - name: Install dependencies
        run: pip install -r requirements.txt

      - name: Run tests
        run: pytest tests/ -v
        # Nếu chưa có tests, thay bằng:
        # run: python -c "import app; print('Import OK')"

      - name: Set image tag
        id: tag
        run: echo "TAG=${GITHUB_SHA::8}" >> $GITHUB_OUTPUT

      - name: Log in to Docker Hub
        uses: docker/login-action@v3
        with:
          username: ${{ secrets.DOCKERHUB_USERNAME }}
          password: ${{ secrets.DOCKERHUB_TOKEN }}

      - name: Build & push Docker image
        uses: docker/build-push-action@v5
        with:
          context: .
          push: true
          tags: |
            ${{ env.DOCKER_IMAGE }}:${{ steps.tag.outputs.TAG }}
            ${{ env.DOCKER_IMAGE }}:latest

      - name: Output image tag
        run: echo "✅ Pushed ${{ env.DOCKER_IMAGE }}:${{ steps.tag.outputs.TAG }}"

  # ── JOB 2: Deploy to AWS ─────────────────────────────────────────────────────
  cd:
    name: Deploy to AWS
    runs-on: ubuntu-latest
    needs: ci                    # chỉ chạy nếu CI pass
    if: github.ref == 'refs/heads/main'   # chỉ deploy từ branch main

    steps:
      - name: Configure AWS credentials
        uses: aws-actions/configure-aws-credentials@v4
        with:
          aws-access-key-id:     ${{ secrets.AWS_ACCESS_KEY_ID }}
          aws-secret-access-key: ${{ secrets.AWS_SECRET_ACCESS_KEY }}
          aws-region:            ${{ env.AWS_REGION }}

      - name: Get image tag
        id: tag
        run: echo "TAG=${GITHUB_SHA::8}" >> $GITHUB_OUTPUT

      - name: Update Launch Template with new image tag
        id: lt
        run: |
          DOCKER_USER="${{ secrets.DOCKERHUB_USERNAME }}"
          NEW_TAG="${{ steps.tag.outputs.TAG }}"

          # Lấy User Data hiện tại (base64)
          CURRENT_UD=$(aws ec2 describe-launch-template-versions \
            --launch-template-name "${{ env.LAUNCH_TEMPLATE_NAME }}" \
            --versions '$Latest' \
            --query "LaunchTemplateVersions[0].LaunchTemplateData.UserData" \
            --output text)

          # Decode → thay tag → encode lại
          NEW_UD=$(echo "$CURRENT_UD" | base64 -d \
            | sed "s|$DOCKER_USER/shop-analytics:[^ \"]*|$DOCKER_USER/shop-analytics:$NEW_TAG|g" \
            | base64 -w 0)

          # Tạo Launch Template version mới
          NEW_VER=$(aws ec2 create-launch-template-version \
            --launch-template-name "${{ env.LAUNCH_TEMPLATE_NAME }}" \
            --source-version '$Latest' \
            --launch-template-data "{\"UserData\":\"$NEW_UD\"}" \
            --query "LaunchTemplateVersion.VersionNumber" \
            --output text)

          echo "VERSION=$NEW_VER" >> $GITHUB_OUTPUT
          echo "✅ Launch Template version mới: $NEW_VER"

          # Set làm default
          aws ec2 modify-launch-template \
            --launch-template-name "${{ env.LAUNCH_TEMPLATE_NAME }}" \
            --default-version "$NEW_VER"

      - name: Trigger Instance Refresh
        run: |
          aws autoscaling start-instance-refresh \
            --auto-scaling-group-name "${{ env.ASG_NAME }}" \
            --preferences '{
              "MinHealthyPercentage": 50,
              "InstanceWarmup": 60
            }'

          echo "🚀 Instance Refresh started — LT version ${{ steps.lt.outputs.VERSION }}"

      # (Tùy chọn) Chờ refresh hoàn tất — bỏ comment nếu muốn
      # - name: Wait for Instance Refresh to complete
      #   run: |
      #     for i in $(seq 1 20); do
      #       STATUS=$(aws autoscaling describe-instance-refreshes \
      #         --auto-scaling-group-name "${{ env.ASG_NAME }}" \
      #         --query "InstanceRefreshes[0].Status" --output text)
      #       echo "[$i] Status: $STATUS"
      #       [ "$STATUS" = "Successful" ] && exit 0
      #       [ "$STATUS" = "Failed" ] && exit 1
      #       sleep 30
      #     done
      #     echo "Timeout waiting for refresh" && exit 1
```

---

## GitHub Secrets cần cấu hình

Vào **GitHub repo → Settings → Secrets and variables → Actions → New repository secret**:

| Secret name | Giá trị |
|-------------|---------|
| `DOCKERHUB_USERNAME` | Username Docker Hub của bạn |
| `DOCKERHUB_TOKEN` | Access Token Docker Hub (tạo tại hub.docker.com → Security) |
| `AWS_ACCESS_KEY_ID` | Access Key của IAM User dùng cho CI/CD |
| `AWS_SECRET_ACCESS_KEY` | Secret Key tương ứng |

### IAM permissions cần thiết cho CI/CD user

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "LaunchTemplate",
      "Effect": "Allow",
      "Action": [
        "ec2:DescribeLaunchTemplateVersions",
        "ec2:CreateLaunchTemplateVersion",
        "ec2:ModifyLaunchTemplate"
      ],
      "Resource": "*"
    },
    {
      "Sid": "AutoScaling",
      "Effect": "Allow",
      "Action": [
        "autoscaling:StartInstanceRefresh",
        "autoscaling:DescribeInstanceRefreshes"
      ],
      "Resource": "*"
    }
  ]
}
```

> Không cần `AdministratorAccess` — chỉ cấp đúng 5 actions trên là đủ (least privilege).

---

## Rollback khi pipeline fail

### Rollback tự động (nếu CD job fail)

GitHub Actions sẽ dừng lại — ASG vẫn đang dùng Launch Template version cũ, không có gì bị ảnh hưởng. Chỉ cần fix code và push lại.

### Rollback sau khi đã deploy (Instance Refresh đang chạy hoặc xong)

```bash
# 1. Xem các version Launch Template
aws ec2 describe-launch-template-versions \
  --launch-template-name shop-analytics-lt \
  --query "LaunchTemplateVersions[].[VersionNumber,CreateTime]" \
  --output table

# 2. Set về version trước (vd: version 4)
aws ec2 modify-launch-template \
  --launch-template-name shop-analytics-lt \
  --default-version 4

# 3. Trigger refresh
aws autoscaling start-instance-refresh \
  --auto-scaling-group-name shop-analytics-asg \
  --preferences '{"MinHealthyPercentage": 50, "InstanceWarmup": 60}'
```

---

## Toàn bộ flow tóm gọn

```
git push origin main
       │
       ▼
GitHub Actions
  ├─ pytest ──────────── FAIL → stop, notify, không deploy
  ├─ docker build
  ├─ docker push :v<SHA>
  ├─ update Launch Template (tag mới trong User Data)
  └─ instance refresh
             │
             ▼ (~2-3 phút)
    EC2 mới boot → docker pull :v<SHA> → app chạy
```
