#!/bin/bash
# ─────────────────────────────────────────────────────────────────────────────
# EC2 User Data script
# Runs once on instance launch inside the Auto Scaling Group.
# Installs dependencies, pulls the app, and starts Gunicorn via systemd.
# ─────────────────────────────────────────────────────────────────────────────

set -euxo pipefail

# ── 1. System packages ────────────────────────────────────────────────────────
dnf update -y
dnf install -y python3 python3-pip git

# ── 2. App directory ──────────────────────────────────────────────────────────
APP_DIR="/opt/shop-analytics"
mkdir -p "$APP_DIR"

# Option A: copy from S3 (recommended for production)
# aws s3 cp s3://<your-bucket>/shop-analytics.zip /tmp/app.zip
# unzip -o /tmp/app.zip -d "$APP_DIR"

# Option B: clone from Git
# git clone https://github.com/<your-org>/shop-analytics.git "$APP_DIR"

# For the lab: copy files already present on the instance (e.g., via AMI)
cp -r /home/ec2-user/shop-analytics/. "$APP_DIR/" 2>/dev/null || true

# ── 3. Python dependencies ────────────────────────────────────────────────────
pip3 install -r "$APP_DIR/requirements.txt"

# ── 4. Environment variables ──────────────────────────────────────────────────
# SECRET_NAME  : name/ARN of the Secrets Manager secret that holds DB creds
# AWS_REGION   : region where the secret and RDS instance live
cat > /etc/shop-analytics.env <<'EOF'
SECRET_NAME=rds/mysql/credentials
AWS_REGION=us-east-1
EOF

# ── 5. Systemd service ────────────────────────────────────────────────────────
cat > /etc/systemd/system/shop-analytics.service <<'EOF'
[Unit]
Description=Shop Analytics Flask App (Gunicorn)
After=network.target

[Service]
User=ec2-user
WorkingDirectory=/opt/shop-analytics
EnvironmentFile=/etc/shop-analytics.env
ExecStart=/usr/local/bin/gunicorn \
    --workers 2 \
    --bind 0.0.0.0:5000 \
    --access-logfile /var/log/shop-analytics/access.log \
    --error-logfile  /var/log/shop-analytics/error.log \
    wsgi:app
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

mkdir -p /var/log/shop-analytics
chown ec2-user:ec2-user /var/log/shop-analytics

# ── 6. Start & enable ─────────────────────────────────────────────────────────
systemctl daemon-reload
systemctl enable shop-analytics
systemctl start  shop-analytics
